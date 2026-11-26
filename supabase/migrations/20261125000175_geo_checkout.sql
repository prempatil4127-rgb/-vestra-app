-- Geofencing phase 1: rings, live modes and special areas (migration 174) wherever serviceability, fees and ETA are
-- worked out. With no rings, no special areas and rain mode off, every answer is what it was.
-- _zone_at: among covering zones, one whose store can serve the pin now comes first (only weighed when two or more
-- zones cover it). _zone_for_bag: only stores that can serve the pin compete.
-- _address_json and serviceability: serviceable is false for a pin the geofence closes, with area_reason (null |
-- no_delivery | closed_area | rain | night | busy_edge) and area_msg (plain words); ETAs include the ring's, the
-- extra-fee areas' and rain's minutes; drone_available is false under a drone no-fly area (pin or pad), with
-- drone_reason 'no_fly'; new keys ring_min and cod_allowed.
-- _quote: a pin the geofence closes fails NOT_SERVICEABLE with area_msg as the hint and area_reason as the detail
-- (rain, night and busy edge only close rider delivery; a drone is closed by no_delivery areas only). Rider delivery
-- pays area_fee (ring + extra-fee areas) and rain_fee on top of the delivery fee, inside delivery_fee and the total
-- as surge is, and its ETA grows by their minutes. New keys: area_reason, area_msg, ring_min, area_fee, rain_fee,
-- cod_allowed, drone_reason.
-- place_order: pay at the door in a no-COD area fails COD_NOT_HERE. order_change_address: a new pin the geofence
-- closes fails NOT_SERVICEABLE like the quote.
-- ops_set_config: checks for the geofence settings. ops_dashboard: each store says rain_mode.

-- 20261008000003_customer.sql, plus: when several zones cover the pin, one whose store can serve it (now, or at its
-- next opening while it is closed) comes first.
-- shortcut: on every _search_store/_home_store/address call this runs _pin_rules once per covering zone when zones
-- overlap; fine at a few stores, cache the per-store rules for a request if overlapping zones grow.
create or replace function public._zone_at(p_pt extensions.geography) returns public.zones
language sql stable security definer set search_path = public, extensions as $$
  select z.* from zones z join stores s on s.id = z.store_id and s.is_active
  where z.is_active and st_covers(z.area, p_pt)
  order by case when count(*) over () > 1
                then not coalesce((_pin_rules(z.store_id, p_pt, _geo_at(z.store_id)) ->> 'served')::boolean, true) else false end,
           z.rider_eta_min
  limit 1
$$;

-- 20261124000158_checkout_store_choice.sql, plus: only stores the geofence lets serve this pin now compete.
-- The best covering store's fastest zone for this bag, or no row when fewer than two stores cover the point.
create or replace function public._zone_for_bag(p_uid uuid, p_pt extensions.geography, p_items jsonb) returns public.zones
language sql stable security definer set search_path = public, extensions as $$
  with cand as (
    select distinct on (z.store_id) z as zr, z.store_id, z.rider_eta_min, st_distance(s.location, p_pt) as dist
    from zones z join stores s on s.id = z.store_id and s.is_active
    where z.is_active and st_covers(z.area, p_pt)
      and coalesce((_pin_rules(z.store_id, p_pt, _geo_at(z.store_id)) ->> 'served')::boolean, true)
    order by z.store_id, z.rider_eta_min),
  bag as (
    select x.sku_id, sum(x.qty) as qty from jsonb_to_recordset(p_items) as x(sku_id uuid, qty int)
    where x.qty > 0 group by x.sku_id),
  m as (
    select c.*,
           (select sum(least(b.qty, greatest(coalesce(v.on_hand - v.reserved, 0), 0) + coalesce(h.qty, 0)))::numeric
                   / nullif(sum(b.qty), 0)
            from bag b
            left join inventory v on v.store_id = c.store_id and v.sku_id = b.sku_id
            left join bag_holds h on h.user_id = p_uid and h.store_id = c.store_id and h.sku_id = b.sku_id) as stock,
           _waiting_for_rider(c.store_id) as load, _free_riders(c.store_id) as free,
           coalesce(_store_open(c.store_id), false) as open
    from cand c)
  select (m.zr).* from m
  where (select count(*) from cand) > 1
  order by m.open desc,  -- a closed or paused store only when none is open
           0.4 * min(m.dist) over () / greatest(m.dist, 1)
         + 0.3 * coalesce(m.stock, 0)
         + 0.2 * (1 - m.load::numeric / greatest(max(m.load) over (), 1))
         + 0.1 * m.free::numeric / greatest(max(m.free) over (), 1) desc,
           m.rider_eta_min
  limit 1
