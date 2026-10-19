-- Store Console phase 4: the fleet coordinator runs the store's riders. The console's rider functions (fleet, SOS,
-- skips, emergency rider steps) now also answer store people, limited to their own store: ops see every store as
-- before, a store person only riders whose home store is theirs. Who may act follows the plan: the fleet coordinator
-- for SOS first response, skips and back-at-store; the store manager and fleet coordinator assign and move riders;
-- assistant managers, managers and fleet coordinators see the fleet and take rider cash.

-- Ops: the store asked for (or every store). A store person: always their own store.
create function public._store_scope(p_store uuid) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if is_ops() then
    return p_store;
  end if;
  perform _require(array['assistant_store_manager', 'store_manager', 'fleet_coordinator']::user_role[]);
  return my_store_id();
end $$;

-- Ops, or the fleet coordinator of the rider's home store.
create function public._rider_actor(p_rider uuid) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if is_ops() then
    return _uid();
  end if;
  perform _require(array['fleet_coordinator']::user_role[]);
  if (select home_store_id from rider_profiles where user_id = p_rider) is distinct from my_store_id() then
    perform _fail('RIDER_NOT_FOUND', 'This rider isn''t at your store.');
  end if;
  return _uid();
end $$;

-- Ops, any emergency step; the store manager or fleet coordinator, only giving or taking a rider on their store's
-- orders, and only their store's riders.
create function public._order_actor(p_order uuid, p_action text, p jsonb) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if is_ops() then
    return _uid();
  end if;
  perform _require(array['store_manager', 'fleet_coordinator']::user_role[]);
  if p_action not in ('assign', 'unassign') then
    perform _fail('NOT_ALLOWED', 'Only Vestra ops can do this step.');
  end if;
  if (select store_id from orders where id = p_order) is distinct from my_store_id() then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order at your store.');
  end if;
  if p_action = 'assign' and (select home_store_id from rider_profiles where user_id = nullif(p ->> 'rider_id', '')::uuid)
                             is distinct from my_store_id() then
    perform _fail('RIDER_NOT_FOUND', 'Pick one of your store''s riders.');
  end if;
  return _uid();
end $$;

drop function public.ops_incidents(boolean);
-- Same as 20261016000018 apart from p_store and store people seeing their own store's alerts.
create function public.ops_incidents(p_open_only boolean default true, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  p_store := _store_scope(p_store);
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
          where (not p_open_only or status <> 'resolved' or resolved_at > now() - interval '1 hour')
            and (p_store is null or rider_id in (select user_id from rider_profiles where home_store_id = p_store))
          order by created_at desc limit 100) i
    join profiles p on p.id = i.rider_id
    left join rider_profiles rp on rp.user_id = i.rider_id
    left join stores s on s.id = rp.home_store_id
    left join orders o on o.id = i.order_id);
end $$;

drop function public.ops_rider_skips();
-- Same as 20261017000032 apart from store people seeing their own store.
create or replace function public.ops_fleet(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  p_store := _store_scope(p_store);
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
      'incidents', ops_incidents(true, p_store)));
end $$;

