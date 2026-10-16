-- Surge (high demand): when a store's free riders can't cover the orders already waiting for one, rider deliveries
-- from that store carry a surge fee on top of the delivery fee (₹15 by default; Console → Settings). The fee is part of
-- delivery_fee, so totals, pay-at-door amounts and refunds include it with no other change; orders.surge_fee keeps the
-- part that was surge for the bill and reports. Drone deliveries don't need a rider, so they never surge.

insert into app_config (key, value, is_public) values
  ('surge_enabled', 'true', false),
  ('surge_fee', '1500', false)
on conflict (key) do nothing;

alter table public.orders add column surge_fee bigint not null default 0 check (surge_fee >= 0);

-- Riders ready for a new order at this store: the same test dispatch uses (online, approved, seen in the last
-- 2 minutes, not on a delivery, not holding an offer).
create function public._free_riders(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from rider_profiles rp
  where rp.home_store_id = p_store and rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id
                    and x.status = 'offered' and x.offer_expires_at > now())
$$;

-- Confirmed rider orders at this store that no rider has taken yet.
create function public._waiting_for_rider(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from deliveries d join orders o on o.id = d.order_id
  where o.store_id = p_store and d.mode = 'rider' and d.status in ('pending', 'offered')
    and o.status in ('confirmed', 'picking', 'packed')
$$;

-- The surge fee for a new rider order from this store right now, or 0.
create function public._surge_fee(p_store uuid) returns bigint
language sql stable security definer set search_path = public, extensions as $$
  select case when coalesce(_cfg('surge_enabled')::boolean, false)
                   and _free_riders(p_store) <= _waiting_for_rider(p_store)
              then coalesce(_cfg('surge_fee')::bigint, 1500) else 0 end
$$;

-- For the customer app's "high demand" banner: whether there's a surge and how much, never rider counts.
create function public.store_surge(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('surge_fee', _surge_fee(p_store))
$$;

-- Checkout: as before (express migration), plus the surge fee on rider deliveries ------------------------------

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
begin
  select * into a from addresses where id = p_address and user_id = p_uid;
  if a.id is null then
    perform _fail('ADDRESS_NOT_FOUND', 'Pick a delivery address.');
  end if;
  z := _zone_at(a.location);
  if z.id is null then
    perform _fail('NOT_SERVICEABLE', 'We don''t deliver to this address yet.');
  end if;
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
    -- Express speed only when every piece in the bag is on the Express shelf and in stock here.
    eta := case when express and ok then z.rider_eta_min else greatest(z.catalog_eta_min, z.rider_eta_min) end;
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
    'eta_min', eta, 'express', express and ok, 'express_eta_min', z.rider_eta_min,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min), 'mode', p_mode, 'weight_g', weight, 'drone_available', drone_ok,
    'free_delivery_above', z.free_delivery_above, 'store_open', coalesce(_store_open(z.store_id), false),
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000));
end $$;

-- As before, plus: the order keeps its surge fee, and p_expected_total (the total the customer was shown) must still
-- be right, so a surge starting between the bag and "Place order" never charges more than they saw.
drop function public.place_order(uuid, jsonb, public.delivery_mode, boolean, public.payment_method, text);
create function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                   p_try_at_door boolean, p_payment public.payment_method,
                                   p_coupon text default null, p_expected_total bigint default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  q jsonb := _quote(uid, p_address, p_items, p_mode, p_coupon);
  store uuid := (q ->> 'store_id')::uuid;
  l record;
  o orders;
  a addresses;
  d uuid;
  jid uuid;
