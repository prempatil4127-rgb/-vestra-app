-- Honest busy-time delivery estimate. Next to each delivery time the customer app reads, add the top of the range
-- (eta_max, minutes) and busy (true when the store is short of riders). Existing keys are unchanged; the SLA, eta_at
-- and late logic are untouched.
-- Load is measured as surge does it (_surge_fee): orders waiting for a rider against free riders. Pressure is how many
-- orders, counting the new one, would have no free rider. Quiet (pressure 0): eta_max = eta + 3. Busy: eta + 3 + 5 a
-- waiting order, at most eta + 20 (the queue itself is already in eta through rider_wait_min; this is the spread).
-- order_detail also gets, for the order screen: eta_max_at and busy (while the order still waits for a rider),
-- delivery.signal_lost (rider's signal dropped after pickup, migration 151), rider_rating and can_rate_rider (152).

-- Orders at the store that would have no free rider, counting p_new new ones (1 for a quote, 0 for a placed order).
create or replace function public._eta_pressure(p_store uuid, p_new int default 1) returns int
language sql stable security definer set search_path = public, extensions as $$
  select case when p_store is null then 0
              else greatest(_waiting_for_rider(p_store) + p_new - _free_riders(p_store), 0) end
$$;

-- Minutes between the estimate and the top of the range.
create or replace function public._eta_spread_min(p_pressure int) returns int
language sql immutable as $$
  select case when coalesce(p_pressure, 0) <= 0 then 3  -- quiet: a narrow range
              else least(3 + 5 * p_pressure, 20) end      -- busy: 5 more minutes a waiting order, capped at 20
$$;

-- 20261114000143_live_rider_eta.sql, plus eta_max and busy.
create or replace function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null, 'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min + w.min,
    'eta_max', z.rider_eta_min + w.min + _eta_spread_min(w.pressure), 'busy', w.pressure > 0,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w.min), 'rider_wait_min', w.min,
    'no_riders', z.store_id is not null and _store_no_riders(z.store_id),
    'store_open', z.store_id is not null and coalesce(_store_open(z.store_id), false),
    'next_open_at', case when z.store_id is not null and not coalesce(_store_hours_open(z.store_id), false)
                         then _next_opening(z.store_id) end,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society)
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join lateral (select coalesce(_rider_wait_min(z.store_id), 0) as min, _eta_pressure(z.store_id) as pressure) w on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  where a.id = p_id
$$;

-- 20261114000143_live_rider_eta.sql, plus eta_max and busy.
create or replace function public.serviceability(p_lat float8, p_lng float8) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  pt geography := _point(p_lat, p_lng);
  z zones := _zone_at(pt);
  pd drone_pads := _pad_near(pt);
  s stores;
  w int;
  p int;
begin
  if z.id is null then
    return jsonb_build_object('serviceable', false);
  end if;
  select * into s from stores where id = z.store_id;
  w := _rider_wait_min(s.id);
  p := _eta_pressure(s.id);
  return jsonb_build_object(
    'serviceable', true, 'open', coalesce(_store_open(s.id), false), 'opens_at', to_char(s.opens_at, 'HH12:MI AM'),
    'no_riders', _store_no_riders(s.id), 'rider_wait_min', w,
    'store_id', s.id, 'store_name', s.name, 'zone_id', z.id, 'eta_min', z.rider_eta_min + w,
    'eta_max', z.rider_eta_min + w + _eta_spread_min(p), 'busy', p > 0,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w),
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society);
end $$;