$$;

-- 20261124000154_busy_eta.sql, plus the geofence (migration 174): serviceable is false where it closes the pin, with
-- area_reason and area_msg; ETAs add the ring's, extra-fee areas' and rain's minutes; drone_available is false under a
-- drone no-fly area (pin or pad) with drone_reason 'no_fly'; ring_min and cod_allowed.
create or replace function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null and coalesce((g.r ->> 'served')::boolean, false),
    'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min + w.min + g.eta,
    'eta_max', z.rider_eta_min + w.min + g.eta + _eta_spread_min(w.pressure), 'busy', w.pressure > 0,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w.min + g.eta), 'rider_wait_min', w.min,
    'no_riders', z.store_id is not null and _store_no_riders(z.store_id),
    'store_open', z.store_id is not null and coalesce(_store_open(z.store_id), false),
    'next_open_at', case when z.store_id is not null and not coalesce(_store_hours_open(z.store_id), false)
                         then _next_opening(z.store_id) end,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false) and not g.no_fly,
    'drone_reason', case when pd.id is not null and g.no_fly then 'no_fly' end,
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society,
    'area_reason', g.r ->> 'area_reason', 'area_msg', g.r ->> 'area_msg', 'ring_min', (g.r ->> 'ring_min')::int,
    'cod_allowed', coalesce((g.r ->> 'cod_allowed')::boolean, true))
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join lateral (select coalesce(_rider_wait_min(z.store_id), 0) as min, _eta_pressure(z.store_id) as pressure) w on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  cross join lateral (select r, coalesce((r ->> 'area_eta')::int, 0) + coalesce((r ->> 'rain_eta')::int, 0) as eta,
                             coalesce((r ->> 'no_fly')::boolean, false) or (pd.id is not null and _no_fly(z.store_id, pd.location)) as no_fly
                      from (select _pin_rules(z.store_id, a.location, _geo_at(z.store_id)) as r) x) g
  where a.id = p_id
$$;

-- 20261124000154_busy_eta.sql, plus the geofence (migration 174): a pin it closes is serviceable false with
-- area_reason, area_msg, store_id and store_name; otherwise ETAs add the geofence minutes, and the answer says
-- area_reason (null), area_msg (null), ring_min, area_fee, rain_fee, cod_allowed and drone_reason.
create or replace function public.serviceability(p_lat float8, p_lng float8) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  pt geography := _point(p_lat, p_lng);
  z zones := _zone_at(pt);
  pd drone_pads := _pad_near(pt);
  s stores;
  w int;
  p int;
  g jsonb;
  e int;
  nofly boolean;
begin
  if z.id is null then
    return jsonb_build_object('serviceable', false);
  end if;
  select * into s from stores where id = z.store_id;
  g := _pin_rules(s.id, pt, _geo_at(s.id));
  if not (g ->> 'served')::boolean then
    return jsonb_build_object('serviceable', false, 'area_reason', g ->> 'area_reason', 'area_msg', g ->> 'area_msg',
                              'store_id', s.id, 'store_name', s.name);
  end if;
  w := _rider_wait_min(s.id);
  p := _eta_pressure(s.id);
  e := (g ->> 'area_eta')::int + (g ->> 'rain_eta')::int;
  nofly := pd.id is not null and ((g ->> 'no_fly')::boolean or _no_fly(s.id, pd.location));
  return jsonb_build_object(
    'serviceable', true, 'open', coalesce(_store_open(s.id), false), 'opens_at', to_char(s.opens_at, 'HH12:MI AM'),
    'no_riders', _store_no_riders(s.id), 'rider_wait_min', w,
    'store_id', s.id, 'store_name', s.name, 'zone_id', z.id, 'eta_min', z.rider_eta_min + w + e,
    'eta_max', z.rider_eta_min + w + e + _eta_spread_min(p), 'busy', p > 0,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w + e),
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false) and not nofly,
    'drone_reason', case when nofly then 'no_fly' end,
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society,
    'area_reason', null, 'area_msg', null, 'ring_min', (g ->> 'ring_min')::int, 'area_fee', (g ->> 'area_fee')::bigint,
    'rain_fee', (g ->> 'rain_fee')::bigint, 'cod_allowed', (g ->> 'cod_allowed')::boolean);
end $$;