begin
  if not (q ->> 'ok')::boolean then
    perform _fail('BAG_CHANGED', 'Some items just sold out or changed. Check your bag.');
  end if;
  if p_expected_total is not null and p_expected_total <> (q ->> 'total')::bigint then
    perform _fail('PRICE_CHANGED', 'Delivery charges just changed. Check the new total and place your order again.');
  end if;
  if not (q ->> 'store_open')::boolean then
    perform _fail('STORE_CLOSED', 'Our store near you is closed right now.');
  end if;
  if q ->> 'coupon_error' is not null then
    perform _fail('COUPON_INVALID', q ->> 'coupon_error');
  end if;
  if p_mode = 'drone' and not (q ->> 'drone_available')::boolean then
    perform _fail('DRONE_UNAVAILABLE', 'Drone delivery isn''t available for this order. Choose rider delivery.');
  end if;
  if p_mode = 'drone' and p_try_at_door then
    perform _fail('TRY_ON_RIDER_ONLY', 'Try at the door works with rider delivery only.');
  end if;
  if p_mode = 'drone' and p_payment = 'pay_at_door' then
    perform _fail('PAY_ONLINE_FOR_DRONE', 'Drone orders are paid online.');
  end if;
  if p_payment = 'pay_at_door' and (q ->> 'total')::bigint > (q ->> 'pay_at_door_max')::bigint then
    perform _fail('PAY_ONLINE_REQUIRED',
                  format('Orders above %s need online payment.', _rs((q ->> 'pay_at_door_max')::bigint)));
  end if;

  -- Reserve stock. The WHERE clause and the inventory check constraint make overselling impossible.
  for l in select * from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int) loop
    update inventory set reserved = reserved + l.qty
    where store_id = store and sku_id = l.sku_id and on_hand - reserved >= l.qty;
    if not found then
      perform _fail('OUT_OF_STOCK', 'Someone just bought the last one. Check your bag.');
    end if;
  end loop;

  if q ->> 'coupon_code' is not null then
    update coupons set uses_left = uses_left - 1
    where code = q ->> 'coupon_code' and uses_left is not null and uses_left > 0;
    if not found and exists (select 1 from coupons where code = q ->> 'coupon_code' and uses_left is not null) then
      perform _fail('COUPON_INVALID', 'This coupon has run out.');
    end if;
  end if;

  select * into a from addresses where id = p_address;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, subtotal, delivery_fee, surge_fee, discount, total, coupon_code, eta_at, is_express)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'surge_fee')::bigint, (q ->> 'discount')::bigint,
          (q ->> 'total')::bigint, q ->> 'coupon_code', now() + make_interval(mins => (q ->> 'eta_min')::int),
          coalesce((q ->> 'express')::boolean, false))
  returning * into o;

  insert into order_items (order_id, sku_id, qty, unit_price)
  select o.id, x.sku_id, x.qty, x.price from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int, price bigint);

  insert into deliveries (order_id, mode, otp) values (o.id, p_mode, _otp()) returning id into d;
  if p_mode = 'drone' then
    insert into drone_jobs (order_id, partner, pad_id, payload_g)
    values (o.id, coalesce(_cfg('drone_partner') #>> '{}', 'manual'), a.drone_pad_id, (q ->> 'weight_g')::int)
    returning id into jid;
    update deliveries set drone_job_id = jid where id = d;
  end if;

  if p_payment = 'pay_at_door' then
    perform _confirm(o.id);
  end if;
  select * into o from orders where id = o.id;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total,
                            'payment_method', o.payment_method);
end $$;

-- Order screen (customer app and console): as before, plus the surge part of the delivery fee.
create or replace function public.order_detail(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  d deliveries;
  window_h int := coalesce(_cfg('return_window_hours')::int, 24);
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  select * into d from deliveries where order_id = o.id;
  return jsonb_build_object(
    'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
    'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee, 'surge_fee', o.surge_fee, 'discount', o.discount,
    'total', o.total, 'final_total', o.final_total, 'coupon_code', o.coupon_code, 'eta_at', o.eta_at,
    'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'delivered_at', o.delivered_at,
    'cancelled_at', o.cancelled_at, 'cancel_reason', o.cancel_reason, 'rating', o.rating,
    'address', o.address_snapshot,
    'store', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
              from stores where id = o.store_id),
    'items', _order_items_json(o.id),
    'delivery', jsonb_build_object(
      'status', d.status, 'otp', d.otp, 'assigned_at', d.assigned_at, 'picked_at', d.picked_at,
      'arrived_at', d.arrived_at,
      'rider_name', (select coalesce(full_name, 'Your rider') from profiles where id = d.rider_id),
      'rider_location', (select jsonb_build_object('lat', _lat(location), 'lng', _lng(location), 'at', recorded_at)
                         from rider_locations where order_id = o.id order by recorded_at desc limit 1)),
    'drone', (select jsonb_build_object('status', j.status, 'eta_at', j.eta_at, 'society', pd.society,
                                        'lat', _lat(pd.location), 'lng', _lng(pd.location))
              from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id),
    'amount_due', case when o.payment_method = 'pay_at_door' and o.status not in ('delivered', 'completed', 'cancelled',
                                                                                   'return_requested')
                       then coalesce(o.final_total, o.total) else 0 end,
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', amount, 'status', status, 'reason', reason,
                                                             'created_at', created_at) order by created_at), '[]')
                from refunds where order_id = o.id),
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