-- 20261114000143_live_rider_eta.sql, plus eta_max (top of eta_min's range) and busy.
create or replace function public._search_store(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_uid uuid := (select id from profiles where id = auth.uid());
  v_home uuid;
  v_sid uuid;
  v_ok boolean := p_store is not null and exists (select 1 from stores where id = p_store and is_active);
begin
  select z.store_id into v_home
  from addresses a cross join lateral (select * from _zone_at(a.location)) z
  where a.user_id = v_uid and z.store_id is not null
  order by a.is_default desc, a.updated_at desc limit 1;
  if v_ok and (v_home is null or v_home = p_store
               or exists (select 1 from addresses a cross join lateral (select * from _zone_at(a.location)) z
                          where a.user_id = v_uid and z.store_id = p_store)) then
    v_sid := p_store;
  elsif v_home is not null then
    v_sid := v_home;
  else
    perform _fail('NOT_SERVICEABLE', 'We don''t deliver here yet.');
  end if;
  return (
    select jsonb_build_object('id', s.id, 'name', s.name, 'city', _city_of(s), 'state', _state_of(s),
             'eta_min', coalesce(greatest(mine.catalog_eta_min, mine.rider_eta_min + w.min),
                                 greatest(inner_z.catalog_eta_min, inner_z.rider_eta_min + w.min)),
             'eta_max', coalesce(greatest(mine.catalog_eta_min, mine.rider_eta_min + w.min),
                                 greatest(inner_z.catalog_eta_min, inner_z.rider_eta_min + w.min))
                        + _eta_spread_min(w.pressure),
             'busy', w.pressure > 0,
             'express_eta_min', coalesce(mine.rider_eta_min, inner_z.rider_eta_min) + w.min,
             'rider_wait_min', w.min, 'no_riders', _store_no_riders(s.id),
             'serviceable', case when v_uid is null or not exists (select 1 from addresses where user_id = v_uid) then null
                                 else mine.store_id is not null end,
             'changed', v_sid is distinct from p_store, 'open', coalesce(_store_open(s.id), false))
    from stores s
    cross join lateral (select _rider_wait_min(s.id) as min, _eta_pressure(s.id) as pressure) w
    left join lateral (select z.* from addresses a cross join lateral (select * from _zone_at(a.location)) z
                       where a.user_id = v_uid and z.store_id = s.id
                       order by a.is_default desc, a.updated_at desc limit 1) mine on true
    left join lateral (select * from zones z where z.store_id = s.id and z.is_active order by z.rider_eta_min limit 1) inner_z on true
    where s.id = v_sid);
end $$;

-- 20261114000143_live_rider_eta.sql, plus eta_max and busy (a drone doesn't wait for a rider: never busy).
create or replace function public._quote(p_uid uuid, p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                              p_coupon text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  a addresses;
  z zones;
  pd drone_pads;
  cp coupons;
  r record;
  lines jsonb := '[]';
  ok boolean := true;
  subtotal bigint := 0;
  weight int := 0;
  fee bigint;
  surge bigint := 0;
  disc bigint := 0;
  coupon_error text;
  v_code text := nullif(upper(trim(p_coupon)), '');
  drone_ok boolean;
  eta int;
  express boolean := true;
  wait int := 0;
  no_riders boolean;
  pressure int := 0;
begin
  select * into a from addresses where id = p_address and user_id = p_uid;
  if a.id is null then
    perform _fail('ADDRESS_NOT_FOUND', 'Pick a delivery address.');
  end if;
  z := _zone_at(a.location);
  if z.id is null then
    perform _fail('NOT_SERVICEABLE', 'We don''t deliver to this address yet.');
  end if;
  no_riders := _store_no_riders(z.store_id);
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    perform _fail('EMPTY_BAG', 'Your bag is empty.');
  end if;

  for r in
    with wanted as (
      select x.sku_id, sum(x.qty)::int as qty
      from jsonb_to_recordset(p_items) as x(sku_id uuid, qty int) group by x.sku_id
    )
    select w.sku_id, w.qty, s.id is not null as known, s.size, s.colour, s.colour_hex, s.price, s.mrp, s.weight_g,
           p.id as product_id, p.title, b.name as brand, coalesce(p.is_express, false) as is_express,
           (s.is_active and p.status = 'live' and b.status = 'approved') as sellable,
           greatest(coalesce(v.on_hand - v.reserved, 0), 0) as available,
           (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1) as image
    from wanted w
    left join skus s on s.id = w.sku_id
    left join products p on p.id = s.product_id
    left join brands b on b.id = p.brand_id
    left join inventory v on v.sku_id = s.id and v.store_id = z.store_id
    order by p.title, s.size
  loop
    if (select count(*) from jsonb_array_elements(lines)) >= 10 then
      perform _fail('BAG_TOO_BIG', 'You can order up to 10 different items at a time.');
    end if;
    lines := lines || jsonb_build_object(
      'sku_id', r.sku_id, 'product_id', r.product_id, 'title', r.title, 'brand', r.brand, 'size', r.size,
      'colour', r.colour, 'colour_hex', r.colour_hex, 'image', r.image, 'qty', r.qty, 'price', r.price,
      'mrp', r.mrp, 'available', r.available, 'is_express', r.is_express,
      'status', case when r.qty is null or r.qty < 1 or r.qty > 5 then 'bad_qty'
                     when not coalesce(r.known and r.sellable, false) then 'unavailable'
                     when r.available < r.qty then 'out_of_stock'
                     else 'ok' end);
    if r.qty is null or r.qty < 1 or r.qty > 5 or not coalesce(r.known and r.sellable, false) or r.available < r.qty then
      ok := false;
    else
      subtotal := subtotal + r.price * r.qty;
      express := express and r.is_express;
      weight := weight + r.weight_g * r.qty;
    end if;
  end loop;

  select * into pd from drone_pads where id = a.drone_pad_id and is_active;
  drone_ok := pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false) and weight <= pd.max_payload_g;

  if p_mode = 'drone' then
    fee := coalesce(_cfg('drone_fee')::bigint, 4900);
    eta := coalesce(pd.drone_eta_min, z.rider_eta_min);
  else
    fee := case when subtotal >= z.free_delivery_above then 0 else z.delivery_fee end;
    -- Charged even when delivery is free: it pays for getting a rider when there aren't enough.
    surge := _surge_fee(z.store_id);
    wait := _rider_wait_min(z.store_id);
    pressure := _eta_pressure(z.store_id);
    -- Express speed only when every piece in the bag is on the Express shelf and in stock here.
    eta := case when express and ok then z.rider_eta_min + wait else greatest(z.catalog_eta_min, z.rider_eta_min + wait) end;
  end if;

  if v_code is not null then
    select * into cp from coupons c where c.code = v_code;
    if cp.code is null or not cp.is_active or now() not between cp.valid_from and cp.valid_to then
      coupon_error := 'This coupon isn''t valid.';
    elsif cp.uses_left is not null and cp.uses_left <= 0 then
      coupon_error := 'This coupon has run out.';
    elsif subtotal < cp.min_order then
      coupon_error := format('Add items worth %s more to use this coupon.', _rs(cp.min_order - subtotal));
    elsif (select count(*) from orders o where o.customer_id = p_uid and o.coupon_code = cp.code
           and o.status <> 'cancelled') >= cp.per_user_limit then
      coupon_error := 'You''ve already used this coupon.';
    else
      disc := case when cp.kind = 'flat' then cp.value else subtotal * cp.value / 100 end;
      disc := least(disc, coalesce(cp.max_discount, disc), subtotal);
    end if;
  end if;

  return jsonb_build_object(
    'ok', ok, 'store_id', z.store_id, 'zone_id', z.id, 'lines', lines, 'subtotal', subtotal,
    'delivery_fee', fee + surge, 'surge_fee', surge, 'discount', disc, 'total', subtotal + fee + surge - disc,
    'coupon_code', case when coupon_error is null then v_code end, 'coupon_error', coupon_error,
    'eta_min', eta, 'eta_max', eta + _eta_spread_min(pressure), 'busy', pressure > 0,
    'express', express and ok, 'express_eta_min', z.rider_eta_min + wait,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + wait), 'rider_wait_min', wait, 'no_riders', no_riders, 'mode', p_mode, 'weight_g', weight, 'drone_available', drone_ok,
    'free_delivery_above', z.free_delivery_above, 'store_open', coalesce(_store_open(z.store_id), false)
                  or (p_mode = 'drone' and no_riders and coalesce(_store_hours_open(z.store_id), false)),
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000));
end $$;

-- 20261030000128_gift_wrap.sql, plus: eta_max_at and busy (while the order still waits for a rider, from the store's
-- load without counting this order twice; otherwise eta_at + 3 minutes and false), delivery.signal_lost,
-- rider_rating (the customer's own stars for the rider, or null) and can_rate_rider.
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
