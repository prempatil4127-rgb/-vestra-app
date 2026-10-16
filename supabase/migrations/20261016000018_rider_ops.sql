-- Rider operations: our own riders and 3PL partner riders, shifts with a minimum hourly guarantee, incentives,
-- the SOS desk and the live fleet map.

-- Fleets -------------------------------------------------------------------------------------------------------------
-- Own riders work Vestra shifts and earn incentives. 3PL riders come from a delivery partner (Shadowfax, Porter, ...),
-- are paid by that partner, and get an order only when no own rider is free.
alter table public.rider_profiles
  add column fleet text not null default 'own' check (fleet in ('own', '3pl')),
  add column partner text check (partner is null or length(trim(partner)) between 2 and 60),
  add constraint rider_partner_named check (fleet = 'own' or partner is not null);

-- A rider invited as 3PL gets their fleet and partner when they first sign in.
create function public._rider_fleet_from_invite() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare inv jsonb;
begin
  select c.value -> p.phone into inv from app_config c, profiles p where c.key = 'staff_invites' and p.id = new.user_id;
  if inv ->> 'fleet' = '3pl' then
    new.fleet := '3pl';
    new.partner := inv ->> 'partner';
  end if;
  return new;
end $$;

create trigger rider_fleet_from_invite before insert on public.rider_profiles
for each row execute function public._rider_fleet_from_invite();

-- Shifts -------------------------------------------------------------------------------------------------------------
-- Ops publish shifts per store with a number of rider slots; riders book them. A rider online for at least 80% of a
-- booked shift is topped up to the shift's hourly minimum if their order pay came in lower. Dispatch offers orders to
-- on-shift riders first.

create table public.rider_shifts (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  slots int not null check (slots between 1 and 100),
  hourly_minimum bigint not null default 0 check (hourly_minimum between 0 and 100000),  -- paise per online hour
  status text not null default 'open' check (status in ('open', 'cancelled')),
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  check (ends_at > starts_at and ends_at <= starts_at + interval '12 hours')
);
create index rider_shifts_store_idx on public.rider_shifts (store_id, starts_at);

create table public.shift_bookings (
  id uuid primary key default gen_random_uuid(),
  shift_id uuid not null references public.rider_shifts (id) on delete cascade,
  rider_id uuid not null references public.profiles (id),
  status text not null default 'booked' check (status in ('booked', 'cancelled', 'completed', 'missed')),
  online_s int,
  earned bigint,
  topup bigint,
  created_at timestamptz not null default now(),
  settled_at timestamptz,
  unique (shift_id, rider_id)
);
create index shift_bookings_rider_idx on public.shift_bookings (rider_id, status);

-- Online time, for shift attendance. Opened when a rider goes online (or pings while online), closed when they go
-- offline or stop pinging.
create table public.rider_sessions (
  id bigint generated always as identity primary key,
  rider_id uuid not null references public.profiles (id),
  started_at timestamptz not null default now(),
  ended_at timestamptz
);
create unique index rider_sessions_open on public.rider_sessions (rider_id) where ended_at is null;
create index rider_sessions_rider_idx on public.rider_sessions (rider_id, started_at);

-- Incentives ---------------------------------------------------------------------------------------------------------
-- per_order: a bonus on every delivery completed inside the window. target: a bonus for completing target_orders
-- deliveries inside the window, paid when the window ends.
create table public.rider_incentives (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 2 and 80),
  store_id uuid references public.stores (id),  -- null: every store
  kind text not null check (kind in ('per_order', 'target')),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  target_orders int check (target_orders between 1 and 200),
  amount bigint not null check (amount between 100 and 500000),
  is_active boolean not null default true,
  settled_at timestamptz,
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  check (ends_at > starts_at),
  check ((kind = 'target') = (target_orders is not null))
);
create index rider_incentives_window_idx on public.rider_incentives (starts_at, ends_at);

alter table public.rider_earnings
  add column incentive_id uuid references public.rider_incentives (id),
  add column shift_booking_id uuid references public.shift_bookings (id),
  add column note text;
create unique index rider_earnings_target_once on public.rider_earnings (rider_id, incentive_id)
  where incentive_id is not null and order_id is null;
create unique index rider_earnings_topup_once on public.rider_earnings (shift_booking_id) where shift_booking_id is not null;

-- Safety -------------------------------------------------------------------------------------------------------------
create table public.rider_incidents (
  id uuid primary key default gen_random_uuid(),
  rider_id uuid not null references public.profiles (id),
  kind text not null check (kind in ('sos', 'accident', 'vehicle', 'harassment', 'other')),
  order_id uuid references public.orders (id),
  location extensions.geography(point, 4326),
  note text check (length(note) <= 500),
  status text not null default 'open' check (status in ('open', 'acknowledged', 'resolved')),
  rider_safe_at timestamptz,
  acknowledged_by uuid references public.profiles (id),
  acknowledged_at timestamptz,
  resolved_by uuid references public.profiles (id),
  resolved_at timestamptz,
  resolution text,
  created_at timestamptz not null default now()
);
-- One live alert per rider; pressing SOS again updates it.
create unique index rider_incidents_one_live on public.rider_incidents (rider_id) where status <> 'resolved';
create index rider_incidents_status_idx on public.rider_incidents (status, created_at desc);

alter table public.rider_shifts enable row level security;
alter table public.shift_bookings enable row level security;
alter table public.rider_sessions enable row level security;
alter table public.rider_incentives enable row level security;
alter table public.rider_incidents enable row level security;

-- Helpers ------------------------------------------------------------------------------------------------------------

create function public._ist(t timestamptz) returns timestamp language sql immutable as $$
  select t at time zone 'Asia/Kolkata'
$$;

create function public._rider_sessions_track() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.is_online then
    if not exists (select 1 from rider_sessions where rider_id = new.user_id and ended_at is null) then
      insert into rider_sessions (rider_id) values (new.user_id) on conflict do nothing;
    end if;
  elsif tg_op = 'UPDATE' and old.is_online then
    update rider_sessions set ended_at = now() where rider_id = new.user_id and ended_at is null;
  end if;
  return null;
