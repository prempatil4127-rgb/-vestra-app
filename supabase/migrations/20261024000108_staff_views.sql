-- Staff can see what shoppers did in the customer app:
-- * Console's order list carries the time an order is booked for (orders placed while the store was closed).
-- * The store board lists those booked orders, so the store knows what comes in at opening.
-- * ops_account_deletions: why shoppers deleted their accounts (the reason only; the account is gone).

create or replace function public.ops_orders(p_status public.order_status default null, p_query text default null,
                                  p_limit int default 50, p_offset int default 0, p_today boolean default false,
                                  p_store uuid default null, p_view text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  term text := nullif(lower(trim(p_query)), '');
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform _ops();
  if p_view is not null and p_view not in ('active', 'late', 'unassigned', 'delivered', 'drone_flying') then
    perform _fail('BAD_VIEW', 'Unknown view.');
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'store', s.code, 'mode', o.delivery_mode,
      'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
      'total', coalesce(o.final_total, o.total), 'placed_at', o.placed_at, 'eta_at', o.eta_at, 'scheduled_for', o.scheduled_for,
      'delivered_at', o.delivered_at, 'cancel_reason', o.cancel_reason,
      'customer', o.address_snapshot ->> 'name', 'phone', o.address_snapshot ->> 'phone',
      'society', o.address_snapshot ->> 'society',
      'delivery_status', d.status, 'rider', (select full_name from profiles where id = d.rider_id))
      order by o.placed_at desc), '[]')
    from (select * from orders x
          where (p_status is null or x.status = p_status)
            and (not p_today or (x.placed_at at time zone 'Asia/Kolkata')::date = today)
            and (p_store is null or x.store_id = p_store)
            and (p_view is null
                 or (p_view = 'active' and x.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on'))
                 -- the same orders the dashboard counts as late
                 or (p_view = 'late' and x.eta_at < now()
                     and x.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived'))
                 or (p_view = 'unassigned' and x.status in ('confirmed', 'picking', 'packed')
                     and exists (select 1 from deliveries y where y.order_id = x.id and y.status = 'pending'))
                 or (p_view = 'delivered' and x.status in ('delivered', 'return_requested', 'completed'))
                 or (p_view = 'drone_flying' and exists (select 1 from drone_jobs j where j.order_id = x.id and j.status = 'in_flight')))
            and (term is null or lower(x.order_no) like '%' || term || '%'
                 or coalesce(x.address_snapshot ->> 'phone', '') like '%' || term || '%'
                 or lower(coalesce(x.address_snapshot ->> 'name', '')) like '%' || term || '%')
          order by x.placed_at desc
          limit least(greatest(p_limit, 1), 200) offset greatest(p_offset, 0)) o
    join stores s on s.id = o.store_id
    left join deliveries d on d.order_id = o.id);
end $$;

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
    -- Paid orders booked while the store was closed; they come in at opening time.
    'booked', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'order_no', o.order_no, 'scheduled_for', o.scheduled_for,
                                                            'items', (select coalesce(sum(qty), 0) from order_items where order_id = o.id))
                                         order by o.scheduled_for), '[]')
               from orders o where o.store_id = sid and o.status = 'placed' and o.scheduled_for > now()),
    'sla', _sla_live_json(sid),
    'max_orders', coalesce(_cfg('picker_max_orders')::int, 2));
end $$;

create function public.ops_account_deletions() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object('reason', reason, 'created_at', created_at) order by created_at desc), '[]')
          from (select * from account_deletions order by created_at desc limit 200) d);
end $$;

select public._apply_grants();