-- Console dashboard: as before, plus each store's free riders and current surge fee.
create or replace function public.ops_dashboard() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform _ops();
  return jsonb_build_object(
    'today', (select jsonb_build_object(
                'orders', count(*) filter (where status <> 'cancelled'),
                'cancelled', count(*) filter (where status = 'cancelled'),
                'delivered', count(*) filter (where status in ('delivered', 'return_requested', 'completed')),
                'gmv', coalesce(sum(coalesce(final_total, total)) filter (where status <> 'cancelled'), 0),
                'avg_delivery_min', round(avg(extract(epoch from delivered_at - placed_at) / 60)
                                          filter (where delivered_at is not null)::numeric, 1))
              from orders where (placed_at at time zone 'Asia/Kolkata')::date = today),
    'stores', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', s.id, 'code', s.code, 'name', s.name, 'open', coalesce(_store_open(s.id), false),
                 'queue', (select count(*) from orders where store_id = s.id and status in ('confirmed', 'picking', 'packed')),
                 'on_the_way', (select count(*) from orders where store_id = s.id
                                and status in ('out_for_delivery', 'arrived', 'trying_on')),
                 'late', (select count(*) from orders where store_id = s.id and eta_at < now()
                          and status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')),
                 'riders_online', (select count(*) from rider_profiles where home_store_id = s.id and is_online
                                   and last_seen_at > now() - interval '2 minutes'),
                 'riders_free', _free_riders(s.id), 'surge_fee', _surge_fee(s.id)) order by s.code), '[]')
               from stores s),
    'late_orders', (select coalesce(jsonb_agg(jsonb_build_object(
                      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'store', s.code,
                      'minutes_late', ceil(extract(epoch from now() - o.eta_at) / 60)) order by o.eta_at), '[]')
                    from (select * from orders where eta_at < now()
                          and status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')
                          order by eta_at limit 20) o join stores s on s.id = o.store_id),
    'drones_in_air', (select count(*) from drone_jobs where status = 'in_flight'),
    'needs_action', jsonb_build_object(
      'refunds', (select count(*) from refunds where status = 'pending_approval'),
      'listings', (select count(*) from products where status = 'in_review'),
      'brands', (select count(*) from brands where status = 'pending'),
      'rider_kyc', (select count(*) from rider_profiles where kyc_status = 'pending'),
      'tickets', (select count(*) from support_tickets where status = 'open'),
      'unassigned', (select count(*) from deliveries d join orders o on o.id = d.order_id
                     where d.status = 'pending' and o.status in ('confirmed', 'picking', 'packed'))));
end $$;

-- Settings: as before (search words migration), plus checks on the two surge settings, since a bad value would
-- stop every checkout.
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
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
