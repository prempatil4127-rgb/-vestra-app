-- Vestra Pass at checkout (the Pass itself is migration 189). While the shopper's Pass is active, a rider order pays
-- no delivery fee (whatever the bag's value), no high-demand surge fee, no rain fee and no try-at-door fee; the
-- ride-time ring and extra-fee area fees stay. Drone orders are unchanged. The quote says pass_active and pass_saved
-- (paise waived on this order); the order keeps pass_saved (its fees waived, try-at-door included), which my_pass adds
-- up.

alter table public.orders add column if not exists pass_saved bigint not null default 0 check (pass_saved >= 0);

-- 20261124000170_checkout_limit.sql, plus p_try_at_door (optional, rider orders): the quote says try_fee (the
-- try-at-door fee charged: 0 without try at the door, 0 with an active Pass) and total includes it, so the total the
-- app sends back as p_expected_total covers it; with a Pass, pass_saved also counts the waived fee.
drop function if exists public.quote_order(uuid, jsonb, public.delivery_mode, text, uuid);
create or replace function public.quote_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode default 'rider',
                                              p_coupon text default null, p_drop uuid default null,
                                              p_try_at_door boolean default false) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  uid uuid;
  q jsonb;
  tf bigint := 0;
begin
  if jsonb_typeof(p_items) = 'array' and jsonb_array_length(p_items) > 10 then
    perform _fail('BAG_TOO_BIG', 'You can order up to 10 different items at a time.');
  end if;
  uid := _uid();
  perform _checkout_limit(uid, 'quote');
  q := _quote(uid, p_address, p_items, p_mode, p_coupon, p_drop);
  if coalesce(p_try_at_door, false) and p_mode <> 'drone' then
    tf := coalesce(_cfg('try_at_door_fee')::bigint, 5000);
    if (q ->> 'pass_active')::boolean then
      q := q || jsonb_build_object('pass_saved', (q ->> 'pass_saved')::bigint + tf);
      tf := 0;
    end if;
  end if;
  return q || jsonb_build_object('try_fee', tf, 'total', (q ->> 'total')::bigint + tf);
end $$;

-- 20261126000178_society_snap.sql, plus the Vestra Pass: with an active Pass, rider delivery pays no delivery fee,
-- surge fee or rain fee (delivery_fee, surge_fee and rain_fee say 0); pass_active and pass_saved (what they would
-- have been) are new keys.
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
  pass_on boolean := _pass_active(p_uid);
  saved bigint := 0;
  rain bigint := 0;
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
    rain := (g ->> 'rain_fee')::bigint;
    -- Vestra Pass: no delivery, surge or rain fee (the ring and extra-fee area fees stay).
    if pass_on then
      saved := fee + surge + rain;
      fee := 0;
      surge := 0;
      rain := 0;
    end if;
    geo_fee := (g ->> 'area_fee')::bigint + rain;
    geo_eta := (g ->> 'area_eta')::int + (g ->> 'rain_eta')::int
               + case when a.society_id is not null then coalesce(_society_inside_min(a.society_id), 0) else 0 end;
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
    'rain_fee', case when p_mode = 'drone' then 0 else rain end,
    'cod_allowed', (g ->> 'cod_allowed')::boolean, 'drone_reason', case when nofly then 'no_fly' end,
    'pass_active', pass_on, 'pass_saved', saved)
    || case when usual is not null
            then jsonb_build_object('store_changed', z.store_id <> usual, 'default_store_id', usual,
                                    'store_name', (select name from stores where id = z.store_id))
            else '{}'::jsonb end
    || case when v_drop is not null then jsonb_build_object('drop_id', v_drop) else '{}'::jsonb end;
end $$;

-- 20261125000175_geo_checkout.sql, plus the Vestra Pass: with an active Pass the try-at-door fee is waived too, and
-- the order keeps pass_saved (the quote's waived fees plus that one); the answer says pass_active and pass_saved.
-- p_expected_total is now checked against the total with the try-at-door fee (as quote_order with p_try_at_door
-- gives it).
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
  try_saved bigint := 0;
begin
  if jsonb_typeof(p_items) = 'array' and jsonb_array_length(p_items) > 10 then
    perform _fail('BAG_TOO_BIG', 'You can order up to 10 different items at a time.');
  end if;
  uid := _uid();
  perform _checkout_limit(uid, 'order');
  q := _quote(uid, p_address, p_items, p_mode, p_coupon, p_drop);
  store := (q ->> 'store_id')::uuid;
  -- Vestra Pass: the try-at-door fee is waived as well.
  if (q ->> 'pass_active')::boolean then
    try_saved := fee;
    fee := 0;
  end if;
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
  -- The expected total covers the try-at-door fee too (quote_order with p_try_at_door adds it to its total), so a Pass
  -- that ends between quote and order can't add the fee unseen.
  -- Apps up to v5 quote without p_try_at_door and send the total without the fee: that form is still accepted.
  -- shortcut: remove the bare-total form once min_app_build is 6 or more.
  if p_expected_total is not null and p_expected_total <> (q ->> 'total')::bigint + fee
     and p_expected_total <> (q ->> 'total')::bigint then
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
                      scheduled_for, gift_fee, gift_note, pass_saved)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'surge_fee')::bigint, (q ->> 'discount')::bigint,
          (q ->> 'total')::bigint + fee + gift, q ->> 'coupon_code', coalesce(later, now()) + make_interval(mins => (q ->> 'eta_min')::int
                                                     - case when later is null then 0 else (q ->> 'rider_wait_min')::int end),
          coalesce((q ->> 'express')::boolean, false), fee, later, gift, note,
          coalesce((q ->> 'pass_saved')::bigint, 0) + try_saved)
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
                            'try_fee', o.try_fee, 'gift_fee', o.gift_fee, 'pay_now', _pay_now(o.id),
                            'pass_active', coalesce((q ->> 'pass_active')::boolean, false), 'pass_saved', o.pass_saved);
end $$;

select public._apply_grants();
