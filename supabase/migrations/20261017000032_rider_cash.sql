-- Rider cash: customers can pay the rider cash at the door. Each rider may hold up to a limit (₹500 for riders with
-- fewer than 50 deliveries, ₹1000 after; Console → Settings). Over the limit they finish the order in hand but get no
-- new offers until they deposit the cash at their store counter or by UPI from the rider app's Cash screen.

insert into app_config (key, value, is_public) values
  ('cash_limit_new', '50000', false),
  ('cash_limit', '100000', false),
  ('cash_new_rider_deliveries', '50', false)
on conflict (key) do nothing;

-- One row per cash movement: collected at a door (+), or deposited at a store or online (-).
create table public.rider_cash (
  id uuid primary key default gen_random_uuid(),
  rider_id uuid not null references public.profiles (id),
  kind text not null check (kind in ('collected', 'deposit_store', 'deposit_online')),
  amount bigint not null check (amount > 0),
  -- Online deposits are pending until Razorpay confirms them.
  status text not null default 'done' check (status in ('pending', 'done')),
  order_id uuid references public.orders (id),
  store_id uuid references public.stores (id),
  recorded_by uuid references public.profiles (id),
  provider_order_id text unique,
  provider_payment_id text,
  created_at timestamptz not null default now()
);
create index rider_cash_rider_idx on public.rider_cash (rider_id);
alter table public.rider_cash enable row level security;

create function public._cash_held(p_rider uuid) returns bigint
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(sum(case when kind = 'collected' then amount else -amount end), 0)::bigint
  from rider_cash where rider_id = p_rider and status = 'done'
$$;

create function public._cash_limit(p_rider uuid) returns bigint
language sql stable security definer set search_path = public, extensions as $$
  select case when (select count(*) from deliveries where rider_id = p_rider and status = 'delivered')
                   < coalesce(_cfg('cash_new_rider_deliveries')::int, 50)
              then coalesce(_cfg('cash_limit_new')::bigint, 50000)
              else coalesce(_cfg('cash_limit')::bigint, 100000) end
$$;

create function public._cash_blocked(p_rider uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select _cash_held(p_rider) > _cash_limit(p_rider)
$$;

-- After a deposit: tell the rider and offer them any order waiting at their store.
create function public._cash_settled(p_rider uuid, p_amount bigint) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _notify(p_rider, 'cash_deposit', 'Deposit received',
                  format('%s deposited. You hold %s now.', _rs(p_amount), _rs(_cash_held(p_rider))), '{}');
  perform _redispatch((select home_store_id from rider_profiles where user_id = p_rider));
end $$;

-- Rider: the customer paid the door bill in cash. Its own payment row, so a UPI QR paid later is refunded.
create function public.rider_take_cash(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  p payments;
begin
  select * into o from orders where id = d.order_id;
  if o.payment_method <> 'pay_at_door' then
    perform _fail('PAID_ONLINE', 'This order was paid online.');
  end if;
  select * into p from payments where order_id = o.id and purpose = 'at_door' order by created_at desc limit 1;
  if p.id is null then
    perform _fail('NOTHING_TO_PAY', 'Settle the bill first.');
  end if;
  if p.status = 'captured' then
    perform _fail('ALREADY_PAID', 'This bill is already paid.');
  end if;
  insert into payments (order_id, purpose, method, amount, status, paid_at)
  values (o.id, 'at_door', 'cash', p.amount, 'captured', now());
  insert into rider_cash (rider_id, kind, amount, order_id, store_id)
  values (d.rider_id, 'collected', p.amount, o.id, o.store_id);
  return rider_jobs();
end $$;

-- Rider: the Cash screen.
create function public.rider_cash_summary() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  done int := (select count(*) from deliveries where rider_id = uid and status = 'delivered');
  new_upto int := coalesce(_cfg('cash_new_rider_deliveries')::int, 50);
begin
  return jsonb_build_object(
    'rider_id', uid, 'held', _cash_held(uid), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid),
    'deliveries', done, 'new_rider', done < new_upto, 'new_rider_deliveries', new_upto,
    'limit_new', coalesce(_cfg('cash_limit_new')::bigint, 50000), 'limit_regular', coalesce(_cfg('cash_limit')::bigint, 100000),
    'store', (select jsonb_build_object('name', s.name, 'address', s.address) from rider_profiles rp
              join stores s on s.id = rp.home_store_id where rp.user_id = uid),
    'recent', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'amount', c.amount, 'status', c.status,
                                                            'order_no', o.order_no, 'at', c.created_at)
                                         order by c.created_at desc), '[]')
               from (select * from rider_cash where rider_id = uid order by created_at desc limit 30) c
               left join orders o on o.id = c.order_id));