end $$;

create trigger rider_sessions_track after insert or update of is_online, last_seen_at on public.rider_profiles
for each row execute function public._rider_sessions_track();

-- Seconds a rider was online between two times. An open session counts up to their last ping.
create function public._online_s(p_rider uuid, p_from timestamptz, p_to timestamptz) returns int
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(sum(greatest(0, extract(epoch from
           least(coalesce(s.ended_at, least(now(), coalesce(rp.last_seen_at, now()) + interval '1 minute')), p_to)
           - greatest(s.started_at, p_from)))), 0)::int
  from rider_sessions s join rider_profiles rp on rp.user_id = s.rider_id
  where s.rider_id = p_rider and s.started_at < p_to and coalesce(s.ended_at, now()) > p_from
$$;

create function public._on_shift(p_rider uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from shift_bookings b join rider_shifts s on s.id = b.shift_id
                 where b.rider_id = p_rider and b.status = 'booked' and s.status = 'open'
                   and now() between s.starts_at - interval '15 minutes' and s.ends_at)
$$;

-- Deliveries a rider finished between two times, optionally at one store.
create function public._rider_done(p_rider uuid, p_from timestamptz, p_to timestamptz, p_store uuid default null)
returns int language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from deliveries d join orders o on o.id = d.order_id
  where d.rider_id = p_rider and d.status = 'delivered' and d.done_at >= p_from and d.done_at < p_to
    and (p_store is null or o.store_id = p_store)
$$;

-- Riders who should hear about a rider's alert: ops, admins and the manager of the rider's store.
create function public._notify_rider_leads(p_rider uuid, p_kind text, p_title text, p_body text, p_data jsonb)
returns void language sql security definer set search_path = public, extensions as $$
  select _notify(p.id, p_kind, p_title, p_body, p_data)
  from profiles p
  where p.role in ('ops', 'admin')
     or (p.role = 'store_manager' and p.store_id = (select home_store_id from rider_profiles where user_id = p_rider))
$$;

-- A per-order bonus is added the moment a delivery's base pay is recorded inside an incentive window.
create function public._rider_order_incentive() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare inc rider_incentives;
begin
  if (select fleet from rider_profiles where user_id = new.rider_id) <> 'own' then
    return null;
  end if;
  select i.* into inc from rider_incentives i join orders o on o.id = new.order_id
  where i.kind = 'per_order' and i.is_active and now() >= i.starts_at and now() < i.ends_at
    and (i.store_id is null or i.store_id = o.store_id)
  order by i.amount desc limit 1;
  if inc.id is not null then
    insert into rider_earnings (rider_id, order_id, kind, amount, incentive_id, note)
    values (new.rider_id, new.order_id, 'incentive', inc.amount, inc.id, inc.name)
    on conflict do nothing;
  end if;
  return null;
end $$;

create trigger rider_order_incentive after insert on public.rider_earnings
for each row when (new.kind = 'base' and new.order_id is not null) execute function public._rider_order_incentive();

-- Rider: shifts ------------------------------------------------------------------------------------------------------

create function public._shift_json(s rider_shifts, p_rider uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', s.id, 'store_id', s.store_id, 'store', (select code from stores where id = s.store_id),
    'starts_at', s.starts_at, 'ends_at', s.ends_at, 'slots', s.slots, 'hourly_minimum', s.hourly_minimum,
    'status', s.status, 'hours', round((extract(epoch from s.ends_at - s.starts_at) / 3600)::numeric, 1),
    'booked', (select count(*) from shift_bookings where shift_id = s.id and status <> 'cancelled'),
    'mine', (select jsonb_build_object('status', b.status, 'online_s', b.online_s, 'earned', b.earned, 'topup', b.topup)
             from shift_bookings b where b.shift_id = s.id and b.rider_id = p_rider))
$$;

-- Shifts at the rider's store for the next 7 days, and their last settled shifts.
create function public.rider_shifts() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  home uuid := (select home_store_id from rider_profiles where user_id = uid);
begin
  return jsonb_build_object(
    'upcoming', (select coalesce(jsonb_agg(_shift_json(s, uid) order by s.starts_at), '[]')
                 from rider_shifts s
                 where s.store_id = home and s.ends_at > now() and s.starts_at < now() + interval '7 days'
                   and (s.status = 'open' or exists (select 1 from shift_bookings b where b.shift_id = s.id
                                                     and b.rider_id = uid))),
    'past', (select coalesce(jsonb_agg(_shift_json(s, uid) order by s.starts_at desc), '[]')
             from (select s.* from rider_shifts s join shift_bookings b on b.shift_id = s.id and b.rider_id = uid
                   where b.status in ('completed', 'missed') order by s.starts_at desc limit 10) s));
end $$;

