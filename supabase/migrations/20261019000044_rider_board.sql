-- Store Console riders page: today's order numbers for the store, and tracking one rider live (where they are, their
-- live orders with drop points, and the route of the current delivery).

-- Today at this store: delivered, not delivered yet, and cancelled (all, and by the customer themselves).
create function public.store_orders_today() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
  since timestamptz := _today_ist();
begin
  perform _require(_store_roles());
  sid := my_store_id();
  return (select jsonb_build_object(
    'delivered', count(*) filter (where o.delivered_at >= since),
    'undelivered', count(*) filter (where o.status in ('placed', 'confirmed', 'picking', 'packed', 'out_for_delivery',
                                                       'arrived', 'trying_on')),
    'cancelled', count(*) filter (where o.status = 'cancelled' and o.cancelled_at >= since),
    'cancelled_by_customer', count(*) filter (where o.status = 'cancelled' and o.cancelled_at >= since
                                              and exists (select 1 from order_events e where e.order_id = o.id
                                                          and e.kind = 'cancelled' and e.actor_id = o.customer_id)),
    'late', count(*) filter (where o.eta_at < now() and o.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')))
    from orders o
    where o.store_id = sid
      and (o.status not in ('delivered', 'completed', 'cancelled', 'return_requested')
           or coalesce(o.delivered_at, o.cancelled_at, o.placed_at) >= since));
end $$;

-- One rider, live: position and when it was last sent, their live orders with drop points, and the route of the
-- current delivery. Ops can track any rider; store people only their own store's.
create function public.store_rider_track(p_rider uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid := _store_scope(null);
begin
  if not is_ops() and (select home_store_id from rider_profiles where user_id = p_rider) is distinct from sid then
    perform _fail('RIDER_NOT_FOUND', 'This rider isn''t at your store.');
  end if;
  return (select jsonb_build_object(
    'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone, 'vehicle_no', rp.vehicle_no,
    'lat', _lat(rp.last_location), 'lng', _lng(rp.last_location),
    'seen_s', extract(epoch from now() - rp.last_seen_at)::int,
    'online', rp.is_online and rp.last_seen_at > now() - interval '2 minutes',
    'store', (select jsonb_build_object('name', s.name, 'lat', _lat(s.location), 'lng', _lng(s.location))
              from stores s where s.id = rp.home_store_id),
    'orders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_no', o.order_no, 'status', o.status, 'delivery', d.status, 'eta_at', o.eta_at,
                 'lat', (o.address_snapshot ->> 'lat')::float8, 'lng', (o.address_snapshot ->> 'lng')::float8,
                 'place', concat_ws(', ', o.address_snapshot ->> 'society', o.address_snapshot ->> 'label'))
                 order by d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = p_rider and d.status in ('assigned', 'picked_up', 'arrived')),
    'route', (select coalesce(jsonb_agg(jsonb_build_array(_lat(l.location), _lng(l.location)) order by l.recorded_at), '[]')
              from (select location, recorded_at from rider_locations
                    where rider_id = p_rider and order_id in (select order_id from deliveries where rider_id = p_rider
                                                              and status in ('picked_up', 'arrived'))
                    order by recorded_at desc limit 300) l))
    from rider_profiles rp join profiles p on p.id = rp.user_id where rp.user_id = p_rider);
end $$;

-- Same as 20261019000039 apart from each order's distance from the store (km, straight line) and its rider's id,
-- so the riders page can show how far an order goes and track its rider.
create or replace function public.store_board() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_store_roles());
  sid uuid := my_store_id();
begin
  update profiles set last_active_at = now() where id = uid;
  perform _assign_pickers(sid);
  return jsonb_build_object(
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name, 'open', coalesce(_store_open(id), false))
              from stores where id = sid),
    'orders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
                 'try_at_door', o.try_at_door, 'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'eta_at', o.eta_at,
                 'picker', (select jsonb_build_object('id', p.id, 'name', p.full_name) from profiles p where p.id = o.picker_id),
                 'assigned_at', o.picker_assigned_at,
                 'items', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
                 'km', round((st_distance(st.location, _point((o.address_snapshot ->> 'lat')::float8,
                                                              (o.address_snapshot ->> 'lng')::float8)) / 1000)::numeric, 1),
                 'rider', (select jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, 'Rider'), 'status', d.status)
                           from deliveries d join profiles p on p.id = coalesce(d.rider_id, d.offered_to)
                           where d.order_id = o.id)) order by o.confirmed_at nulls last, o.placed_at), '[]')
               from orders o join stores st on st.id = o.store_id
               where o.store_id = sid and o.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on')),
    'pickers', (select coalesce(jsonb_agg(x order by x ->> 'state' <> 'online', x ->> 'name'), '[]') from (
                 select jsonb_build_object(
                   'id', p.id, 'name', coalesce(p.full_name, 'Picker'), 'role', p.role, 'last_active_at', p.last_active_at,
                   'state', case when s.id is null then 'off' when s.break_since is not null then 'break'
                                 when p.last_active_at > now() - interval '3 minutes' then 'online' else 'no_signal' end,
                   'shift_started', s.started_at, 'break_since', s.break_since,
                   'open', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'order_no', o.order_no, 'status', o.status)
                                                     order by o.picker_assigned_at), '[]')
                            from orders o where o.picker_id = p.id and o.status in ('confirmed', 'picking')),
                   'today', _picker_today(p.id)) as x
                 from profiles p left join picker_shifts s on s.picker_id = p.id and s.ended_at is null
                 where p.store_id = sid and (p.role = 'store_staff' or s.id is not null)) t),
    'riders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'),
                 'state', case when not (rp.is_online and rp.last_seen_at > now() - interval '2 minutes') then 'offline'
                               when exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') then 'sos'
                               when d.status in ('picked_up', 'arrived') then 'delivering'
                               when d.status = 'assigned' then 'to_store'
                               when _cash_blocked(rp.user_id) then 'cash_limit'
                               when rp.returning_since is not null then 'returning'
                               else 'free' end,
                 'order_no', (select order_no from orders where id = d.order_id))
                 order by rp.is_online desc, p.full_name), '[]')
               from rider_profiles rp join profiles p on p.id = rp.user_id
               left join lateral (select * from deliveries x where x.rider_id = rp.user_id
                                  and x.status in ('assigned', 'picked_up', 'arrived') order by x.assigned_at desc limit 1) d on true
               where rp.home_store_id = sid and rp.kyc_status = 'approved'),
    'sla', _sla_live_json(sid),
    'max_orders', coalesce(_cfg('picker_max_orders')::int, 2));
end $$;

select public._apply_grants();