-- Same as 20261016000018 apart from the fleet coordinator answering their own store's riders.
create or replace function public.ops_ack_incident(p_incident uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _rider_actor((select rider_id from rider_incidents where id = p_incident)); inc rider_incidents;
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

-- Same as 20261017000033 apart from p_store and store people seeing their own store.
create or replace function public.ops_rider_skips(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  p_store := _store_scope(p_store);
  return jsonb_build_object(
    'limit', coalesce(_cfg('rejection_limit')::int, 3), 'fee', coalesce(_cfg('rejection_fee')::bigint, 1000),
    'riders', (select coalesce(jsonb_agg(x order by (x ->> 'skips')::int desc, x ->> 'name'), '[]') from (
      select jsonb_build_object(
        'user_id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone, 'store', s.code,
        'skips', _skips_today(rp.user_id), 'over', _over_skips(rp.user_id),
        'waived', (select count(*) from rider_rejections j where j.rider_id = rp.user_id and j.waived_at is not null
                   and j.created_at >= _today_ist()),
        'fees', (select coalesce(-sum(e.amount), 0) from rider_rejections j join rider_earnings e on e.id = j.penalty_id
                 where j.rider_id = rp.user_id and j.waived_at is null and j.created_at >= _today_ist()),
        'last_skip_at', (select max(created_at) from rider_rejections j where j.rider_id = rp.user_id),
        'skipped', (select coalesce(jsonb_agg(jsonb_build_object('order_no', o.order_no, 'at', j.created_at,
                                                                 'waived', j.waived_at is not null) order by j.created_at), '[]')
                    from rider_rejections j join orders o on o.id = j.order_id
                    where j.rider_id = rp.user_id and j.created_at >= _today_ist())) as x
      from rider_profiles rp join profiles p on p.id = rp.user_id left join stores s on s.id = rp.home_store_id
      where rp.kyc_status = 'approved' and (p_store is null or rp.home_store_id = p_store)) r));
end $$;

-- Same as 20261017000033 apart from the fleet coordinator clearing their own store's riders' skips.
create or replace function public.ops_waive_skips(p_rider uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _rider_actor(p_rider); n int;
begin
  with w as (
    update rider_rejections set waived_at = now(), waived_by = uid
    where rider_id = p_rider and waived_at is null and created_at >= _today_ist()
    returning penalty_id
  )
  delete from rider_earnings e using w where e.id = w.penalty_id and e.paid_at is null;
  get diagnostics n = row_count;
  perform _notify(p_rider, 'skips_waived', 'Today''s skips cleared',
                  'Vestra cleared your skips for today. Bonuses are back on.', '{}');
  return jsonb_build_object('fees_removed', n);
end $$;

-- Same as 20261017000032 apart from assistant managers and fleet coordinators taking cash too.
create or replace function public.store_take_cash(p_rider uuid, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator', 'ops', 'admin']::user_role[]);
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

create or replace function public.store_rider_cash() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(array['store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator']::user_role[]);
  sid := my_store_id();
  return (select coalesce(jsonb_agg(r order by (r ->> 'held')::bigint desc), '[]') from (
    select jsonb_build_object('user_id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'), 'phone_last4', right(p.phone, 4),
                              'held', _cash_held(rp.user_id), 'limit', _cash_limit(rp.user_id),
                              'blocked', _cash_blocked(rp.user_id)) as r
    from rider_profiles rp join profiles p on p.id = rp.user_id
    where rp.home_store_id = sid and _cash_held(rp.user_id) > 0) x);
end $$;

-- Same as 20261017000035 apart from store managers and fleet coordinators giving or taking riders (_order_actor).
create or replace function public.ops_order_action(p_order uuid, p_action text, p_reason text, p jsonb default '{}')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _order_actor(p_order, p_action, p);
  me text := current_setting('request.jwt.claim.sub', true);
  o orders;
  d deliveries;
  new_rider uuid;
  old_rider uuid;
  due payments;
  res jsonb;
  dispatched boolean;
  rid uuid;
begin
  if length(btrim(coalesce(p_reason, ''))) < 3 then
    perform _fail('REASON_REQUIRED', 'Say why you''re changing this order.');
  end if;
  select * into o from orders where id = p_order for update;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status in ('delivered', 'completed', 'return_requested', 'cancelled') then
    perform _fail('ORDER_CLOSED', format('This order is already %s.', replace(o.status::text, '_', ' ')));
  end if;
  select * into d from deliveries where order_id = o.id for update;
  perform _order_event(o.id, 'ops_override', jsonb_build_object('action', p_action, 'reason', btrim(p_reason)));

  case p_action
  when 'start_picking' then
    perform _set_status(o.id, array['confirmed']::order_status[], 'picking');

  when 'packed' then
    -- Without the pack scan: ops confirm the bag is right.
    perform _set_status(o.id, array['confirmed', 'picking']::order_status[], 'packed');
    if d.rider_id is not null and o.delivery_mode = 'rider' then
      perform _notify(d.rider_id, 'order_packed', o.order_no || ' is packed', 'Pick it up from the counter.',
                      jsonb_build_object('order_id', o.id));
    end if;

  when 'assign' then
    new_rider := nullif(p ->> 'rider_id', '')::uuid;
    if new_rider is null or not exists (select 1 from rider_profiles where user_id = new_rider and kyc_status = 'approved') then
      perform _fail('RIDER_NOT_FOUND', 'Pick an approved rider.');
    end if;
    if d.status not in ('pending', 'offered', 'assigned', 'picked_up', 'arrived') then
      perform _fail('BAD_STATUS', 'This delivery can''t take a rider now.');
    end if;
    old_rider := d.rider_id;
    if old_rider = new_rider then
      perform _fail('SAME_RIDER', 'This rider already has the order.');
    end if;
    -- After pickup the bag is with the old rider: the new rider takes it over where it is.
    update deliveries set rider_id = new_rider, offered_to = null, offer_expires_at = null,
      status = case when status in ('pending', 'offered') then 'assigned'::delivery_status else status end,
      assigned_at = now()
    where id = d.id;
    perform _notify(new_rider, 'ops_assigned', format('%s is yours', o.order_no),
                    'Vestra gave you this order. Open the app to start.', jsonb_build_object('order_id', o.id));
    if old_rider is not null then
      perform _notify(old_rider, 'ops_unassigned', format('%s moved to another rider', o.order_no),
                      btrim(p_reason), jsonb_build_object('order_id', o.id));
    end if;
    perform _notify(o.customer_id, 'rider_assigned', 'Rider assigned',
                    format('%s will deliver %s.', coalesce((select full_name from profiles where id = new_rider), 'Your rider'),
                           o.order_no), jsonb_build_object('order_id', o.id));

  when 'unassign' then
    if d.status not in ('offered', 'assigned') then
      perform _fail('BAD_STATUS', 'Only before pickup. Once a rider has the bag, assign another rider instead.');
    end if;
    old_rider := coalesce(d.rider_id, d.offered_to);
    update deliveries set status = 'pending', rider_id = null, offered_to = null, offer_expires_at = null,
      assigned_at = null, declined_by = array_append(declined_by, old_rider)
    where id = d.id;
    perform _notify(old_rider, 'ops_unassigned', format('%s was taken off you', o.order_no), btrim(p_reason),
                    jsonb_build_object('order_id', o.id));
    perform _dispatch(o.id);

  when 'dispatch' then
    if d.rider_id is null then
      perform _fail('NO_RIDER', 'Assign a rider first.');
    end if;
    perform _run_as(d.rider_id::text);
    perform rider_pickup(o.id, o.order_no);  -- the bag code is the order number

  when 'arrived' then
    if d.rider_id is null then
      perform _fail('NO_RIDER', 'Assign a rider first.');
    end if;
    perform _run_as(d.rider_id::text);
    perform rider_arrived(o.id, (o.address_snapshot ->> 'lat')::float8, (o.address_snapshot ->> 'lng')::float8);

  when 'settle', 'delivered' then
    if d.rider_id is null then
      perform _fail('NO_RIDER', 'Assign a rider first.');
    end if;
    perform _run_as(d.rider_id::text);
    if o.status = 'out_for_delivery' then
      perform rider_arrived(o.id, (o.address_snapshot ->> 'lat')::float8, (o.address_snapshot ->> 'lng')::float8);
    end if;
    -- Try-on: which pieces the customer handed back ([{order_item_id, qty}]); none means they kept everything.
    if o.final_total is null and (p_action = 'settle' or jsonb_array_length(coalesce(p -> 'returned', '[]')) > 0) then
      perform rider_finalize(o.id, coalesce(p -> 'returned', '[]'));
    end if;
    if p_action = 'delivered' then
      select * into o from orders where id = o.id;
      if o.final_total is null then
        perform rider_finalize(o.id, '[]');
        select * into o from orders where id = o.id;
      end if;
      if o.payment_method = 'pay_at_door' and o.final_total > 0
         and not exists (select 1 from payments where order_id = o.id and purpose = 'at_door' and status = 'captured') then
        case p ->> 'paid'
        when 'cash' then
          perform rider_take_cash(o.id);
        when 'upi' then
          select * into due from payments where order_id = o.id and purpose = 'at_door' order by created_at desc limit 1;
          insert into payments (order_id, purpose, method, amount, status, paid_at)
          values (o.id, 'at_door', 'upi', due.amount, 'captured', now());
        else
          perform _fail('PAYMENT_NEEDED', 'Say how the customer paid: cash to the rider, or UPI.');
        end case;
      end if;
      res := rider_complete(o.id, d.otp);
      if res ->> 'ok' <> 'true' then
        perform _fail('NOT_DELIVERED', coalesce(res ->> 'error', 'The delivery couldn''t be completed.'));
      end if;
    end if;

  when 'cancel' then
    dispatched := o.status in ('out_for_delivery', 'arrived', 'trying_on');
    if not dispatched then
      perform _cancel(o.id, array['placed', 'confirmed', 'picking', 'packed']::order_status[], btrim(p_reason));
    else
      -- Like _cancel, except the stock: it left the store at pickup (unreserved then), so nothing is unreserved
      -- now. The bag comes back through the store's Returns, which puts the pieces back on the shelf.
      perform _set_status(o.id, array['out_for_delivery', 'arrived', 'trying_on']::order_status[], 'cancelled');
      update orders set cancel_reason = btrim(p_reason) where id = o.id;
      update deliveries set status = 'cancelled', offered_to = null, offer_expires_at = null where order_id = o.id;
      if o.coupon_code is not null then
        update coupons set uses_left = uses_left + 1 where code = o.coupon_code and uses_left is not null;
      end if;
      if o.payment_status = 'paid' then
        -- A settled try-on may already have refunded the returned pieces.
        perform _refund(o.id, o.total - (select coalesce(sum(amount), 0) from refunds where order_id = o.id)::bigint,
                        'Order cancelled');
      end if;
      perform _notify(o.customer_id, 'order_cancelled', 'Order cancelled', format('%s was cancelled. %s', o.order_no,
                      case when o.payment_status = 'paid' then 'Your refund has started.' else '' end),
                      jsonb_build_object('order_id', o.id));
      insert into returns (order_id, kind, reason, status)
      values (o.id, 'at_door', 'Order cancelled by Vestra: ' || btrim(p_reason), 'requested') returning id into rid;
      insert into return_items (return_id, order_item_id, qty)
      select rid, i.id, i.qty - i.returned_qty from order_items i where i.order_id = o.id and i.qty > i.returned_qty;
      if d.rider_id is not null then
        perform _notify(d.rider_id, 'ops_cancelled', format('%s was cancelled', o.order_no),
                        'Bring the bag back to the store.', jsonb_build_object('order_id', o.id));
      end if;
    end if;

  else
    perform _fail('BAD_ACTION', 'Unknown action.');
  end case;

  perform _run_as(me);
  -- order_detail is the console's view; store people get the order's new state.
  if not is_ops() then
    return jsonb_build_object('status', (select status from orders where id = o.id),
                              'rider_id', (select rider_id from deliveries where order_id = o.id));
  end if;
  return order_detail(o.id);
end $$;

-- Fleet coordinator: a rider shown as returning is at the counter (for when their phone can't confirm it). Their last
-- position moves to the store too; their next ping replaces it.
create function public.store_rider_back(p_rider uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _rider_actor(p_rider);
  rp rider_profiles;
begin
  select * into rp from rider_profiles where user_id = p_rider for update;
  update rider_profiles set returning_since = null, last_location = (select location from stores where id = rp.home_store_id)
  where user_id = p_rider;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'back_at_store', 'rider_profiles', p_rider::text, '{}');
  if rp.is_online then
    perform _redispatch(rp.home_store_id);
  end if;
  return ops_fleet(rp.home_store_id);
end $$;

select public._apply_grants();