create function public.rider_book_shift(p_shift uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  s rider_shifts;
begin
  select * into rp from rider_profiles where user_id = uid;
  if rp.kyc_status <> 'approved' then
    perform _fail('KYC_PENDING', 'You can book shifts once your documents are approved.');
  end if;
  if rp.fleet <> 'own' then
    perform _fail('OWN_RIDERS_ONLY', format('Shifts are for Vestra riders. %s plans your hours.', rp.partner));
  end if;
  select * into s from rider_shifts where id = p_shift for update;
  if s.id is null or s.store_id is distinct from rp.home_store_id or s.status <> 'open' then
    perform _fail('SHIFT_NOT_FOUND', 'That shift isn''t available any more.');
  end if;
  if s.ends_at <= now() then
    perform _fail('SHIFT_OVER', 'That shift has already ended.');
  end if;
  if exists (select 1 from shift_bookings where shift_id = s.id and rider_id = uid and status = 'booked') then
    return _shift_json(s, uid);
  end if;
  if (select count(*) from shift_bookings where shift_id = s.id and status <> 'cancelled') >= s.slots then
    perform _fail('SHIFT_FULL', 'That shift is full. Pick another one.');
  end if;
  if exists (select 1 from shift_bookings b join rider_shifts x on x.id = b.shift_id
             where b.rider_id = uid and b.status = 'booked' and x.status = 'open'
               and x.starts_at < s.ends_at and x.ends_at > s.starts_at) then
    perform _fail('SHIFT_CLASH', 'You already have a shift at that time.');
  end if;
  insert into shift_bookings (shift_id, rider_id) values (s.id, uid)
  on conflict (shift_id, rider_id) do update set status = 'booked', created_at = now();
  return _shift_json(s, uid);
end $$;

create function public.rider_cancel_shift(p_shift uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  s rider_shifts;
begin
  select * into s from rider_shifts where id = p_shift;
  if not exists (select 1 from shift_bookings where shift_id = p_shift and rider_id = uid and status = 'booked') then
    perform _fail('NOT_BOOKED', 'You haven''t booked that shift.');
  end if;
  if s.starts_at < now() + interval '2 hours' then
    perform _fail('LATE_CANCEL', 'Shifts can be cancelled up to 2 hours before they start. Call your store lead.');
  end if;
  update shift_bookings set status = 'cancelled' where shift_id = p_shift and rider_id = uid;
  return _shift_json(s, uid);
end $$;

-- Rider: today's shift, incentives, bonuses and any live alert, for the home screen.
create function public.rider_today() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  home uuid := (select home_store_id from rider_profiles where user_id = uid);
  rp rider_profiles;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'fleet', rp.fleet, 'partner', rp.partner,
    'shift', (select _shift_json(s, uid) || jsonb_build_object('online_s', _online_s(uid, s.starts_at, least(now(), s.ends_at)))
              from rider_shifts s join shift_bookings b on b.shift_id = s.id
              where b.rider_id = uid and b.status = 'booked' and s.status = 'open'
                and now() between s.starts_at - interval '15 minutes' and s.ends_at
              order by s.starts_at limit 1),
    'next_shift', (select _shift_json(s, uid) from rider_shifts s join shift_bookings b on b.shift_id = s.id
                   where b.rider_id = uid and b.status = 'booked' and s.status = 'open'
                     and s.starts_at > now() + interval '15 minutes'
                   order by s.starts_at limit 1),
    'open_shifts', (select count(*) from rider_shifts s
                    where s.store_id = home and s.status = 'open' and s.ends_at > now()
                      and s.starts_at < now() + interval '7 days'
                      and (select count(*) from shift_bookings where shift_id = s.id and status <> 'cancelled') < s.slots
                      and not exists (select 1 from shift_bookings where shift_id = s.id and rider_id = uid
                                      and status = 'booked')),
    'incentives', (select coalesce(jsonb_agg(jsonb_build_object(
                     'id', i.id, 'name', i.name, 'kind', i.kind, 'starts_at', i.starts_at, 'ends_at', i.ends_at,
                     'amount', i.amount, 'target_orders', i.target_orders, 'live', now() >= i.starts_at,
                     'done', _rider_done(uid, i.starts_at, least(now(), i.ends_at), i.store_id),
                     'earned', (select coalesce(sum(amount), 0) from rider_earnings
                                where rider_id = uid and incentive_id = i.id)) order by i.starts_at), '[]')
                   from rider_incentives i
                   where i.is_active and i.ends_at > now() and i.starts_at < now() + interval '24 hours'
                     and (i.store_id is null or i.store_id = home) and rp.fleet = 'own'),
    'bonuses', (select coalesce(jsonb_agg(jsonb_build_object('note', e.note, 'amount', e.amount, 'at', e.created_at)
                                          order by e.created_at desc), '[]')
                from (select * from rider_earnings where rider_id = uid and order_id is null
                      order by created_at desc limit 10) e),
    'sos', (select jsonb_build_object('id', id, 'kind', kind, 'status', status, 'created_at', created_at,
                                      'rider_safe_at', rider_safe_at, 'acknowledged_at', acknowledged_at)
            from rider_incidents where rider_id = uid and status <> 'resolved'));
end $$;

-- Rider: SOS ---------------------------------------------------------------------------------------------------------

create function public.rider_sos(p_kind text default 'sos', p_lat float8 default null, p_lng float8 default null,
                                 p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  inc rider_incidents;
  pt geography := case when p_lat is not null and p_lng is not null then _point(p_lat, p_lng) end;
  who text := (select coalesce(full_name, 'A rider') from profiles where id = uid);
  ord uuid := (select order_id from deliveries where rider_id = uid
               and status in ('assigned', 'picked_up', 'arrived') order by assigned_at desc limit 1);
  label text;
begin
  if p_kind not in ('sos', 'accident', 'vehicle', 'harassment', 'other') then
    perform _fail('BAD_KIND', 'Pick what happened.');
  end if;
  select * into inc from rider_incidents where rider_id = uid and status <> 'resolved' for update;
  if inc.id is null then
    insert into rider_incidents (rider_id, kind, order_id, location, note)
    values (uid, p_kind, ord, coalesce(pt, (select last_location from rider_profiles where user_id = uid)), left(p_note, 500))
    returning * into inc;
  else
    update rider_incidents set location = coalesce(pt, location), note = coalesce(left(p_note, 500), note),
      kind = case when p_kind = 'sos' then kind else p_kind end, rider_safe_at = null
    where id = inc.id returning * into inc;
  end if;
  if pt is not null then
    update rider_profiles set last_location = pt, last_seen_at = now() where user_id = uid;
  end if;
  label := case inc.kind when 'accident' then 'accident' when 'vehicle' then 'vehicle breakdown'
                         when 'harassment' then 'harassment or threat' when 'other' then 'needs help' else 'SOS' end;
  perform _notify_rider_leads(uid, 'rider_sos', format('SOS: %s (%s)', who, label),
                              coalesce(inc.note, 'Call them now.'),
                              jsonb_build_object('incident_id', inc.id, 'rider_id', uid, 'order_id', inc.order_id));
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'sos', 'rider_incidents', inc.id::text, jsonb_build_object('kind', inc.kind));
  return rider_today() -> 'sos';
end $$;

create function public.rider_mark_safe() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  inc rider_incidents;
begin
  update rider_incidents set rider_safe_at = now() where rider_id = uid and status <> 'resolved' returning * into inc;
  if inc.id is null then
    perform _fail('NO_ALERT', 'You don''t have an open alert.');
  end if;
  perform _notify_rider_leads(uid, 'rider_safe', format('%s says they''re safe',
                                                       (select coalesce(full_name, 'The rider') from profiles where id = uid)),
                              'Close the alert once you''ve spoken to them.', jsonb_build_object('incident_id', inc.id));
  return rider_today() -> 'sos';
end $$;

-- Ops: live fleet ----------------------------------------------------------------------------------------------------

create function public.ops_fleet(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (
    with r as (
      select rp.user_id, p.full_name as name, p.phone, rp.vehicle_no, rp.home_store_id as store_id, s.code as store,
             rp.fleet, rp.partner,
             _lat(rp.last_location) as lat, _lng(rp.last_location) as lng,
             extract(epoch from now() - rp.last_seen_at)::int as seen_s,
             rp.is_online and rp.last_seen_at > now() - interval '2 minutes' as live, rp.is_online,
             st_distance(rp.last_location, s.location)::int as from_store_m,
             d.status as d_status, o.order_no, o.id as order_id,
             (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') is not null as sos,
             exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.status = 'offered'
                     and x.offer_expires_at > now()) as offered,
             _on_shift(rp.user_id) as on_shift,
             _rider_done(rp.user_id, date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata', now()) as done_today
      from rider_profiles rp
      join profiles p on p.id = rp.user_id
      left join stores s on s.id = rp.home_store_id
      left join lateral (select * from deliveries x where x.rider_id = rp.user_id
                         and x.status in ('assigned', 'picked_up', 'arrived') order by x.assigned_at desc limit 1) d on true
      left join orders o on o.id = d.order_id
      where rp.kyc_status = 'approved' and (p_store is null or rp.home_store_id = p_store)
    ),
    st as (
      select r.*, case
        when sos then 'sos'
        when not is_online then 'offline'
        when not live then 'no_signal'
        when d_status in ('picked_up', 'arrived') then 'delivering'
        when d_status = 'assigned' then 'to_store'
        when offered then 'offered'
        when coalesce(from_store_m, 0) > 300 then 'returning'
        else 'idle' end as state
      from r
    )
    select jsonb_build_object(
      'riders', (select coalesce(jsonb_agg(jsonb_build_object(
                   'user_id', user_id, 'name', name, 'phone', phone, 'vehicle_no', vehicle_no, 'store_id', store_id,
                   'store', store, 'lat', lat, 'lng', lng, 'seen_s', seen_s, 'state', state, 'order_no', order_no,
                   'order_id', order_id, 'on_shift', on_shift, 'done_today', done_today, 'from_store_m', from_store_m,
                   'fleet', fleet, 'partner', partner)
                   order by state = 'offline', name), '[]') from st),
      'counts', (select coalesce(jsonb_object_agg(state, n), '{}') from (select state, count(*) as n from st group by state) c),
      'stores', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', s.id, 'code', s.code, 'name', s.name, 'lat', _lat(s.location), 'lng', _lng(s.location),
                   'waiting', (select count(*) from deliveries d join orders o on o.id = d.order_id
                               where o.store_id = s.id and d.mode = 'rider' and d.status in ('pending', 'offered')
                                 and o.status in ('confirmed', 'picking', 'packed')),
                   'on_shift_booked', (select count(*) from shift_bookings b join rider_shifts x on x.id = b.shift_id
                                       where x.store_id = s.id and b.status = 'booked' and x.status = 'open'
                                         and now() between x.starts_at and x.ends_at),
                   'slots_now', (select coalesce(sum(x.slots), 0) from rider_shifts x where x.store_id = s.id
                                 and x.status = 'open' and now() between x.starts_at and x.ends_at)) order by s.code), '[]')
                 from stores s where s.is_active and (p_store is null or s.id = p_store)),
      'incidents', ops_incidents(true)));