-- 20261124000170_checkout_limit.sql, plus the geofence (migration 174, see the top): NOT_SERVICEABLE (hint area_msg,
-- detail area_reason) for a pin it closes; rider delivery pays area_fee and rain_fee inside delivery_fee and the
-- total, and its ETAs grow by the geofence minutes; drone_available is false under a no-fly area (pin or pad); new
-- keys area_reason, area_msg, ring_min, area_fee, rain_fee, cod_allowed, drone_reason; without pay at the door here,
-- online_pay_msg only says to try again.
create or replace function public._quote(p_uid uuid, p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                         p_coupon text, p_drop uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  a addresses;
  z zones;
  pick zones;
  usual uuid;
  v_drop uuid;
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
  g jsonb;
  geo_fee bigint := 0;
  geo_eta int := 0;
  nofly boolean;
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
  if p_mode <> 'drone' and p_drop is null then
    pick := _zone_for_bag(p_uid, a.location, p_items);
    if pick.id is not null then
      usual := z.store_id;
      z := pick;
      -- An open rider order to this address keeps its store, so both ride together (and the second pays no fee).
      select zz.* into pick from orders o join zones zz on zz.id = o.zone_id and zz.is_active
      where o.customer_id = p_uid and o.address_id = a.id and o.delivery_mode = 'rider'
        and o.status in ('placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on')
        and st_covers(zz.area, a.location)
      order by o.placed_at desc limit 1;
      if pick.id is not null then
        z := pick;
      end if;
    end if;
  end if;
  -- The geofence: rain, night and busy edge only close rider delivery; no_delivery areas close drones too.
  g := _pin_rules(z.store_id, a.location, _geo_at(z.store_id));
  if not (g ->> 'served')::boolean and (p_mode <> 'drone' or g ->> 'area_reason' in ('no_delivery', 'closed_area')) then
    raise exception using message = 'NOT_SERVICEABLE', hint = g ->> 'area_msg', detail = g ->> 'area_reason',
                          errcode = 'P0001';
  end if;
  no_riders := _store_no_riders(z.store_id);
  if p_drop is not null and _drop_turn(p_uid, p_drop, z.store_id) then
    v_drop := p_drop;
  end if;

  for r in
    with wanted as (
      select x.sku_id, sum(x.qty)::int as qty
      from jsonb_to_recordset(p_items) as x(sku_id uuid, qty int) group by x.sku_id
    )
    select w.sku_id, w.qty, s.id is not null as known, s.size, s.colour, s.colour_hex,
           coalesce(ds.drop_price, s.price) as price, ds.sku_id is not null as is_drop, s.mrp, s.weight_g,
           p.id as product_id, p.title, b.name as brand, coalesce(p.is_express, false) as is_express,
           (s.is_active and p.status = 'live' and b.status = 'approved') as sellable,
           greatest(coalesce(v.on_hand - v.reserved, 0), 0) + coalesce(h.qty, 0) as available,
           (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1) as image
    from wanted w
    left join skus s on s.id = w.sku_id
    left join products p on p.id = s.product_id
    left join brands b on b.id = p.brand_id
    left join inventory v on v.sku_id = s.id and v.store_id = z.store_id
    left join bag_holds h on h.user_id = p_uid and h.store_id = z.store_id and h.sku_id = s.id
    left join drop_skus ds on ds.drop_id = v_drop and ds.sku_id = s.id
    order by p.title, s.size
  loop
    if (select count(*) from jsonb_array_elements(lines)) >= 10 then
      perform _fail('BAG_TOO_BIG', 'You can order up to 10 different items at a time.');
    end if;
    lines := lines || (jsonb_build_object(
      'sku_id', r.sku_id, 'product_id', r.product_id, 'title', r.title, 'brand', r.brand, 'size', r.size,
      'colour', r.colour, 'colour_hex', r.colour_hex, 'image', r.image, 'qty', r.qty, 'price', r.price,
      'mrp', r.mrp, 'available', r.available, 'is_express', r.is_express,
      'status', case when r.qty is null or r.qty < 1 or r.qty > 5 then 'bad_qty'
                     when not coalesce(r.known and r.sellable, false) then 'unavailable'
                     when r.available < r.qty then 'out_of_stock'
                     else 'ok' end)
      || case when r.is_drop then '{"drop": true}'::jsonb else '{}'::jsonb end);
    if r.qty is null or r.qty < 1 or r.qty > 5 or not coalesce(r.known and r.sellable, false) or r.available < r.qty then
      ok := false;
    else
      subtotal := subtotal + r.price * r.qty;
      express := express and r.is_express;
      weight := weight + r.weight_g * r.qty;
    end if;
  end loop;

  select * into pd from drone_pads where id = a.drone_pad_id and is_active;
  nofly := pd.id is not null and ((g ->> 'no_fly')::boolean or _no_fly(z.store_id, pd.location));
  drone_ok := pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false) and weight <= pd.max_payload_g
              and not nofly;

  if p_mode = 'drone' then
    fee := coalesce(_cfg('drone_fee')::bigint, 4900);
    eta := coalesce(pd.drone_eta_min, z.rider_eta_min);
  else
    fee := case when subtotal >= z.free_delivery_above then 0 else z.delivery_fee end;
    -- Charged even when delivery is free: it pays for getting a rider when there aren't enough.
    surge := _surge_fee(z.store_id);
    -- Also charged when delivery is free: the outer ring, extra-fee areas and rain cost the rider more.
    geo_fee := (g ->> 'area_fee')::bigint + (g ->> 'rain_fee')::bigint;
    geo_eta := (g ->> 'area_eta')::int + (g ->> 'rain_eta')::int;
    wait := _rider_wait_min(z.store_id);
    pressure := _eta_pressure(z.store_id);
    -- Express speed only when every piece in the bag is on the Express shelf and in stock here.
    eta := case when express and ok then z.rider_eta_min + wait + geo_eta
                else greatest(z.catalog_eta_min, z.rider_eta_min + wait + geo_eta) end;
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
    'delivery_fee', fee + surge + geo_fee, 'surge_fee', surge, 'discount', disc,
    'total', subtotal + fee + surge + geo_fee - disc,
    'coupon_code', case when coupon_error is null then v_code end, 'coupon_error', coupon_error,
    'eta_min', eta, 'eta_max', eta + _eta_spread_min(pressure), 'busy', pressure > 0,
    'express', express and ok, 'express_eta_min', z.rider_eta_min + wait + geo_eta,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + wait + geo_eta), 'rider_wait_min', wait, 'no_riders', no_riders, 'mode', p_mode, 'weight_g', weight, 'drone_available', drone_ok,
    'free_delivery_above', z.free_delivery_above, 'store_open', coalesce(_store_open(z.store_id), false)
                  or (p_mode = 'drone' and no_riders and coalesce(_store_hours_open(z.store_id), false)),
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000),
    'online_pay_down', _pay_down_s() > 0,
    'online_pay_msg', _pay_down_hint(case when p_mode = 'drone' or not (g ->> 'cod_allowed')::boolean
                                            or subtotal + fee + surge + geo_fee - disc > coalesce(_cfg('pay_at_door_max')::bigint, 1000000)
                                          then 'retry' else 'door' end),
    'area_reason', null, 'area_msg', null, 'ring_min', (g ->> 'ring_min')::int,
    'area_fee', case when p_mode = 'drone' then 0 else (g ->> 'area_fee')::bigint end,
    'rain_fee', case when p_mode = 'drone' then 0 else (g ->> 'rain_fee')::bigint end,
    'cod_allowed', (g ->> 'cod_allowed')::boolean, 'drone_reason', case when nofly then 'no_fly' end)
    || case when usual is not null
            then jsonb_build_object('store_changed', z.store_id <> usual, 'default_store_id', usual,
                                    'store_name', (select name from stores where id = z.store_id))
            else '{}'::jsonb end
    || case when v_drop is not null then jsonb_build_object('drop_id', v_drop) else '{}'::jsonb end;
