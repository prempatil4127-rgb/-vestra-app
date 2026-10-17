-- Back to store: after a rider delivery the rider is "returning" and gets no new offers until they slide "Back at
-- store" in the rider app within back_at_store_m metres of their home store (200 by default; Console → Settings).
-- Riders still can't go offline mid-order (rider_set_online already refuses that). rider_jobs also carries each
-- active order's promised time (eta_at) so the rider app can sound its late siren.

insert into app_config (key, value, is_public) values ('back_at_store_m', '200', false) on conflict (key) do nothing;

alter table public.rider_profiles add column returning_since timestamptz;

create function public._rider_returning() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  update rider_profiles set returning_since = now() where user_id = new.rider_id;
  return new;
end $$;

create trigger deliveries_rider_returning after update of status on public.deliveries
for each row when (new.status = 'delivered' and old.status <> 'delivered' and new.mode = 'rider'
                   and new.rider_id is not null)
execute function public._rider_returning();

create function public.rider_back_at_store(p_lat float8, p_lng float8) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  dist int;
  max_m int := coalesce(_cfg('back_at_store_m')::int, 200);
begin
  select * into rp from rider_profiles where user_id = uid;
  if rp.returning_since is null then
    return rider_jobs();
  end if;
  select st_distance(_point(p_lat, p_lng), location)::int into dist from stores where id = rp.home_store_id;
  if dist is null or dist > max_m then
    perform _fail('NOT_AT_STORE', format('You''re %s m from the store. Get within %s m first.', coalesce(dist, 0), max_m));
  end if;
  update rider_profiles set returning_since = null, last_location = _point(p_lat, p_lng), last_seen_at = now()
  where user_id = uid;
  if rp.is_online then
    perform _redispatch(rp.home_store_id);
  end if;
  return rider_jobs();
end $$;

-- Same as 20261008000004 plus returning, back_at_store_m and each active order's eta_at.
create or replace function public.rider_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'online', coalesce(rp.is_online, false), 'kyc_status', rp.kyc_status,
    'returning', rp.returning_since is not null, 'back_at_store_m', coalesce(_cfg('back_at_store_m')::int, 200),
    'home', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
             from stores where id = rp.home_store_id),
    'offer', (select jsonb_build_object(
                'order_id', o.id, 'order_no', o.order_no, 'mode', o.delivery_mode,
                'expires_in', greatest(ceil(extract(epoch from d.offer_expires_at - now())), 0),
                'pickup', case when o.delivery_mode = 'drone'
                               then (select pd.society from drone_jobs j join drone_pads pd on pd.id = j.pad_id
                                     where j.order_id = o.id)
                               else (select name from stores where id = o.store_id) end,
                'drop', coalesce(o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark', 'Customer'),
                'items', (select sum(qty) from order_items where order_id = o.id),
                'try_at_door', o.try_at_door, 'pay', _rider_pay(o.id))
              from deliveries d join orders o on o.id = d.order_id
              where d.offered_to = uid and d.status = 'offered' and d.offer_expires_at > now()
              order by d.offer_expires_at limit 1),
    'active', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_status', d.status,
                 'mode', o.delivery_mode, 'try_at_door', o.try_at_door, 'payment_method', o.payment_method,
                 'eta_at', o.eta_at,
                 'payment_status', o.payment_status, 'total', o.total, 'final_total', o.final_total,
                 'amount_due', case when o.payment_method = 'pay_at_door' then o.final_total end,
                 'door_payment', (select status from payments where order_id = o.id and purpose = 'at_door'
                                  order by created_at desc limit 1),
                 'store', (select jsonb_build_object('name', name, 'address', address, 'lat', _lat(location),
                                                     'lng', _lng(location)) from stores where id = o.store_id),
                 'drop', o.address_snapshot - 'phone' - 'name',
                 'customer', jsonb_build_object('name', coalesce(o.address_snapshot ->> 'name', 'Customer'),
                                                'phone_last4', right(o.address_snapshot ->> 'phone', 4)),
                 'items', _order_items_json(o.id), 'pay', _rider_pay(o.id))
                 order by d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')),
    'today', (select jsonb_build_object('deliveries', count(distinct order_id), 'earnings', coalesce(sum(amount), 0))
              from rider_earnings where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today));
end $$;

-- Same as 20261016000018 apart from skipping returning riders.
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
    and rp.returning_since is null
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

-- Same as 20261017000030 apart from skipping returning riders (so surge sees them as busy).
create or replace function public._free_riders(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from rider_profiles rp
  where rp.home_store_id = p_store and rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes' and rp.returning_since is null
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id
                    and x.status = 'offered' and x.offer_expires_at > now())
$$;

-- Same as 20261016000020 apart from counting returning riders as not free.
create or replace function public._store_load(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with r as (
    select rp.user_id,
           exists (select 1 from deliveries d where d.rider_id = rp.user_id
                   and d.status in ('assigned', 'picked_up', 'arrived')) as busy,
           exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') as sos,
           rp.returning_since is not null as going_back
    from rider_profiles rp
    where rp.home_store_id = p_store and rp.kyc_status = 'approved'
      and rp.is_online and rp.last_seen_at > now() - interval '2 minutes'
  ), n as (
    select (select count(*) from deliveries d join orders o on o.id = d.order_id
            where o.store_id = p_store and d.mode = 'rider' and d.status in ('pending', 'offered')
              and o.status in ('confirmed', 'picking', 'packed'))::int as waiting,
           (select count(*) from r where not busy and not sos and not going_back)::int as free,
           (select count(*) from r where not sos)::int as online
  )
  select jsonb_build_object('waiting', waiting, 'free_riders', free, 'online_riders', online,
                            'load_factor', round(waiting::numeric / greatest(free, 1), 2))
  from n
$$;

-- Same as 20261016000018 apart from showing riders heading back after a delivery as returning.
create or replace function public.ops_fleet(p_store uuid default null) returns jsonb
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
             _on_shift(rp.user_id) as on_shift, rp.returning_since is not null as going_back,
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
        when going_back or coalesce(from_store_m, 0) > 300 then 'returning'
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

-- Same as 20261008000004 apart from offering the longest-waiting order first.
create or replace function public._redispatch(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare r record;
begin
  for r in
    select d.id, d.order_id, d.status, d.offered_to
    from deliveries d join orders o on o.id = d.order_id
    where (p_store is null or o.store_id = p_store)
      and o.status in ('confirmed', 'picking', 'packed', 'out_for_delivery')
      and (d.status = 'pending' or (d.status = 'offered' and d.offer_expires_at < now()))
    order by o.placed_at
  loop
    if r.status = 'offered' then
      update deliveries set declined_by = array_append(declined_by, r.offered_to), status = 'pending',
                            offered_to = null, offer_expires_at = null
      where id = r.id;
    end if;
    perform _dispatch(r.order_id);
  end loop;
end $$;

select public._apply_grants();