end $$;

-- Ops: SOS desk ------------------------------------------------------------------------------------------------------

create function public.ops_incidents(p_open_only boolean default true) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'kind', i.kind, 'status', i.status, 'note', i.note, 'created_at', i.created_at,
    'age_s', extract(epoch from now() - i.created_at)::int,
    'rider_id', i.rider_id, 'rider', p.full_name, 'phone', p.phone, 'store', s.code, 'partner', rp.partner,
    'lat', _lat(coalesce(i.location, rp.last_location)), 'lng', _lng(coalesce(i.location, rp.last_location)),
    'order_no', o.order_no, 'rider_safe_at', i.rider_safe_at,
    'acknowledged_at', i.acknowledged_at, 'acknowledged_by', (select full_name from profiles where id = i.acknowledged_by),
    'resolved_at', i.resolved_at, 'resolved_by', (select full_name from profiles where id = i.resolved_by),
    'resolution', i.resolution)
    order by i.status = 'resolved', i.status = 'acknowledged', i.created_at desc), '[]')
    from (select * from rider_incidents
          where not p_open_only or status <> 'resolved' or resolved_at > now() - interval '1 hour'
          order by created_at desc limit 100) i
    join profiles p on p.id = i.rider_id
    left join rider_profiles rp on rp.user_id = i.rider_id
    left join stores s on s.id = rp.home_store_id
    left join orders o on o.id = i.order_id);
end $$;

create function public.ops_ack_incident(p_incident uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); inc rider_incidents;
begin
  update rider_incidents set status = 'acknowledged', acknowledged_by = uid, acknowledged_at = now()
  where id = p_incident and status = 'open' returning * into inc;
  if inc.id is null then
    perform _fail('INCIDENT_NOT_OPEN', 'Someone has already picked this up.');
  end if;
  perform _notify(inc.rider_id, 'sos_ack', 'Help is on the way',
                  format('%s from Vestra has your alert and is calling you.',
                         (select coalesce(full_name, 'Someone') from profiles where id = uid)),
                  jsonb_build_object('incident_id', inc.id));
  return ops_incidents(false) -> 0;
