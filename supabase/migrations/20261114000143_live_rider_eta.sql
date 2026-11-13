-- Live delivery time from rider availability. When every rider at a store is busy, the time shown to customers (and
-- an order's eta_at) grows by one delivery round (rider_cycle_min, 20 by default) for each order ahead of theirs per
-- online rider, instead of the zone's fixed rider time. When the store has paused itself because no rider is online
-- (store_load_check, load_pause_no_riders), answers say no_riders: true and rider orders are refused with NO_RIDERS;
-- drone orders don't need a rider, so they still go through. Surge is unchanged.

insert into app_config (key, value, is_public) values ('rider_cycle_min', '20', false) on conflict (key) do nothing;

-- Extra minutes a new rider order at this store waits for a rider right now: 0 when a rider is free beyond the orders
-- already waiting. Otherwise the online riders (busy or free) share the queue, one delivery round each per order.
-- No rider online: 0 here; store_load_check pauses the store for that (see _store_no_riders).
create function public._rider_wait_min(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select case when n.online = 0 or n.free > n.waiting then 0
              else ceil((n.waiting + 1 - n.free)::numeric / n.online)::int
                   * coalesce(_cfg('rider_cycle_min')::int, 20) end
  from (select (select count(*)::int from rider_profiles rp
                where rp.home_store_id = p_store and rp.is_online and rp.kyc_status = 'approved'
                  and rp.last_seen_at > now() - interval '2 minutes') as online,
               _free_riders(p_store) as free, _waiting_for_rider(p_store) as waiting) n
$$;

-- The store paused itself because no rider is online (store_load_check, within opening hours).
create function public._store_no_riders(p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select paused_at is not null and pause_reason = 'no_riders' from stores where id = p_store), false)
$$;

-- 20261030000115_store_busy.sql, plus the live rider time: eta_min and catalog_eta_min include rider_wait_min, and
-- no_riders says why store_open is false.
create or replace function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null, 'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min + w.min,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w.min), 'rider_wait_min', w.min,
    'no_riders', z.store_id is not null and _store_no_riders(z.store_id),
    'store_open', z.store_id is not null and coalesce(_store_open(z.store_id), false),
    'next_open_at', case when z.store_id is not null and not coalesce(_store_hours_open(z.store_id), false)
                         then _next_opening(z.store_id) end,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society)
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join lateral (select coalesce(_rider_wait_min(z.store_id), 0) as min) w on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  where a.id = p_id
$$;

-- 20261016000016_express.sql, plus the live rider time (as _address_json).
create or replace function public.serviceability(p_lat float8, p_lng float8) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  pt geography := _point(p_lat, p_lng);
  z zones := _zone_at(pt);
  pd drone_pads := _pad_near(pt);
  s stores;
  w int;
begin
  if z.id is null then
    return jsonb_build_object('serviceable', false);
  end if;
  select * into s from stores where id = z.store_id;
  w := _rider_wait_min(s.id);
  return jsonb_build_object(
    'serviceable', true, 'open', coalesce(_store_open(s.id), false), 'opens_at', to_char(s.opens_at, 'HH12:MI AM'),
    'no_riders', _store_no_riders(s.id), 'rider_wait_min', w,
    'store_id', s.id, 'store_name', s.name, 'zone_id', z.id, 'eta_min', z.rider_eta_min + w,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w),
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society);
end $$;

-- 20261107000137_search_speed_regions.sql, plus the live rider time: eta_min and express_eta_min include
-- rider_wait_min, and no_riders says why open is false.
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
             'express_eta_min', coalesce(mine.rider_eta_min, inner_z.rider_eta_min) + w.min,
             'rider_wait_min', w.min, 'no_riders', _store_no_riders(s.id),
             'serviceable', case when v_uid is null or not exists (select 1 from addresses where user_id = v_uid) then null
                                 else mine.store_id is not null end,
             'changed', v_sid is distinct from p_store, 'open', coalesce(_store_open(s.id), false))
    from stores s
    cross join lateral (select _rider_wait_min(s.id) as min) w
    left join lateral (select z.* from addresses a cross join lateral (select * from _zone_at(a.location)) z
                       where a.user_id = v_uid and z.store_id = s.id
                       order by a.is_default desc, a.updated_at desc limit 1) mine on true
    left join lateral (select * from zones z where z.store_id = s.id and z.is_active order by z.rider_eta_min limit 1) inner_z on true
    where s.id = v_sid);
end $$;

-- 20261017000030_surge.sql, plus the live rider time for rider delivery (eta_min, express_eta_min, catalog_eta_min,
-- rider_wait_min) and no_riders. A drone order doesn't need a rider: for it, a no-riders pause leaves store_open true.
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
    'eta_min', eta, 'express', express and ok, 'express_eta_min', z.rider_eta_min + wait,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + wait), 'rider_wait_min', wait, 'no_riders', no_riders, 'mode', p_mode, 'weight_g', weight, 'drone_available', drone_ok,
    'free_delivery_above', z.free_delivery_above, 'store_open', coalesce(_store_open(z.store_id), false)
                  or (p_mode = 'drone' and no_riders and coalesce(_store_hours_open(z.store_id), false)),
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000));
end $$;

-- 20261030000128_gift_wrap.sql, plus: a rider order while the store is paused for no riders is refused with NO_RIDERS
-- (drone orders go through), and a booking for later doesn't add today's wait for a rider to its eta_at.
create or replace function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                   p_try_at_door boolean, p_payment public.payment_method,
                                   p_coupon text default null, p_expected_total bigint default null,
                                   p_use_wallet boolean default false,
                                   p_when_open boolean default false, p_gift boolean default false,
                                   p_gift_note text default null) returns jsonb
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
  used bigint := 0;
  later timestamptz;
  fee bigint := case when p_try_at_door then coalesce(_cfg('try_at_door_fee')::bigint, 5000) else 0 end;
  gift bigint := case when p_gift then coalesce(_cfg('gift_wrap_fee')::bigint, 4900) else 0 end;
  note text := case when p_gift then nullif(trim(p_gift_note), '') end;
begin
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

-- 20261105000132_store_theme_dates.sql, plus rider_cycle_min (whole minutes, 5 to 120).
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  other date;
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
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