end $$;

-- 20261124000170_checkout_limit.sql, plus the geofence: pay at the door where a no-COD area covers the pin fails
-- COD_NOT_HERE (and the payment switch's hint then only says to try again). A pin the geofence closes already fails
-- in _quote (NOT_SERVICEABLE). Area and rain fees arrive inside the quote's delivery_fee and total.
create or replace function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                              p_try_at_door boolean, p_payment public.payment_method,
                                              p_coupon text default null, p_expected_total bigint default null,
                                              p_use_wallet boolean default false,
                                              p_when_open boolean default false, p_gift boolean default false,
                                              p_gift_note text default null, p_drop uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid;
  q jsonb;
  store uuid;
  down text;
  l record;
  o orders;
  a addresses;
  d uuid;
  jid uuid;
  used bigint := 0;
  later timestamptz;
  fee bigint := case when p_try_at_door then coalesce(_cfg('try_at_door_fee')::bigint, 5000) else 0 end;
  gift bigint := case when p_gift then coalesce(_cfg('gift_wrap_fee')::bigint, 4900) else 0 end;
  note text := case when p_gift then nullif(trim(p_gift_note), '') end;
  dr drops;
  turn drop_queue;
  got int;
begin
  if jsonb_typeof(p_items) = 'array' and jsonb_array_length(p_items) > 10 then
    perform _fail('BAG_TOO_BIG', 'You can order up to 10 different items at a time.');
  end if;
  uid := _uid();
  perform _checkout_limit(uid, 'order');
  q := _quote(uid, p_address, p_items, p_mode, p_coupon, p_drop);
  store := (q ->> 'store_id')::uuid;
  -- Sale drop checks come first: a shopper whose turn it isn't is told so, not that the price changed.
  if p_drop is not null then
    select * into dr from drops where id = p_drop;
    if dr.id is null then
      perform _fail('DROP_NOT_FOUND', 'We couldn''t find that sale.');
    end if;
    if now() < dr.starts_at then
      perform _fail('DROP_NOT_STARTED', 'This sale hasn''t started yet.');
    end if;
    if now() >= dr.ends_at then
      perform _fail('DROP_OVER', 'This sale has ended.');
    end if;
    if dr.paused then
      perform _fail('DROP_PAUSED', 'The sale is paused for a moment. Stay in the queue.');
    end if;
    if dr.store_ids is not null and not (store = any (dr.store_ids)) then
      perform _fail('DROP_NOT_HERE', 'This sale isn''t on at your store.');
    end if;
    -- Locked: one checkout at a time per shopper, so the limit holds.
    select * into turn from drop_queue where drop_id = dr.id and user_id = uid for update;
    if turn.user_id is null or turn.status = 'waiting' then
      perform _fail('DROP_NOT_YOUR_TURN', 'It''s not your turn yet. Stay in the queue.');
    end if;
    if turn.status <> 'admitted' or turn.window_ends_at <= now() then
      perform _fail('DROP_WINDOW_OVER', 'Your turn ran out. Join the queue again.');
    end if;
    if (select coalesce(sum(x.qty), 0) from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int)
        join drop_skus ds on ds.drop_id = dr.id and ds.sku_id = x.sku_id)
       + (select count(*) from drop_tokens where drop_id = dr.id and user_id = uid and order_id is not null)
       > dr.per_customer_limit then
      perform _fail('DROP_LIMIT', format('You can buy up to %s from this sale.', dr.per_customer_limit));
    end if;
  end if;
  if char_length(note) > 200 then
    perform _fail('GIFT_NOTE_LONG', 'Keep the gift note under 200 characters.');
  end if;
  if not (q ->> 'ok')::boolean then
    perform _fail('BAG_CHANGED', 'Some items just sold out or changed. Check your bag.');
  end if;
  if p_expected_total is not null and p_expected_total <> (q ->> 'total')::bigint then
    perform _fail('PRICE_CHANGED', 'Delivery charges just changed. Check the new total and place your order again.');
  end if;
  if (q ->> 'no_riders')::boolean and p_mode <> 'drone' then
    perform _fail('NO_RIDERS', 'No riders are free right now. Try again in a few minutes.');
  end if;
  if not (q ->> 'store_open')::boolean and coalesce(p_when_open, false) then
    if p_mode = 'drone' then
      perform _fail('DRONE_WHEN_OPEN', 'Orders for later go by rider. Choose rider delivery.');
    end if;
    later := _next_opening(store);
  elsif not (q ->> 'store_open')::boolean then
    perform _fail('STORE_CLOSED', 'Our store near you is closed right now.');
  end if;
  if q ->> 'coupon_error' is not null then
    perform _fail('COUPON_INVALID', 'That coupon can''t be used on this order.');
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
  if p_payment = 'pay_at_door' and not coalesce((q ->> 'cod_allowed')::boolean, true) then
    perform _fail('COD_NOT_HERE', 'Pay online for this address.');
  end if;
  -- Payment safety switch: only when part of the order would be paid online (wallet money isn't).
  if p_payment = 'online' and (q ->> 'total')::bigint + fee + gift
                              > (case when p_use_wallet then _wallet_balance(uid) else 0 end) then
    down := _pay_down_hint(case when p_mode = 'drone' or (q ->> 'total')::bigint > (q ->> 'pay_at_door_max')::bigint
                                     or not coalesce((q ->> 'cod_allowed')::boolean, true)
                                then 'retry' else 'door' end);
  -- The try-at-door fee is paid online unless the wallet covers it (as _pay_now works it out).
  elsif p_payment = 'pay_at_door' and fee > 0
        and least(fee, (q ->> 'total')::bigint + fee + gift)
            > (case when p_use_wallet then _wallet_balance(uid) else 0 end) then
    down := _pay_down_hint('try_fee');
  end if;
  if down is not null then
    perform _fail('ONLINE_PAY_DOWN', down);
  end if;

  -- Reserve stock. The WHERE clause and the inventory check constraint make overselling impossible. The shopper's own
  -- held pieces at this store become part of the reservation and their other holds are given back, all in one pass in
  -- (store, sku) order, as save_bag and the hold sweeps lock stock. Holds are locked first, so an expiry can't give
  -- them back underneath us.
  perform 1 from bag_holds where user_id = uid for update;
  for l in with lines as (select x.sku_id, x.qty from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int)),
                held as (select store_id, sku_id, qty from bag_holds where user_id = uid)
           select coalesce(h.store_id, store) as store_id, coalesce(li.sku_id, h.sku_id) as sku_id,
                  coalesce(li.qty, 0) as qty, coalesce(h.qty, 0) as held
           from lines li full join held h on h.store_id = store and h.sku_id = li.sku_id
           order by 1, 2 loop
    if l.qty > 0 then
      update inventory set reserved = reserved + l.qty - l.held
      where store_id = l.store_id and sku_id = l.sku_id and on_hand - reserved + l.held >= l.qty;
      if not found then
        perform _fail('OUT_OF_STOCK', 'Someone just bought the last one. Check your bag.');
      end if;
    else
      update inventory set reserved = reserved - l.held where store_id = l.store_id and sku_id = l.sku_id;
    end if;
    if l.held > 0 then
      delete from bag_holds where user_id = uid and store_id = l.store_id and sku_id = l.sku_id;
    end if;
  end loop;

  if q ->> 'coupon_code' is not null then
    update coupons set uses_left = uses_left - 1
    where code = q ->> 'coupon_code' and uses_left is not null and uses_left > 0;
    if not found and exists (select 1 from coupons where code = q ->> 'coupon_code' and uses_left is not null) then
      perform _fail('COUPON_INVALID', 'That coupon can''t be used on this order.');
    end if;
  end if;

  select * into a from addresses where id = p_address;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, subtotal, delivery_fee, surge_fee, discount, total, coupon_code, eta_at, is_express, try_fee,
                      scheduled_for, gift_fee, gift_note)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'surge_fee')::bigint, (q ->> 'discount')::bigint,
          (q ->> 'total')::bigint + fee + gift, q ->> 'coupon_code', coalesce(later, now()) + make_interval(mins => (q ->> 'eta_min')::int
                                                     - case when later is null then 0 else (q ->> 'rider_wait_min')::int end),
          coalesce((q ->> 'express')::boolean, false), fee, later, gift, note)
  returning * into o;

  insert into order_items (order_id, sku_id, qty, unit_price)
  select o.id, x.sku_id, x.qty, x.price from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int, price bigint);

  -- Drop units: claimed without waiting on other checkouts (SKIP LOCKED); too few left at this store is a sell-out.
  if p_drop is not null then
    for l in select x.sku_id, x.qty from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int, "drop" boolean)
             where x."drop" loop
      update drop_tokens set order_id = o.id, user_id = uid, claimed_at = now()
      where id = any (array(select id from drop_tokens where drop_id = dr.id and sku_id = l.sku_id and store_id = store
                            and order_id is null order by id limit l.qty for update skip locked));
      get diagnostics got = row_count;
      if got < l.qty then
        perform _fail('DROP_SOLD_OUT', 'This sale just sold out.');
      end if;
    end loop;
  end if;

  insert into deliveries (order_id, mode, otp) values (o.id, p_mode, _otp()) returning id into d;
  if p_mode = 'drone' then
    insert into drone_jobs (order_id, partner, pad_id, payload_g)
    values (o.id, coalesce(_cfg('drone_partner') #>> '{}', 'manual'), a.drone_pad_id, (q ->> 'weight_g')::int)
    returning id into jid;
    update deliveries set drone_job_id = jid where id = d;
  end if;

  -- Wallet money goes first; whatever is left is paid online or at the door.
  if p_use_wallet then
    used := least(_wallet_balance(uid), o.total);
    if used > 0 then
      perform _wallet_add(uid, -used, 'order', o.order_no, o.id);
      insert into payments (order_id, purpose, amount, status, method, paid_at)
      values (o.id, 'wallet', used, 'captured', 'wallet', now());
    end if;
  end if;
  if p_payment = 'pay_at_door' then
    if _pay_now(o.id) = 0 then
      perform _confirm(o.id);  -- otherwise it waits for the try-at-door fee to be paid online
    end if;
  elsif used > 0 and used = o.total then
    update orders set payment_status = 'paid' where id = o.id;
    perform _confirm(o.id);
  end if;
  select * into o from orders where id = o.id;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total,
                            'payment_method', o.payment_method, 'wallet_used', used, 'to_pay', o.total - used,
                            'try_fee', o.try_fee, 'gift_fee', o.gift_fee, 'pay_now', _pay_now(o.id));
end $$;

-- 20261124000172_battery_lock.sql (every key kept), plus the geofence settings: ring minutes 5 to 30, rain_eta_add 0
-- to 60, rain_fee 0 to 20000 paise, peak_shrink_pressure 1 to 50, night_from and night_to as "HH:MM".
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  other date;
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key = 'pay_breaker' then
    perform _fail('NOT_ALLOWED', 'Use the online payment switch.');
  end if;
  if p_key in ('pay_breaker_s', 'pay_breaker_min_shoppers', 'order_rate_per_min', 'order_rate_per_hour',
               'quote_rate_per_min', 'drop_rate_per_min')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pay_breaker_s' then 30 else 1 end
                                           and case p_key when 'pay_breaker_s' then 1800 when 'order_rate_per_hour' then 500
                                                          when 'pay_breaker_min_shoppers' then 100 else 300 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: switch-off time 30 to 1800 seconds, shoppers 1 to 100, orders 1 '
                                 'to 300 a minute (1 to 500 an hour), quotes and sale checks 1 to 300 a minute.');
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
  if p_key = 'rider_cycle_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 5 and 120
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 5 to 120.');
  end if;
  if p_key in ('batch_max_orders', 'restock_cover_days', 'substitute_wait_s') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'substitute_wait_s' then 30 else 1 end
                                           and case p_key when 'batch_max_orders' then 5 when 'restock_cover_days' then 60
                                                          else 900 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: orders per trip 1 to 5 (1 turns batching off), cover days 1 to 60, '
                                 'substitute wait 30 to 900 seconds.');
  end if;
  if p_key in ('batch_max_drop_km', 'batch_kmph') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between case p_key when 'batch_kmph' then 5 else 0.1 end
                                           and case p_key when 'batch_kmph' then 60 else 10 end) then
    perform _fail('BAD_SETTING', 'Use a number: drop distance 0.1 to 10 km, speed 5 to 60 km/h.');
  end if;
  if p_key in ('rider_silent_s', 'near_push_m') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rider_silent_s' then 120 else 100 end
                                           and case p_key when 'rider_silent_s' then 900 else 3000 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: silent rider 120 to 900 seconds, near distance 100 to 3000 metres.');
  end if;
  if p_key = 'bag_hold_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 30
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 0 (off) to 30.');
  end if;
  if p_key in ('arrive_drop_m', 'rider_min_battery', 'pick_item_s', 'low_stock_alert_at') and not (
       jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pick_item_s' then 10 else 0 end
                                           and case p_key when 'arrive_drop_m' then 300 when 'pick_item_s' then 600
                                                          else 50 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: arrive distance 0 (off) to 300 metres, battery 0 (off) to 50%, '
                                 'pick time 10 to 600 seconds a piece, low stock 0 to 50 pieces.');
  end if;
  if p_key in ('rider_offline_battery', 'rider_online_battery') then
    if not (jsonb_typeof(p_value) = 'number'
            and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
            and (p_value #>> '{}')::numeric between 0 and case p_key when 'rider_offline_battery' then 50 else 100 end) then
      perform _fail('BAD_SETTING', 'Use a whole number: offline at 0 (off) to 50%, back online at 0 to 100%.');
    end if;
    if (case p_key when 'rider_offline_battery' then (p_value #>> '{}')::int > coalesce(_cfg('rider_online_battery')::int, 20)
                   else (p_value #>> '{}')::int < coalesce(_cfg('rider_offline_battery')::int, 12) end) then
      perform _fail('BAD_SETTING', 'The battery to go back online must be at least the one that takes a rider offline.');
    end if;
  end if;
  if p_key in ('rejection_limit', 'rejection_fee') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and case p_key when 'rejection_limit' then 50 else 100000 end
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number: skips 0 to 50, fee in paise 0 to 100000 (1000 = ₹10).');
  end if;
  if p_key = 'store_theme' and p_value not in ('"diwali"'::jsonb, '"default"'::jsonb) then
    perform _fail('BAD_SETTING', 'Use "diwali" or "default".');
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') then
    p_value := coalesce(p_value, 'null'); -- clearing a date arrives as SQL null: store it as "no date"
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') and jsonb_typeof(p_value) <> 'null' then
    if jsonb_typeof(p_value) <> 'string' or (p_value #>> '{}') !~ '^\d{4}-\d{2}-\d{2}$' then
      perform _fail('BAD_DATE', 'Use a date like "2026-10-20", or null for no date.');
    end if;
    begin
      perform (p_value #>> '{}')::date;
    exception when others then
      perform _fail('BAD_DATE', 'That date doesn''t exist.');
    end;
    select (value #>> '{}')::date into other from app_config
    where key = case p_key when 'store_theme_from' then 'store_theme_to' else 'store_theme_from' end;
    if other is not null and (case p_key when 'store_theme_from' then (p_value #>> '{}')::date > other
                                          else (p_value #>> '{}')::date < other end) then
      perform _fail('BAD_DATE', 'The end date can''t be before the start date.');
    end if;
  end if;
  -- Geofence (migration 174).
  if p_key in ('rain_ring_min', 'night_ring_min', 'peak_ring_min', 'rain_eta_add', 'rain_fee', 'peak_shrink_pressure')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rain_eta_add' then 0 when 'rain_fee' then 0
                                                          when 'peak_shrink_pressure' then 1 else 5 end
                                           and case p_key when 'rain_eta_add' then 60 when 'rain_fee' then 20000
                                                          when 'peak_shrink_pressure' then 50 else 30 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: rings 5 to 30 minutes, rain time 0 to 60 minutes, rain fee 0 to '
                                 '20000 paise (₹200), busy level 1 to 50.');
  end if;
  if p_key in ('night_from', 'night_to') and not (jsonb_typeof(p_value) = 'string'
       and (p_value #>> '{}') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') then
    perform _fail('BAD_SETTING', 'Use a time like "23:00".');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

-- 20261017000030_surge.sql, plus rain_mode for each store (the Console's rain switch).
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
                 'riders_free', _free_riders(s.id), 'surge_fee', _surge_fee(s.id), 'rain_mode', s.rain_mode)
                 order by s.code), '[]')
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

-- 20261124000158_checkout_store_choice.sql, plus the geofence, judged when the order is delivered (now, or its
-- scheduled time): a new address it closes for this order's store (a no_delivery area or closure, or outside the ring
-- rain, night or peak allow) fails NOT_SERVICEABLE, with area_msg as the hint and area_reason as the detail, as the
-- quote does; a pay-at-door order can't move into a no-COD area (COD_NOT_HERE); an address with a higher area fee
-- (ring + extra-fee areas) than the order's own is OTHER_AREA, since the order's price can't change. The ETA moves by
-- the difference in the two addresses' geofence minutes.
create or replace function public.order_change_address(p_order uuid, p_address uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _changeable(p_order);
  a addresses;
  at timestamptz := greatest(coalesce(o.scheduled_for, now()), now());
  g jsonb;
  was jsonb := _pin_rules(o.store_id, _point((o.address_snapshot ->> 'lat')::float8, (o.address_snapshot ->> 'lng')::float8),
                          greatest(coalesce(o.scheduled_for, now()), now()));
begin
  if o.delivery_mode = 'drone' then
    perform _fail('DRONE_ADDRESS', 'Drone orders land on a fixed pad, so the address can''t change.');
  end if;
  if exists (select 1 from deliveries where combined_with = o.id or (order_id = o.id and combined_with is not null)) then
    perform _fail('ORDER_COMBINED', 'This order is coming together with your other order, so its address can''t change.');
  end if;
  select * into a from addresses where id = p_address and user_id = o.customer_id;
  if a.id is null then
    perform _fail('ADDRESS_NOT_FOUND', 'Pick one of your saved addresses.');
  end if;
  if not coalesce(st_covers((select area from zones where id = o.zone_id), a.location), false) then
    perform _fail('OTHER_AREA', 'That address is outside this order''s delivery area. Cancel and order again for it.');
  end if;
  g := _pin_rules(o.store_id, a.location, at);
  if not (g ->> 'served')::boolean then
    raise exception using message = 'NOT_SERVICEABLE', hint = g ->> 'area_msg', detail = g ->> 'area_reason',
                          errcode = 'P0001';
  end if;
  if o.payment_method = 'pay_at_door' and not (g ->> 'cod_allowed')::boolean then
    perform _fail('COD_NOT_HERE', 'Pay online for this address.');
  end if;
  if (g ->> 'area_fee')::bigint > coalesce((was ->> 'area_fee')::bigint, 0) then
    perform _fail('OTHER_AREA', 'That address costs more to deliver to. Cancel and order again for this address.');
  end if;
  update orders set address_id = a.id,
         address_snapshot = _address_json(a.id) || jsonb_build_object('name', o.address_snapshot -> 'name',
                                                                      'phone', o.address_snapshot -> 'phone'),
         eta_at = eta_at + make_interval(mins => (g ->> 'area_eta')::int - coalesce((was ->> 'area_eta')::int, 0))
  where id = o.id;
  return order_detail(o.id);
end $$;

select public._apply_grants();