end $$;

create function public.ops_resolve_incident(p_incident uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); inc rider_incidents;
begin
  if coalesce(trim(p_note), '') = '' then
    perform _fail('NOTE_REQUIRED', 'Write what happened and what was done.');
  end if;
  update rider_incidents set status = 'resolved', resolved_by = uid, resolved_at = now(), resolution = trim(p_note),
    acknowledged_by = coalesce(acknowledged_by, uid), acknowledged_at = coalesce(acknowledged_at, now())
  where id = p_incident and status <> 'resolved' returning * into inc;
  if inc.id is null then
    perform _fail('INCIDENT_NOT_OPEN', 'This alert is already closed.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'resolve', 'rider_incidents', inc.id::text, jsonb_build_object('resolution', inc.resolution));
  return (select i from jsonb_array_elements(ops_incidents(false)) i where i ->> 'id' = inc.id::text);
end $$;

-- Ops: shifts --------------------------------------------------------------------------------------------------------

-- Orders expected in a shift: the average over the last 4 same weekdays, in the same hours.
create function public._shift_forecast(s rider_shifts) returns numeric
language sql stable security definer set search_path = public, extensions as $$
  select round(count(*)::numeric / 4, 1) from orders o
  where o.store_id = s.store_id and o.status <> 'cancelled'
    and o.placed_at >= s.starts_at - interval '28 days' and o.placed_at < s.starts_at - interval '1 day'
    and extract(isodow from _ist(o.placed_at)) = extract(isodow from _ist(s.starts_at))
    and _ist(o.placed_at)::time >= _ist(s.starts_at)::time and _ist(o.placed_at)::time < _ist(s.ends_at)::time
$$;

create function public.ops_shifts(p_store uuid default null, p_from date default null, p_days int default 7)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare
  d0 date := coalesce(p_from, _ist(now())::date);
  t0 timestamptz := d0::timestamp at time zone 'Asia/Kolkata';
  t1 timestamptz := (d0 + least(greatest(coalesce(p_days, 7), 1), 31))::timestamp at time zone 'Asia/Kolkata';
  per_hour numeric := coalesce(_cfg('rider_orders_per_hour')::numeric, 2.5);
begin
  perform _ops();
  return jsonb_build_object(
    'from', d0, 'orders_per_rider_hour', per_hour,
    'shifts', (select coalesce(jsonb_agg(_shift_json(s, null) || jsonb_build_object(
                 'expected_orders', f.expected,
                 'suggested_riders', case when f.expected > 0
                   then ceil(f.expected / (per_hour * extract(epoch from s.ends_at - s.starts_at) / 3600)) end,
                 'riders', (select coalesce(jsonb_agg(jsonb_build_object(
                              'rider_id', b.rider_id, 'name', p.full_name, 'status', b.status, 'online_s',
                              coalesce(b.online_s, case when s.starts_at < now() then _online_s(b.rider_id, s.starts_at, least(now(), s.ends_at)) end),
                              'earned', b.earned, 'topup', b.topup) order by p.full_name), '[]')
                            from shift_bookings b join profiles p on p.id = b.rider_id
                            where b.shift_id = s.id and b.status <> 'cancelled'))
                 order by s.starts_at, s.store_id), '[]')
               from rider_shifts s cross join lateral (select _shift_forecast(s) as expected) f
               where s.starts_at >= t0 and s.starts_at < t1 and (p_store is null or s.store_id = p_store)));
end $$;

-- Creates or edits a shift. Times are local (IST): date, start and end as HH:MM. An end before the start runs past
-- midnight.
create function public.ops_save_shift(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  s rider_shifts;
  t0 timestamptz;
  t1 timestamptz;
  booked int;
begin
  begin
    t0 := ((p ->> 'date')::date + (p ->> 'start')::time) at time zone 'Asia/Kolkata';
    t1 := ((p ->> 'date')::date + (p ->> 'end')::time) at time zone 'Asia/Kolkata';
  exception when others then
    perform _fail('BAD_TIME', 'Enter the date and the start and end times.');
  end;
  if t1 <= t0 then
    t1 := t1 + interval '1 day';
  end if;
  if t1 > t0 + interval '12 hours' then
    perform _fail('SHIFT_TOO_LONG', 'A shift can be at most 12 hours.');
  end if;
  if coalesce((p ->> 'slots')::int, 0) not between 1 and 100 then
    perform _fail('BAD_SLOTS', 'Riders needed must be between 1 and 100.');
  end if;
  if p ->> 'id' is null then
    if t1 <= now() then
      perform _fail('SHIFT_IN_PAST', 'That time has already passed.');
    end if;
    if not exists (select 1 from stores where id = (p ->> 'store_id')::uuid) then
      perform _fail('STORE_REQUIRED', 'Pick the store.');
    end if;
    insert into rider_shifts (store_id, starts_at, ends_at, slots, hourly_minimum, created_by)
    values ((p ->> 'store_id')::uuid, t0, t1, (p ->> 'slots')::int, coalesce((p ->> 'hourly_minimum')::bigint, 0), uid)
    returning * into s;
  else
    select * into s from rider_shifts where id = (p ->> 'id')::uuid for update;
    if s.id is null or s.status <> 'open' then
      perform _fail('SHIFT_NOT_FOUND', 'That shift was cancelled or removed.');
    end if;
    booked := (select count(*) from shift_bookings where shift_id = s.id and status <> 'cancelled');
    if (p ->> 'slots')::int < booked then
      perform _fail('SLOTS_BELOW_BOOKED', format('%s riders have already booked. Keep at least %s slots.', booked, booked));
    end if;
    if booked > 0 and (t0 <> s.starts_at or t1 <> s.ends_at) then
      perform _fail('SHIFT_BOOKED', 'Riders have booked this shift, so its times can''t change. Cancel it and add a new one.');
    end if;
    update rider_shifts set starts_at = t0, ends_at = t1, slots = (p ->> 'slots')::int,
      hourly_minimum = coalesce((p ->> 'hourly_minimum')::bigint, hourly_minimum)
    where id = s.id returning * into s;
  end if;
  return _shift_json(s, null);
end $$;

create function public.ops_cancel_shift(p_shift uuid, p_reason text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); s rider_shifts; b record;
begin
  update rider_shifts set status = 'cancelled' where id = p_shift and status = 'open' and ends_at > now() returning * into s;
  if s.id is null then
    perform _fail('SHIFT_NOT_FOUND', 'That shift is already over or cancelled.');
  end if;
  for b in update shift_bookings set status = 'cancelled' where shift_id = s.id and status = 'booked' returning rider_id loop
    perform _notify(b.rider_id, 'shift_cancelled', 'Shift cancelled',
                    format('Your shift on %s, %s to %s was cancelled. %s', to_char(_ist(s.starts_at), 'Dy DD Mon'),
                           to_char(_ist(s.starts_at), 'HH24:MI'), to_char(_ist(s.ends_at), 'HH24:MI'),
                           coalesce(nullif(trim(p_reason), ''), 'Pick another shift in the app.')),
                    jsonb_build_object('shift_id', s.id));
  end loop;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'cancel', 'rider_shifts', s.id::text, jsonb_build_object('reason', p_reason));
  return _shift_json(s, null);
end $$;

-- Copies a week of shifts (Monday to Sunday starting p_week) to the next week, skipping ones already there.
create function public.ops_copy_shift_week(p_store uuid, p_week date) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); n int;
begin
  insert into rider_shifts (store_id, starts_at, ends_at, slots, hourly_minimum, created_by)
  select s.store_id, s.starts_at + interval '7 days', s.ends_at + interval '7 days', s.slots, s.hourly_minimum, uid
  from rider_shifts s
  where s.status = 'open' and (p_store is null or s.store_id = p_store)
    and s.starts_at >= p_week::timestamp at time zone 'Asia/Kolkata'
    and s.starts_at < (p_week + 7)::timestamp at time zone 'Asia/Kolkata'
    and s.starts_at + interval '7 days' > now()
    and not exists (select 1 from rider_shifts x where x.store_id = s.store_id and x.status = 'open'
                    and x.starts_at = s.starts_at + interval '7 days' and x.ends_at = s.ends_at + interval '7 days');
  get diagnostics n = row_count;
  return n;
