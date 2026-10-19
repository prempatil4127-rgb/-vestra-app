-- Store Console riders page: the lists behind its numbers (delivered today, not delivered yet, running late, cancelled
-- by customers today), and one order's details for the store team: items and every charge, the customer and where
-- it goes, and the rider. Store people see only their own store's orders; the customer's delivery code is not shown.

create function public._store_order_in_view(o public.orders, p_view text) returns boolean
language sql stable as $$
  select case p_view
    when 'delivered' then o.delivered_at >= _today_ist()
    when 'undelivered' then o.status in ('placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on')
    when 'late' then o.eta_at < now() and o.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')
    when 'cancelled_by_customer' then o.status = 'cancelled' and o.cancelled_at >= _today_ist()
      and exists (select 1 from order_events e where e.order_id = o.id and e.kind = 'cancelled' and e.actor_id = o.customer_id)
    else false end
$$;

create function public.store_order_list(p_view text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid := _store_scope(null);
begin
  if p_view not in ('delivered', 'undelivered', 'late', 'cancelled_by_customer') then
    perform _fail('BAD_VIEW', 'Unknown list.');
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
            'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
            'placed_at', o.placed_at, 'eta_at', o.eta_at, 'delivered_at', o.delivered_at, 'cancelled_at', o.cancelled_at,
            'cancel_reason', o.cancel_reason, 'total', coalesce(o.final_total, o.total),
            'items', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
            'customer', (select full_name from profiles where id = o.customer_id),
            'rider', (select full_name from profiles where id = d.rider_id))
          order by coalesce(o.delivered_at, o.cancelled_at, o.eta_at) desc), '[]')
          from orders o left join deliveries d on d.order_id = o.id
          where (sid is null or o.store_id = sid)
            and (o.status not in ('delivered', 'completed', 'cancelled', 'return_requested')
                 or coalesce(o.delivered_at, o.cancelled_at, o.placed_at) >= _today_ist())
            and _store_order_in_view(o, p_view));
end $$;

create function public.store_order_detail(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid := _store_scope(null);
  o orders;
  d deliveries;
begin
  select * into o from orders where id = p_order and (sid is null or store_id = sid);
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order at your store.');
  end if;
  select * into d from deliveries where order_id = o.id;
  return jsonb_build_object(
    'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
    'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee - o.surge_fee, 'surge_fee', o.surge_fee,
    'discount', o.discount, 'coupon_code', o.coupon_code, 'total', o.total, 'final_total', o.final_total,
    'placed_at', o.placed_at, 'eta_at', o.eta_at, 'delivered_at', o.delivered_at,
    'cancelled_at', o.cancelled_at, 'cancel_reason', o.cancel_reason,
    'km', (select round((st_distance(s.location, _point((o.address_snapshot ->> 'lat')::float8,
                                                        (o.address_snapshot ->> 'lng')::float8)) / 1000)::numeric, 1)
           from stores s where s.id = o.store_id),
    'customer', (select jsonb_build_object('name', coalesce(full_name, 'Customer'), 'phone', phone)
                 from profiles where id = o.customer_id),
    'address', o.address_snapshot,
    'items', _order_items_json(o.id),
    'rider', (select jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone,
                                        'vehicle_no', rp.vehicle_no, 'status', d.status, 'picked_at', d.picked_at)
              from profiles p left join rider_profiles rp on rp.user_id = p.id where p.id = d.rider_id),
    'picker', (select full_name from profiles where id = o.picker_id));
end $$;

select public._apply_grants();
