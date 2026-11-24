-- Checkout changes for three features:
-- 1. Stock-aware store choice. When two or more active stores cover the address (rider delivery, not a sale drop),
--    each is scored: distance 40%, the share of the bag's pieces in stock there 30%, load (orders waiting for a
--    rider, as surge counts them) 20%, free riders 10%; the best one gets the order. Open stores (in hours, not
--    paused) come first. A customer's open rider order to the same address keeps its store, so both ride together.
--    Changing an order's address only needs the new one inside the order's own zone. With one covering store nothing
--    changes. The quote then also says store_name, default_store_id (the address's usual store) and store_changed.
--    Prices are per SKU, the same at every store; stock, delivery fee and times come from the chosen store's zone.
--    Drone orders and sale drops keep the address's usual store (pads and drop units belong to it).
-- 2. Bag hold (migration 156): the shopper's own held pieces count as in stock for them, and their order takes the
--    held pieces into its reservation; any other holds they have are given back.
-- 3. Sale drops (migration 157): quote_order and place_order take p_drop. An admitted shopper, inside their window,
--    pays the drop price on drop SKUs (lines say "drop": true) and their order claims drop units; anyone else gets
--    DROP_NOT_YOUR_TURN, DROP_WINDOW_OVER, DROP_PAUSED, DROP_LIMIT, DROP_SOLD_OUT and so on.

-- The best covering store's fastest zone for this bag, or no row when fewer than two stores cover the point.
create or replace function public._zone_for_bag(p_uid uuid, p_pt extensions.geography, p_items jsonb) returns public.zones
language sql stable security definer set search_path = public, extensions as $$
  with cand as (
    select distinct on (z.store_id) z as zr, z.store_id, z.rider_eta_min, st_distance(s.location, p_pt) as dist
    from zones z join stores s on s.id = z.store_id and s.is_active
    where z.is_active and st_covers(z.area, p_pt)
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

-- Whether the shopper may buy at drop prices now: the drop is live and not paused, runs at this store, and their
-- window is open.
create or replace function public._drop_turn(p_uid uuid, p_drop uuid, p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from drops d join drop_queue q on q.drop_id = d.id and q.user_id = p_uid
                 where d.id = p_drop and not d.paused and now() >= d.starts_at and now() < d.ends_at
                   and (d.store_ids is null or p_store = any (d.store_ids))
                   and q.status = 'admitted' and q.window_ends_at > now())
$$;

drop function if exists public.quote_order(uuid, jsonb, public.delivery_mode, text);
drop function if exists public.place_order(uuid, jsonb, public.delivery_mode, boolean, public.payment_method, text, bigint,
                                           boolean, boolean, boolean, text);
drop function if exists public._quote(uuid, uuid, jsonb, public.delivery_mode, text);

-- 20261124000154_busy_eta.sql, plus the store choice, the shopper's own bag hold and drop prices (see the top).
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
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000))
    || case when usual is not null
            then jsonb_build_object('store_changed', z.store_id <> usual, 'default_store_id', usual,
                                    'store_name', (select name from stores where id = z.store_id))
            else '{}'::jsonb end
    || case when v_drop is not null then jsonb_build_object('drop_id', v_drop) else '{}'::jsonb end;
end $$;

-- 20261008000003_customer.sql, plus p_drop.
create or replace function public.quote_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode default 'rider',
                                              p_coupon text default null, p_drop uuid default null) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _quote(_uid(), p_address, p_items, p_mode, p_coupon, p_drop)
$$;

-- 20261114000143_live_rider_eta.sql, plus: the store choice comes from _quote; held pieces become the order's
-- reservation (other holds are given back); p_drop checks the shopper's turn and claims drop units.
create or replace function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                              p_try_at_door boolean, p_payment public.payment_method,
                                              p_coupon text default null, p_expected_total bigint default null,
                                              p_use_wallet boolean default false,
                                              p_when_open boolean default false, p_gift boolean default false,
                                              p_gift_note text default null, p_drop uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  q jsonb := _quote(uid, p_address, p_items, p_mode, p_coupon, p_drop);
  store uuid := (q ->> 'store_id')::uuid;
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
      perform _fail('COUPON_INVALID', 'This coupon has run out.');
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

-- 20261024000101_combined_delivery.sql, plus: the new address only has to be inside the order's own zone (with store
-- choice the order may come from a store other than the address's usual one).
create or replace function public.order_change_address(p_order uuid, p_address uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _changeable(p_order); a addresses;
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
  update orders set address_id = a.id,
         address_snapshot = _address_json(a.id) || jsonb_build_object('name', o.address_snapshot -> 'name',
                                                                      'phone', o.address_snapshot -> 'phone')
  where id = o.id;
  return order_detail(o.id);
end $$;

select public._apply_grants();