end $$;

-- Ops: incentives ----------------------------------------------------------------------------------------------------

create function public.ops_incentives() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'name', i.name, 'kind', i.kind, 'store_id', i.store_id,
    'store', (select code from stores where id = i.store_id), 'starts_at', i.starts_at, 'ends_at', i.ends_at,
    'target_orders', i.target_orders, 'amount', i.amount, 'is_active', i.is_active, 'settled_at', i.settled_at,
    'state', case when not i.is_active then 'off' when now() < i.starts_at then 'upcoming'
                  when now() < i.ends_at then 'live' else 'ended' end,
    'paid', (select coalesce(sum(amount), 0) from rider_earnings where incentive_id = i.id),
    'riders_paid', (select count(distinct rider_id) from rider_earnings where incentive_id = i.id),
    'leaders', case when i.kind = 'target' and now() >= i.starts_at then (
      select coalesce(jsonb_agg(l order by (l ->> 'done')::int desc), '[]') from (
        select jsonb_build_object('name', p.full_name, 'done', n) as l
        from (select rp.user_id, _rider_done(rp.user_id, i.starts_at, least(now(), i.ends_at), i.store_id) as n
              from rider_profiles rp
              where rp.kyc_status = 'approved' and rp.fleet = 'own'
                and (i.store_id is null or rp.home_store_id = i.store_id)) t
        join profiles p on p.id = t.user_id where n > 0 order by n desc limit 5) x) end)
    order by i.ends_at < now(), i.starts_at desc), '[]')
    from (select * from rider_incentives order by starts_at desc limit 200) i);
end $$;

create function public.ops_save_incentive(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); inc rider_incentives; iid uuid := (p ->> 'id')::uuid;
begin
  if iid is not null then
    select * into inc from rider_incentives where id = iid;
    if inc.id is null then
      perform _fail('INCENTIVE_NOT_FOUND', 'Unknown incentive.');
    end if;
    if inc.settled_at is not null then
      perform _fail('INCENTIVE_SETTLED', 'This incentive has been paid out, so it can''t change.');
    end if;
  end if;
  if coalesce(p ->> 'kind', inc.kind) = 'target' and coalesce((p ->> 'target_orders')::int, inc.target_orders) is null then
    perform _fail('TARGET_REQUIRED', 'Set how many deliveries earn the bonus.');
  end if;
  begin
    if iid is null then
      insert into rider_incentives (name, store_id, kind, starts_at, ends_at, target_orders, amount, is_active, created_by)
      values (trim(p ->> 'name'), (p ->> 'store_id')::uuid, p ->> 'kind', (p ->> 'starts_at')::timestamptz,
              (p ->> 'ends_at')::timestamptz,
              case when p ->> 'kind' = 'target' then (p ->> 'target_orders')::int end,
              (p ->> 'amount')::bigint, coalesce((p ->> 'is_active')::boolean, true), uid)
      returning * into inc;
    else
      update rider_incentives set name = coalesce(trim(p ->> 'name'), name),
        store_id = case when p ? 'store_id' then (p ->> 'store_id')::uuid else store_id end,
        starts_at = coalesce((p ->> 'starts_at')::timestamptz, starts_at),
        ends_at = coalesce((p ->> 'ends_at')::timestamptz, ends_at),
        target_orders = case when kind = 'target' then coalesce((p ->> 'target_orders')::int, target_orders) end,
        amount = coalesce((p ->> 'amount')::bigint, amount),
        is_active = coalesce((p ->> 'is_active')::boolean, is_active)
      where id = iid returning * into inc;
    end if;
  exception
    when check_violation or not_null_violation or invalid_text_representation or invalid_datetime_format then
      perform _fail('BAD_INCENTIVE', 'Check the name, times (end after start), amount (₹1 to ₹5,000) and target.');
  end;
  return (select i from jsonb_array_elements(ops_incentives()) i where i ->> 'id' = inc.id::text);