end $$;

-- Server (rider-deposit-qr): a UPI QR code for the rider's cash was created; it counts once Razorpay confirms it.
create function public.register_rider_deposit(p_rider uuid, p_provider_order text, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_amount <= 0 or p_amount > _cash_held(p_rider) then
    perform _fail('BAD_AMOUNT', 'Deposit up to the cash you hold.');
  end if;
  insert into rider_cash (rider_id, kind, amount, status, provider_order_id)
  values (p_rider, 'deposit_online', p_amount, 'pending', p_provider_order);
  return jsonb_build_object('ok', true);
end $$;

-- Store staff (for riders of their store) or ops: cash handed in at the counter.
create function public.store_take_cash(p_rider uuid, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_staff', 'store_manager', 'ops', 'admin']::user_role[]);
  home uuid := (select home_store_id from rider_profiles where user_id = p_rider);
begin
  if home is null or (not is_ops() and home is distinct from my_store_id()) then
    perform _fail('RIDER_NOT_FOUND', 'This rider isn''t at your store.');
  end if;
  if p_amount is null or p_amount <= 0 or p_amount > _cash_held(p_rider) then
    perform _fail('BAD_AMOUNT', format('Take up to %s, the cash this rider holds.', _rs(_cash_held(p_rider))));
  end if;
  insert into rider_cash (rider_id, kind, amount, store_id, recorded_by) values (p_rider, 'deposit_store', p_amount, home, uid);
  perform _cash_settled(p_rider, p_amount);
  return jsonb_build_object('held', _cash_held(p_rider));
end $$;

-- Store staff: riders of this store holding cash.
create function public.store_rider_cash() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  sid := my_store_id();
  return (select coalesce(jsonb_agg(r order by (r ->> 'held')::bigint desc), '[]') from (
    select jsonb_build_object('user_id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'), 'phone_last4', right(p.phone, 4),
                              'held', _cash_held(rp.user_id), 'limit', _cash_limit(rp.user_id),
                              'blocked', _cash_blocked(rp.user_id)) as r
    from rider_profiles rp join profiles p on p.id = rp.user_id
    where rp.home_store_id = sid and _cash_held(rp.user_id) > 0) x);
end $$;

-- Ops: every approved rider's cash.
create function public.ops_rider_cash() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(r order by (r ->> 'blocked')::boolean desc, (r ->> 'held')::bigint desc), '[]') from (
    select jsonb_build_object('user_id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone,
                              'store', s.code, 'held', _cash_held(rp.user_id), 'limit', _cash_limit(rp.user_id),
                              'blocked', _cash_blocked(rp.user_id),
                              'deliveries', (select count(*) from deliveries where rider_id = rp.user_id and status = 'delivered'),
                              'last_deposit_at', (select max(created_at) from rider_cash where rider_id = rp.user_id
                                                  and kind <> 'collected' and status = 'done')) as r
    from rider_profiles rp join profiles p on p.id = rp.user_id left join stores s on s.id = rp.home_store_id
    where rp.kyc_status = 'approved') x);
end $$;


-- Same as 20261017000031 apart from skipping riders over their cash limit.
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
    and rp.returning_since is null and not _cash_blocked(rp.user_id)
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

-- Same as 20261017000031 apart from skipping riders over their cash limit.
create or replace function public._free_riders(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from rider_profiles rp
  where rp.home_store_id = p_store and rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes' and rp.returning_since is null
    and not _cash_blocked(rp.user_id)
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id
                    and x.status = 'offered' and x.offer_expires_at > now())
$$;

