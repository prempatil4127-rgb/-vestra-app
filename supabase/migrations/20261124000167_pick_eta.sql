-- Pick time estimate for the customer. A store's seconds per piece = its pick time (first 'picking' to first 'packed'
-- order event) over the pieces picked, for orders placed in the last 14 days; with fewer than 3 such orders it is
-- pick_item_s (60 by default, Console setting). Kept between 10 and 600 seconds so one odd order can't make it silly.
-- order_detail: 'pick_eta_s' = seconds until the order should be packed: pieces x that while confirmed (waiting for or
-- with a picker), less the time spent so far while picking (never below 0), null in any other status (packed on).
-- Only those two statuses do the work, once per call. (The Picker app keeps its own pick_allowed_s countdown.)

insert into app_config (key, value, is_public) values ('pick_item_s', '60', false) on conflict (key) do nothing;

-- A store's recent orders (pick history here; sales in the low-stock check, migration 168).
create index if not exists orders_store_placed_idx on public.orders (store_id, placed_at);

create or replace function public._pick_item_s(p_store uuid) returns float8
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(case when count(*) >= 3 then least(greatest(sum(t.secs) / nullif(sum(t.pieces), 0), 10), 600) end,
                  coalesce(_cfg('pick_item_s')::float8, 60))
  from (select extract(epoch from pk.at - pi.at)::float8 as secs,
               (select sum(qty) from order_items where order_id = o.id)::float8 as pieces
        from orders o
        cross join lateral (select min(at) as at from order_events where order_id = o.id and kind = 'picking') pi
        cross join lateral (select min(at) as at from order_events where order_id = o.id and kind = 'packed') pk
        where o.store_id = p_store and o.placed_at > now() - interval '14 days' and pk.at > pi.at) t
$$;

-- Seconds until the order should be packed, or null when it isn't waiting to be picked or being picked.
create or replace function public._pick_eta_s(p_order uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select greatest(round((select sum(qty) from order_items where order_id = o.id) * _pick_item_s(o.store_id)
                        - case when o.status = 'picking' then coalesce(extract(epoch from now() -
                            (select min(at) from order_events where order_id = o.id and kind = 'picking')), 0)
                          else 0 end), 0)::int
  from orders o where o.id = p_order and o.status in ('confirmed', 'picking')
$$;

-- 20261124000154_busy_eta.sql, plus pick_eta_s.
create or replace function public.order_detail(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  d deliveries;
  window_h int := coalesce(_cfg('return_window_hours')::int, 24);
  pressure int := 0;
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  select * into d from deliveries where order_id = o.id;
  if d.mode = 'rider' and d.status in ('pending', 'offered') and o.status in ('placed', 'confirmed', 'picking', 'packed') then
    pressure := _eta_pressure(o.store_id, 0);
  end if;
  return jsonb_build_object(
    'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
    'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee, 'surge_fee', o.surge_fee, 'discount', o.discount,
    'total', o.total, 'final_total', o.final_total, 'coupon_code', o.coupon_code, 'eta_at', o.eta_at,
    'eta_max_at', o.eta_at + make_interval(mins => _eta_spread_min(pressure)), 'busy', pressure > 0,
    'pick_eta_s', _pick_eta_s(o.id),
    'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'delivered_at', o.delivered_at,
    'cancelled_at', o.cancelled_at, 'cancel_reason', o.cancel_reason, 'rating', o.rating,
    'rider_rating', (select rating from rider_ratings where order_id = o.id),
    'can_rate_rider', coalesce(d.mode = 'rider' and d.rider_id is not null and d.status = 'delivered'
                               and o.customer_id = uid and not exists (select 1 from rider_ratings where order_id = o.id),
                               false),
    'address', o.address_snapshot,
    'store', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
              from stores where id = o.store_id),
    'items', _order_items_json(o.id),
    'delivery', jsonb_build_object(
      'status', d.status, 'otp', d.otp, 'assigned_at', d.assigned_at, 'picked_at', d.picked_at,
      'arrived_at', d.arrived_at, 'signal_lost', d.silent_alert_at is not null,
      'rider_name', (select coalesce(full_name, 'Your rider') from profiles where id = d.rider_id),
      'rider_location', (select jsonb_build_object('lat', _lat(location), 'lng', _lng(location), 'at', recorded_at)
                         from rider_locations where order_id = o.id order by recorded_at desc limit 1)),
    'drone', (select jsonb_build_object('status', j.status, 'eta_at', j.eta_at, 'society', pd.society,
                                        'lat', _lat(pd.location), 'lng', _lng(pd.location))
              from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id),
    'amount_due', case when o.payment_method = 'pay_at_door' and o.status not in ('delivered', 'completed', 'cancelled',
                                                                                   'return_requested')
                       then greatest(coalesce(o.final_total, o.total) - _prepaid(o.id), 0) else 0 end,
    'try_fee', o.try_fee, 'scheduled_for', o.scheduled_for, 'gift_fee', o.gift_fee, 'gift_note', o.gift_note,
    'together_with', coalesce((select order_no from orders where id = d.combined_with), (select xo.order_no from deliveries x join orders xo on xo.id = x.order_id where x.combined_with = o.id and x.status <> 'cancelled' limit 1)), 'door_choice', o.door_choice, 'pay_now', _pay_now(o.id), 'prepaid', _prepaid(o.id),
    'wallet_used', _wallet_paid(o.id),
    'exchange_of', (select order_no from orders x where x.id = o.exchange_of),
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', rf.amount, 'status', rf.status, 'reason', rf.reason,
                                                             'created_at', rf.created_at,
                                                             'to_wallet', coalesce(pm.purpose = 'wallet', false))
                                          order by rf.created_at), '[]')
                from refunds rf left join payments pm on pm.id = rf.payment_id where rf.order_id = o.id),
    'returns', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'status', r.status,
                                                             'reason', r.reason) order by r.created_at), '[]')
                from returns r where r.order_id = o.id),
    'can_cancel', o.status in ('placed', 'confirmed'),
    'can_return', o.status = 'delivered' and o.delivered_at > now() - make_interval(hours => window_h)
                  and exists (select 1 from order_items where order_id = o.id and qty > returned_qty),
    'timeline', (select coalesce(jsonb_agg(jsonb_build_object('status', after ->> 'status', 'at', created_at)
                                           order by id), '[]')
                 from audit_logs where table_name = 'orders' and action = 'status' and row_id = o.id::text));
end $$;

select public._apply_grants();