end $$;

-- Scheduler: settle ended shifts and target incentives ---------------------------------------------------------------

create function public.rider_settle() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  b record;
  inc rider_incentives;
  r record;
  shifts int := 0;
  bonuses int := 0;
  v_online int;
  v_earned bigint;
  v_topup bigint;
  len_s int;
begin
  -- Riders who stopped pinging are counted offline from their last ping.
  update rider_sessions s set ended_at = greatest(s.started_at, rp.last_seen_at + interval '1 minute')
  from rider_profiles rp
  where rp.user_id = s.rider_id and s.ended_at is null
    and (rp.last_seen_at is null or rp.last_seen_at < now() - interval '5 minutes');

  for b in select bk.id, bk.rider_id, s.starts_at, s.ends_at, s.hourly_minimum
           from shift_bookings bk join rider_shifts s on s.id = bk.shift_id
           where bk.status = 'booked' and s.status = 'open' and s.ends_at < now()
           for update of bk skip locked loop
    len_s := extract(epoch from b.ends_at - b.starts_at)::int;
    v_online := least(_online_s(b.rider_id, b.starts_at, b.ends_at), len_s);
    v_earned := (select coalesce(sum(e.amount), 0) from rider_earnings e join deliveries d on d.order_id = e.order_id
               where e.rider_id = b.rider_id and d.done_at >= b.starts_at and d.done_at < b.ends_at);
    v_topup := 0;
    if v_online >= len_s * 0.8 then
      v_topup := greatest(0, (b.hourly_minimum * v_online / 3600.0)::bigint - v_earned);
      v_topup := (v_topup / 100) * 100;
      if v_topup > 0 then
        insert into rider_earnings (rider_id, kind, amount, shift_booking_id, note)
        values (b.rider_id, 'incentive', v_topup, b.id,
                format('Shift minimum, %s to %s', to_char(_ist(b.starts_at), 'DD Mon HH24:MI'), to_char(_ist(b.ends_at), 'HH24:MI')))
        on conflict do nothing;
        perform _notify(b.rider_id, 'shift_topup', 'Shift minimum paid',
                        format('We added %s so your shift pays its minimum.', _rs(v_topup)), jsonb_build_object('booking_id', b.id));
      end if;
    end if;
    update shift_bookings set status = case when v_online >= len_s * 0.8 then 'completed' else 'missed' end,
      online_s = v_online, earned = v_earned, topup = v_topup, settled_at = now()
    where id = b.id;
    shifts := shifts + 1;
  end loop;

  for inc in select * from rider_incentives where kind = 'target' and is_active and settled_at is null and ends_at < now()
             for update skip locked loop
    for r in select rp.user_id from rider_profiles rp
             where rp.kyc_status = 'approved' and rp.fleet = 'own' and (inc.store_id is null or rp.home_store_id = inc.store_id)
               and _rider_done(rp.user_id, inc.starts_at, inc.ends_at, inc.store_id) >= inc.target_orders loop
      insert into rider_earnings (rider_id, kind, amount, incentive_id, note)
      values (r.user_id, 'incentive', inc.amount, inc.id, inc.name) on conflict do nothing;
      if found then
        bonuses := bonuses + 1;
        perform _notify(r.user_id, 'incentive_paid', 'Bonus earned',
                        format('You hit %s deliveries: %s added for %s.', inc.target_orders, _rs(inc.amount), inc.name),
                        jsonb_build_object('incentive_id', inc.id));
      end if;
    end loop;
    update rider_incentives set settled_at = now() where id = inc.id;
  end loop;
  return jsonb_build_object('shifts', shifts, 'bonuses', bonuses);
end $$;

-- Ops: rider lists and adding riders ---------------------------------------------------------------------------------

create or replace function public.ops_riders() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare week_start timestamptz := date_trunc('week', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', r.user_id, 'name', p.full_name, 'phone', p.phone, 'kyc_status', r.kyc_status,
    'vehicle_no', r.vehicle_no, 'store', s.code, 'store_id', r.home_store_id, 'fleet', r.fleet, 'partner', r.partner,
    'online', r.is_online and r.last_seen_at > now() - interval '2 minutes', 'last_seen_at', r.last_seen_at,
    'lat', _lat(r.last_location), 'lng', _lng(r.last_location),
    'active_order', (select o.order_no from deliveries d join orders o on o.id = d.order_id
                     where d.rider_id = r.user_id and d.status in ('assigned', 'picked_up', 'arrived') limit 1),
    'week_deliveries', _rider_done(r.user_id, week_start, now()),
    'week_pay', (select coalesce(sum(amount), 0) from rider_earnings where rider_id = r.user_id and created_at >= week_start),
    'documents', (select coalesce(jsonb_object_agg(k.doc_type, jsonb_build_object(
                    'id', k.id, 'status', k.status, 'note', k.note, 'file_path', k.file_path,
                    'uploaded_at', k.updated_at)), '{}')
                  from kyc_documents k where k.user_id = r.user_id),
    'docs_done', (select count(*) from kyc_documents k
                  where k.user_id = r.user_id and k.doc_type = any (_rider_docs()) and k.status <> 'rejected'))
    order by r.kyc_status, p.full_name), '[]')
    from rider_profiles r join profiles p on p.id = r.user_id left join stores s on s.id = r.home_store_id);
end $$;

-- 3PL partners with their riders and deliveries this week.
create function public.ops_rider_partners() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare week_start timestamptz := date_trunc('week', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'partner', partner, 'riders', riders, 'approved', approved, 'online', online, 'week_deliveries', week_deliveries,
    'week_pay', week_pay) order by partner), '[]')
    from (select r.partner, count(*) as riders, count(*) filter (where r.kyc_status = 'approved') as approved,
                 count(*) filter (where r.is_online and r.last_seen_at > now() - interval '2 minutes') as online,
                 sum(_rider_done(r.user_id, week_start, now())) as week_deliveries,
                 (select coalesce(sum(e.amount), 0) from rider_earnings e join rider_profiles x on x.user_id = e.rider_id
                  where x.partner = r.partner and e.created_at >= week_start) as week_pay
          from rider_profiles r where r.fleet = '3pl' group by r.partner) t);