-- Same as 20261017000031 apart from counting riders over their cash limit as not free.
create or replace function public._store_load(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with r as (
    select rp.user_id,
           exists (select 1 from deliveries d where d.rider_id = rp.user_id
                   and d.status in ('assigned', 'picked_up', 'arrived')) as busy,
           exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') as sos,
           rp.returning_since is not null or _cash_blocked(rp.user_id) as going_back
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

-- Same as 20261017000031 plus the cash the rider holds.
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
    'cash', jsonb_build_object('held', _cash_held(uid), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid)),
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

-- Same as 20261017000031 apart from the cash_limit state and each rider's cash.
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
             _cash_blocked(rp.user_id) as cash_blocked, _cash_held(rp.user_id) as cash_held,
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
        when cash_blocked then 'cash_limit'
        when going_back or coalesce(from_store_m, 0) > 300 then 'returning'
        else 'idle' end as state
      from r
    )
    select jsonb_build_object(
      'riders', (select coalesce(jsonb_agg(jsonb_build_object(
                   'user_id', user_id, 'name', name, 'phone', phone, 'vehicle_no', vehicle_no, 'store_id', store_id,
                   'store', store, 'lat', lat, 'lng', lng, 'seen_s', seen_s, 'state', state, 'order_no', order_no,
                   'order_id', order_id, 'on_shift', on_shift, 'done_today', done_today, 'from_store_m', from_store_m,
                   'fleet', fleet, 'partner', partner, 'cash_held', cash_held)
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

-- Same as 20261008000004 plus rider cash deposits, and a refund when a door bill is paid twice.
create or replace function public.confirm_payment(p_provider_order text, p_provider_payment text, p_method text, p_amount bigint)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p payments; o orders; c rider_cash;
begin
  -- A rider's online cash deposit (a UPI QR code from rider-deposit-qr).
  select * into c from rider_cash where provider_order_id = p_provider_order for update;
  if c.id is not null then
    if c.status = 'done' then
      return jsonb_build_object('ok', true, 'duplicate', true);
    end if;
    if p_amount <> c.amount then
      perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', c.amount, p_amount));
    end if;
    update rider_cash set status = 'done', provider_payment_id = p_provider_payment where id = c.id;
    perform _cash_settled(c.rider_id, c.amount);
    return jsonb_build_object('ok', true);
  end if;

  select * into p from payments where provider_order_id = p_provider_order for update;
  if p.id is null then
    perform _fail('PAYMENT_NOT_FOUND', 'Unknown payment.');
  end if;
  if p.status = 'captured' then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;
  if p_amount <> p.amount then
    perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', p.amount, p_amount));
  end if;
  update payments set status = 'captured', provider_payment_id = p_provider_payment, method = p_method, paid_at = now()
  where id = p.id;
  select * into o from orders where id = p.order_id;
  if p.purpose = 'order' then
    update orders set payment_status = 'paid' where id = o.id;
    if o.status = 'placed' then
      perform _confirm(o.id);
    elsif o.status = 'cancelled' then
      perform _refund(o.id, p.amount, 'Paid after the order was cancelled');
    end if;
  end if;
  -- The customer paid cash and then the UPI QR as well: give the UPI payment back.
  if p.purpose = 'at_door' and exists (select 1 from payments where order_id = p.order_id and purpose = 'at_door'
                                       and status = 'captured' and id <> p.id) then
    perform _refund(o.id, p.amount, 'Paid at the door twice (cash and UPI)');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Same as 20261017000030 plus checks for the cash limits.
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key in ('search_hints', 'popular_searches') and not (
       jsonb_typeof(p_value) = 'array'
       and jsonb_array_length(p_value) between 1 and 20
       and not exists (select 1 from jsonb_array_elements(p_value) w
                       where jsonb_typeof(w) <> 'string' or length(btrim(w #>> '{}')) not between 1 and 30)) then
    perform _fail('BAD_WORDS', 'Use 1 to 20 words or short phrases, each up to 30 letters.');
  end if;
  if p_key = 'surge_enabled' and jsonb_typeof(p_value) <> 'boolean' then
    perform _fail('BAD_SETTING', 'Use true or false.');
  end if;
  if p_key = 'surge_fee' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SURGE_FEE', 'The surge fee is in paise: a whole number from 0 to 10000 (₹0 to ₹100).');
  end if;
  if p_key in ('cash_limit', 'cash_limit_new', 'cash_new_rider_deliveries') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number (limits are in paise: 50000 = ₹500).');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

-- Same as 20261016000020 with register_rider_deposit kept for the server (Edge Functions).
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit'];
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