end $$;

-- Adds a rider (own or 3PL) by phone number. Someone who hasn't signed in yet becomes a rider when they first do.
create function public.ops_add_rider(p_phone text, p_name text, p_store_code text, p_fleet text default 'own',
                                     p_partner text default null, p_vehicle_no text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  pid uuid;
  prole user_role;
  sid uuid;
  v_partner text := nullif(trim(p_partner), '');
begin
  perform _ops();
  if length(ph) = 10 then
    ph := '91' || ph;
  end if;
  if ph !~ '^91[6-9][0-9]{9}$' then
    perform _fail('BAD_PHONE', 'Enter a 10-digit Indian mobile number.');
  end if;
  select id into sid from stores where code = upper(p_store_code);
  if sid is null then
    perform _fail('STORE_REQUIRED', 'Choose the rider''s store.');
  end if;
  if p_fleet not in ('own', '3pl') then
    perform _fail('BAD_FLEET', 'Choose our own rider or 3PL.');
  end if;
  if p_fleet = '3pl' and v_partner is null then
    perform _fail('PARTNER_REQUIRED', 'Name the delivery partner, e.g. Shadowfax.');
  end if;
  if p_fleet = 'own' then
    v_partner := null;
  end if;

  select id, role into pid, prole from profiles where phone = ph;
  if pid is null then
    insert into app_config (key, value) values ('staff_invites', '{}') on conflict (key) do nothing;
    update app_config set value = value || jsonb_build_object(ph, jsonb_strip_nulls(jsonb_build_object(
      'role', 'rider', 'store', upper(p_store_code), 'name', nullif(trim(p_name), ''), 'fleet', p_fleet,
      'partner', v_partner, 'vehicle_no', nullif(upper(trim(p_vehicle_no)), ''))))
    where key = 'staff_invites';
    return jsonb_build_object('invited', true);
  end if;
  if prole not in ('customer', 'rider') then
    perform _fail('ROLE_TAKEN', format('This number belongs to a %s. Use another number.', replace(prole::text, '_', ' ')));
  end if;
  update profiles set role = 'rider', full_name = coalesce(nullif(trim(p_name), ''), full_name) where id = pid;
  insert into rider_profiles (user_id, home_store_id, fleet, partner, vehicle_no)
  values (pid, sid, p_fleet, v_partner, nullif(upper(trim(p_vehicle_no)), ''))
  on conflict (user_id) do update set home_store_id = excluded.home_store_id, fleet = excluded.fleet,
    partner = excluded.partner, vehicle_no = coalesce(excluded.vehicle_no, rider_profiles.vehicle_no);
  return jsonb_build_object('invited', false, 'user_id', pid);
end $$;

-- Moves a rider between our own fleet and a 3PL partner. Their future shift bookings are cancelled when they move
-- to 3PL.
create function public.ops_set_rider_fleet(p_user uuid, p_fleet text, p_partner text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); v_partner text := nullif(trim(p_partner), '');
begin
  if p_fleet not in ('own', '3pl') then
    perform _fail('BAD_FLEET', 'Choose our own rider or 3PL.');
  end if;
  if p_fleet = '3pl' and v_partner is null then
    perform _fail('PARTNER_REQUIRED', 'Name the delivery partner, e.g. Shadowfax.');
  end if;
  update rider_profiles set fleet = p_fleet, partner = case when p_fleet = '3pl' then v_partner end where user_id = p_user;
  if not found then
    perform _fail('RIDER_NOT_FOUND', 'Unknown rider.');
  end if;
  if p_fleet = '3pl' then
    update shift_bookings b set status = 'cancelled' from rider_shifts s
    where s.id = b.shift_id and b.rider_id = p_user and b.status = 'booked' and s.starts_at > now();
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_fleet', 'rider_profiles', p_user::text, jsonb_build_object('fleet', p_fleet, 'partner', v_partner));
  return (select r from jsonb_array_elements(ops_riders()) r where r ->> 'user_id' = p_user::text);
end $$;

-- Dispatch: on-shift riders get offers first, then our own riders, then 3PL riders; nearest first within each.
-- (Same as before apart from the first two sort keys.)
create or replace function public._dispatch(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  d deliveries;
  anchor geography;
  pick uuid;
  secs int := coalesce(_cfg('offer_seconds')::int, 20);
begin
  select * into o from orders where id = p_order;
  select * into d from deliveries where order_id = p_order for update;
  if d.id is null or d.status not in ('pending', 'offered') then
    return;
  end if;
  if d.mode = 'drone' then
    select pd.location into anchor from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = p_order;
  else
    select location into anchor from stores where id = o.store_id;
  end if;

  select rp.user_id into pick
  from rider_profiles rp
  where rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and (d.mode = 'drone' or rp.home_store_id = o.store_id)
    and not (rp.user_id = any (d.declined_by))
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                    and x.status = 'offered' and x.offer_expires_at > now())
  order by _on_shift(rp.user_id) desc, rp.fleet = 'own' desc, st_distance(coalesce(rp.last_location, anchor), anchor),
           rp.last_seen_at desc
  limit 1;

  if pick is null then
    -- Nobody free. Clear the decline list so everyone is asked again on the next round.
    update deliveries set status = 'pending', offered_to = null, offer_expires_at = null, declined_by = '{}'
    where id = d.id;
    return;
  end if;
  update deliveries set status = 'offered', offered_to = pick, offer_expires_at = now() + make_interval(secs => secs)
  where id = d.id;
  perform _notify(pick, 'delivery_offer', 'New order ' || o.order_no,
                  format('Accept within %s seconds.', secs), jsonb_build_object('order_id', o.id));
end $$;

create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' loop
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

select public._apply_grants();
