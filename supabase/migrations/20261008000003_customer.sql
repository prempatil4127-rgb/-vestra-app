-- Shared helpers and everything the customer app calls.
-- Errors: message is a stable code the apps switch on, hint is the sentence shown to people.

create function public._fail(p_code text, p_hint text) returns void language plpgsql as $$
begin
  raise exception using message = p_code, hint = p_hint, errcode = 'P0001';
end $$;

-- The caller. A token for an account that no longer exists (deleted, or a reset test database) counts as
-- signed out, so the apps go back to the login screen instead of failing on every screen.
create function public._uid() returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null or not exists (select 1 from profiles where id = auth.uid()) then
    perform _fail('NOT_SIGNED_IN', 'Please sign in again.');
  end if;
  return auth.uid();
end $$;

create function public._require(p_roles public.user_role[]) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from profiles where id = uid and role = any (p_roles)) then
    perform _fail('NOT_ALLOWED', 'Your account can''t do this.');
  end if;
  return uid;
end $$;

create function public._cfg(p_key text) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select value from app_config where key = p_key
$$;

create function public._point(p_lat float8, p_lng float8) returns extensions.geography
language plpgsql immutable set search_path = public, extensions as $$
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    perform _fail('BAD_LOCATION', 'We couldn''t read that location. Move the pin and try again.');
  end if;
  return st_setsrid(st_makepoint(p_lng, p_lat), 4326)::geography;
end $$;

create function public._lat(g extensions.geography) returns float8
language sql immutable set search_path = public, extensions as $$ select st_y(g::geometry) $$;
create function public._lng(g extensions.geography) returns float8
language sql immutable set search_path = public, extensions as $$ select st_x(g::geometry) $$;

create function public._zone_at(p_pt extensions.geography) returns public.zones
language sql stable security definer set search_path = public, extensions as $$
  select z.* from zones z join stores s on s.id = z.store_id and s.is_active
  where z.is_active and st_covers(z.area, p_pt)
  order by z.rider_eta_min limit 1
$$;

create function public._pad_near(p_pt extensions.geography) returns public.drone_pads
language sql stable security definer set search_path = public, extensions as $$
  select * from drone_pads where is_active and st_dwithin(location, p_pt, 300)
  order by st_distance(location, p_pt) limit 1
$$;

create function public._store_open(p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select (now() at time zone 'Asia/Kolkata')::time between opens_at and closes_at
  from stores where id = p_store and is_active
$$;

create function public._notify(p_user uuid, p_kind text, p_title text, p_body text, p_data jsonb default '{}')
returns void language sql security definer set search_path = public, extensions as $$
  insert into notifications (user_id, kind, title, body, data) values (p_user, p_kind, p_title, p_body, p_data)
$$;

create function public._otp() returns text language sql volatile as $$
  select lpad(((('x' || substr(md5(gen_random_uuid()::text), 1, 7))::bit(28)::int) % 10000)::text, 4, '0')
$$;

create function public._rs(p_paise bigint) returns text language sql immutable as $$
  select 'Rs ' || to_char(p_paise / 100.0, 'FM99,99,99,990.##')
$$;

-- Moves an order to the next status only if it is in one of the allowed statuses.
create function public._set_status(p_order uuid, p_from public.order_status[], p_to public.order_status)
returns public.orders language plpgsql security definer set search_path = public, extensions as $$
declare o orders; prev order_status;
begin
  select * into o from orders where id = p_order for update;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if not (o.status = any (p_from)) then
    perform _fail('BAD_STATUS', format('This order is already %s.', replace(o.status::text, '_', ' ')));
  end if;
  prev := o.status;
  update orders set status = p_to,
    confirmed_at = case when p_to = 'confirmed' then now() else confirmed_at end,
    delivered_at = case when p_to = 'delivered' then now() else delivered_at end,
    cancelled_at = case when p_to = 'cancelled' then now() else cancelled_at end
  where id = p_order returning * into o;
  insert into audit_logs (actor_id, action, table_name, row_id, before, after)
  values (auth.uid(), 'status', 'orders', p_order::text,
          jsonb_build_object('status', prev), jsonb_build_object('status', p_to));
  return o;
end $$;

-- Customer-facing view of a saved address, including whether we deliver there.
create function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null, 'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society)
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  where a.id = p_id
$$;

create function public.app_settings() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_object_agg(key, value), '{}') from app_config where is_public
$$;

create function public.me() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', p.id, 'role', p.role, 'full_name', p.full_name, 'phone', p.phone, 'language', p.language,
    'store', (select jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name) from stores s where s.id = p.store_id),
    'rider', (select jsonb_build_object('kyc_status', r.kyc_status, 'is_online', r.is_online,
                                        'home_store', (select name from stores where id = r.home_store_id))
              from rider_profiles r where r.user_id = p.id),
    'brands', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'name', b.name, 'status', b.status)), '[]')
               from brand_users bu join brands b on b.id = bu.brand_id where bu.user_id = p.id),
    'settings', app_settings())
  from profiles p where p.id = _uid()
$$;

create function public.update_profile(p_full_name text, p_language text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  if coalesce(trim(p_full_name), '') = '' then
    perform _fail('NAME_REQUIRED', 'Please enter your name.');
  end if;
  if p_language not in ('en', 'hi', 'mr') then
    perform _fail('BAD_LANGUAGE', 'Choose English, Hindi or Marathi.');
  end if;
  update profiles set full_name = trim(p_full_name), language = p_language where id = _uid();
  return me();
end $$;

-- Places -------------------------------------------------------------------

create function public.serviceability(p_lat float8, p_lng float8) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  pt geography := _point(p_lat, p_lng);
  z zones := _zone_at(pt);
  pd drone_pads := _pad_near(pt);
  s stores;
begin
  if z.id is null then
    return jsonb_build_object('serviceable', false);
  end if;
  select * into s from stores where id = z.store_id;
  return jsonb_build_object(
    'serviceable', true, 'open', coalesce(_store_open(s.id), false), 'opens_at', to_char(s.opens_at, 'HH12:MI AM'),
    'store_id', s.id, 'store_name', s.name, 'zone_id', z.id, 'eta_min', z.rider_eta_min,
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society);
end $$;

create function public.save_address(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  pt geography := _point((p ->> 'lat')::float8, (p ->> 'lng')::float8);
  pad uuid := (_pad_near(pt)).id;
  aid uuid;
begin
  if coalesce(trim(p ->> 'flat'), '') = '' then
    perform _fail('FLAT_REQUIRED', 'Add your flat or house number.');
  end if;
  if p ->> 'id' is not null then
    update addresses set
      label = coalesce(nullif(trim(p ->> 'label'), ''), 'Home'), society = nullif(trim(p ->> 'society'), ''),
      tower = nullif(trim(p ->> 'tower'), ''), flat = trim(p ->> 'flat'), floor = nullif(trim(p ->> 'floor'), ''),
      landmark = nullif(trim(p ->> 'landmark'), ''), location = pt, drone_pad_id = pad
    where id = (p ->> 'id')::uuid and user_id = uid
    returning id into aid;
    if aid is null then
      perform _fail('ADDRESS_NOT_FOUND', 'We couldn''t find that address.');
    end if;
  else
    if (select count(*) from addresses where user_id = uid) >= 10 then
      perform _fail('TOO_MANY_ADDRESSES', 'You can save up to 10 addresses. Delete one first.');
    end if;
    insert into addresses (user_id, label, society, tower, flat, floor, landmark, location, drone_pad_id)
    values (uid, coalesce(nullif(trim(p ->> 'label'), ''), 'Home'), nullif(trim(p ->> 'society'), ''),
            nullif(trim(p ->> 'tower'), ''), trim(p ->> 'flat'), nullif(trim(p ->> 'floor'), ''),
            nullif(trim(p ->> 'landmark'), ''), pt, pad)
    returning id into aid;
  end if;
  if coalesce((p ->> 'is_default')::boolean, false)
     or not exists (select 1 from addresses where user_id = uid and is_default and id <> aid) then
    update addresses set is_default = (id = aid) where user_id = uid;
  end if;
  return _address_json(aid);
end $$;

create function public.my_addresses() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(_address_json(id) order by is_default desc, updated_at desc), '[]')
  from addresses where user_id = _uid()
$$;

-- Catalog ------------------------------------------------------------------

create function public._size_rank(p_size text) returns int language sql immutable as $$
  select coalesce(array_position(array['XS', 'S', 'M', 'L', 'XL', 'XXL', 'Free'], p_size), 50)
$$;

create function public.categories_tree() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'slug', c.slug,
    'children', (select coalesce(jsonb_agg(jsonb_build_object('id', k.id, 'name', k.name, 'slug', k.slug)
                                           order by k.sort, k.name), '[]')
                 from categories k where k.parent_id = c.id)) order by c.sort, c.name), '[]')
  from categories c where c.parent_id is null
$$;

create function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  with q as (select nullif(lower(trim(p_query)), '') as term),
  cat as (
    select id from categories
    where p_category is null or slug = p_category
       or parent_id = (select id from categories where slug = p_category)
  ),
  cards as (
    select p.id, p.title, b.name as brand, c.slug as category, p.occasions,
      (select min(s.price) from skus s where s.product_id = p.id and s.is_active) as price,
      (select s.mrp from skus s where s.product_id = p.id and s.is_active order by s.price, s.mrp limit 1) as mrp,
      (select s.colour_hex from skus s where s.product_id = p.id and s.is_active
       order by s.price, _size_rank(s.size) limit 1) as colour_hex,
      (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1) as image,
      p.created_at > now() - interval '14 days' as is_new,
      exists (select 1 from skus s join inventory v on v.sku_id = s.id and v.store_id = p_store
              where s.product_id = p.id and s.is_active and v.on_hand - v.reserved > 0) as in_stock,
      case when (select term from q) is null then 0
           else greatest(word_similarity((select term from q), lower(p.title)),
                         word_similarity((select term from q), lower(b.name)),
                         word_similarity((select term from q), lower(c.name))) end as rank,
      p.created_at
    from products p
    join brands b on b.id = p.brand_id and b.status = 'approved'
    join categories c on c.id = p.category_id
    where p.status = 'live'
      and p.category_id in (select id from cat)
      and (p_occasion is null or p_occasion = any (p.occasions))
      and exists (select 1 from skus s where s.product_id = p.id and s.is_active)
      and ((select term from q) is null
           or strpos(lower(p.title), (select term from q)) > 0
           or strpos(lower(b.name), (select term from q)) > 0
           or strpos(lower(c.name), (select term from q)) > 0
           or (select term from q) = any (p.occasions)
           or word_similarity((select term from q), lower(p.title)) > 0.4
           or word_similarity((select term from q), lower(c.name)) > 0.5)
  ),
  page as (
    select * from cards
    order by in_stock desc, rank desc, created_at desc, id
    limit least(greatest(p_limit, 1), 100) offset greatest(p_offset, 0)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'title', title, 'brand', brand, 'category', category, 'occasions', occasions, 'price', price,
    'mrp', mrp, 'colour_hex', colour_hex, 'image', image, 'is_new', is_new, 'in_stock', in_stock)
    order by in_stock desc, rank desc, created_at desc, id), '[]')
  from page
$$;

create function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'brand', b.name, 'category', c.name,
    'category_slug', c.slug,
    'images', (select coalesce(jsonb_agg(i.file_path order by i.sort), '[]') from product_images i where i.product_id = p.id),
    'skus', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex, 'price', s.price,
               'mrp', s.mrp, 'available', least(greatest(coalesce(v.on_hand - v.reserved, 0), 0), 5))
               order by s.colour, _size_rank(s.size), s.size), '[]')
             from skus s left join inventory v on v.sku_id = s.id and v.store_id = p_store
             where s.product_id = p.id and s.is_active))
  into r
  from products p join brands b on b.id = p.brand_id join categories c on c.id = p.category_id
  where p.id = p_product
    and ((p.status = 'live' and b.status = 'approved') or is_ops() or p.brand_id in (select my_brand_ids()));
  if r is null then
    perform _fail('PRODUCT_NOT_FOUND', 'This item isn''t available any more.');
  end if;
  return r;
end $$;

-- Checkout -----------------------------------------------------------------

-- Prices a bag for one customer and address. Never trusts prices sent by the app.
create function public._quote(p_uid uuid, p_address uuid, p_items jsonb, p_mode public.delivery_mode,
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
  disc bigint := 0;
  coupon_error text;
  v_code text := nullif(upper(trim(p_coupon)), '');
  drone_ok boolean;
  eta int;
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
           p.id as product_id, p.title, b.name as brand,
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
      'mrp', r.mrp, 'available', r.available,
      'status', case when r.qty is null or r.qty < 1 or r.qty > 5 then 'bad_qty'
                     when not coalesce(r.known and r.sellable, false) then 'unavailable'
                     when r.available < r.qty then 'out_of_stock'
                     else 'ok' end);
    if r.qty is null or r.qty < 1 or r.qty > 5 or not coalesce(r.known and r.sellable, false) or r.available < r.qty then
      ok := false;
    else
      subtotal := subtotal + r.price * r.qty;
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
    eta := z.rider_eta_min;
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
    'ok', ok, 'store_id', z.store_id, 'zone_id', z.id, 'lines', lines, 'subtotal', subtotal, 'delivery_fee', fee,
    'discount', disc, 'total', subtotal + fee - disc,
    'coupon_code', case when coupon_error is null then v_code end, 'coupon_error', coupon_error,
    'eta_min', eta, 'mode', p_mode, 'weight_g', weight, 'drone_available', drone_ok,
    'free_delivery_above', z.free_delivery_above, 'store_open', coalesce(_store_open(z.store_id), false),
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000));
end $$;

create function public.quote_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode default 'rider',
                                   p_coupon text default null) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _quote(_uid(), p_address, p_items, p_mode, p_coupon)
$$;

-- Confirms a paid (or pay-at-door) order and starts looking for a rider.
create function public._confirm(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _set_status(p_order, array['placed']::order_status[], 'confirmed');
begin
  perform _dispatch(o.id);
  perform _notify(o.customer_id, 'order_confirmed', 'Order confirmed',
                  format('%s is being packed. Arriving in about %s minutes.', o.order_no,
                         greatest(ceil(extract(epoch from o.eta_at - now()) / 60), 1)),
                  jsonb_build_object('order_id', o.id));
end $$;

create function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                   p_try_at_door boolean, p_payment public.payment_method,
                                   p_coupon text default null) returns jsonb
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
                      payment_method, subtotal, delivery_fee, discount, total, coupon_code, eta_at)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'discount')::bigint, (q ->> 'total')::bigint,
          q ->> 'coupon_code', now() + make_interval(mins => (q ->> 'eta_min')::int))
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

-- Orders -------------------------------------------------------------------

create function public.my_orders(p_limit int default 20, p_offset int default 0) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(x order by (x ->> 'placed_at') desc), '[]') from (
    select jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', coalesce(o.final_total, o.total),
      'placed_at', o.placed_at, 'delivered_at', o.delivered_at, 'delivery_mode', o.delivery_mode, 'eta_at', o.eta_at,
      'item_count', (select sum(qty) from order_items where order_id = o.id),
      'first_item', (select jsonb_build_object('title', p.title, 'colour_hex', s.colour_hex, 'category', c.slug,
                       'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
                     from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
                     join categories c on c.id = p.category_id
                     where i.order_id = o.id order by i.created_at, i.id limit 1)) as x
    from orders o where o.customer_id = _uid()
    order by o.placed_at desc
    limit least(greatest(p_limit, 1), 50) offset greatest(p_offset, 0)
  ) t
$$;

create function public._order_items_json(p_order uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'sku_id', s.id, 'title', p.title, 'brand', b.name, 'category', c.slug, 'size', s.size,
    'colour', s.colour, 'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode, 'qty', i.qty,
    'returned_qty', i.returned_qty, 'unit_price', i.unit_price,
    'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
    order by p.title, s.size), '[]')
  from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
  join brands b on b.id = p.brand_id join categories c on c.id = p.category_id
  where i.order_id = p_order
$$;

create function public.order_detail(p_order uuid) returns jsonb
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
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee, 'discount', o.discount, 'total', o.total,
    'final_total', o.final_total, 'coupon_code', o.coupon_code, 'eta_at', o.eta_at, 'placed_at', o.placed_at,
    'confirmed_at', o.confirmed_at, 'delivered_at', o.delivered_at, 'cancelled_at', o.cancelled_at,
    'cancel_reason', o.cancel_reason, 'rating', o.rating, 'address', o.address_snapshot,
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

-- Cancels an order, releases reserved stock and refunds anything paid.
create function public._cancel(p_order uuid, p_from public.order_status[], p_reason text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _set_status(p_order, p_from, 'cancelled');
begin
  update orders set cancel_reason = p_reason where id = o.id;
  update inventory v set reserved = v.reserved - i.qty
  from order_items i where i.order_id = o.id and v.store_id = o.store_id and v.sku_id = i.sku_id;
  update deliveries set status = 'cancelled', offered_to = null, offer_expires_at = null where order_id = o.id;
  update drone_jobs set status = 'cancelled' where order_id = o.id and status not in ('delivered', 'cancelled', 'failed');
  if o.coupon_code is not null then
    update coupons set uses_left = uses_left + 1 where code = o.coupon_code and uses_left is not null;
  end if;
  if o.payment_status = 'paid' then
    perform _refund(o.id, o.total, 'Order cancelled');
  end if;
  perform _notify(o.customer_id, 'order_cancelled', 'Order cancelled', format('%s was cancelled. %s', o.order_no,
                  case when o.payment_status = 'paid' then 'Your refund has started.' else '' end),
                  jsonb_build_object('order_id', o.id));
end $$;

create function public.cancel_order(p_order uuid, p_reason text default 'Cancelled by customer') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); o orders;
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if is_ops() then
    perform _cancel(o.id, array['placed', 'confirmed', 'picking', 'packed']::order_status[], p_reason);
  else
    perform _cancel(o.id, array['placed', 'confirmed']::order_status[], coalesce(p_reason, 'Cancelled by customer'));
  end if;
  return order_detail(o.id);
end $$;

-- Starts a refund. Large refunds wait for a second person to approve them in the console.
create function public._refund(p_order uuid, p_amount bigint, p_reason text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare pay uuid; rid uuid;
begin
  if p_amount <= 0 then
    return null;
  end if;
  select id into pay from payments where order_id = p_order and status = 'captured'
  order by (purpose = 'order') desc, paid_at desc limit 1;
  insert into refunds (order_id, payment_id, amount, reason, status)
  values (p_order, pay, p_amount, p_reason,
          case when p_amount > coalesce(_cfg('refund_approval_above')::bigint, 300000) then 'pending_approval'::refund_status
               else 'processing'::refund_status end)
  returning id into rid;
  return rid;
end $$;

create function public.request_return(p_order uuid, p_items jsonb, p_reason text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  rid uuid;
  x record;
begin
  select * into o from orders where id = p_order and customer_id = uid;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status <> 'delivered'
     or o.delivered_at < now() - make_interval(hours => coalesce(_cfg('return_window_hours')::int, 24)) then
    perform _fail('RETURN_CLOSED', 'Returns are open for 24 hours after delivery.');
  end if;
  if coalesce(trim(p_reason), '') = '' then
    perform _fail('REASON_REQUIRED', 'Tell us why you''re returning it.');
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    perform _fail('NO_ITEMS', 'Pick at least one item to return.');
  end if;
  insert into returns (order_id, kind, reason) values (o.id, 'after_delivery', trim(p_reason)) returning id into rid;
  for x in select * from jsonb_to_recordset(p_items) as t(order_item_id uuid, qty int) loop
    if x.qty is null or x.qty < 1 or not exists (
         select 1 from order_items where id = x.order_item_id and order_id = o.id and qty - returned_qty >= x.qty) then
      perform _fail('BAD_RETURN_ITEM', 'One of these items can''t be returned.');
    end if;
    insert into return_items (return_id, order_item_id, qty) values (rid, x.order_item_id, x.qty);
  end loop;
  perform _set_status(o.id, array['delivered']::order_status[], 'return_requested');
  perform _notify(uid, 'return_booked', 'Return booked',
                  'We''ll pick it up within 24 hours. Your refund starts once it reaches our store.',
                  jsonb_build_object('order_id', o.id));
  return order_detail(o.id);
end $$;

create function public.rate_order(p_order uuid, p_rating int, p_note text default null) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_rating not between 1 and 5 then
    perform _fail('BAD_RATING', 'Choose 1 to 5 stars.');
  end if;
  update orders set rating = p_rating, rating_note = nullif(trim(p_note), '')
  where id = p_order and customer_id = _uid() and status in ('delivered', 'return_requested', 'completed');
  if not found then
    perform _fail('ORDER_NOT_FOUND', 'You can rate an order after it''s delivered.');
  end if;
end $$;

-- Help ---------------------------------------------------------------------

create function public.create_ticket(p_subject text, p_message text, p_order uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); t support_tickets;
begin
  if coalesce(trim(p_message), '') = '' then
    perform _fail('MESSAGE_REQUIRED', 'Write a message first.');
  end if;
  if p_order is not null and not exists (select 1 from orders where id = p_order and customer_id = uid) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  insert into support_tickets (user_id, order_id, subject, messages)
  values (uid, p_order, left(coalesce(nullif(trim(p_subject), ''), 'Help with my order'), 120),
          jsonb_build_array(jsonb_build_object('from', 'customer', 'text', left(trim(p_message), 2000), 'at', now())))
  returning * into t;
  return to_jsonb(t);
end $$;

create function public.reply_ticket(p_ticket uuid, p_message text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); ops boolean := is_ops(); t support_tickets;
begin
  if coalesce(trim(p_message), '') = '' then
    perform _fail('MESSAGE_REQUIRED', 'Write a message first.');
  end if;
  update support_tickets set
    messages = messages || jsonb_build_object('from', case when ops then 'support' else 'customer' end,
                                              'text', left(trim(p_message), 2000), 'at', now()),
    status = case when ops then 'pending'::ticket_status else 'open'::ticket_status end,
    assigned_to = case when ops then coalesce(assigned_to, uid) else assigned_to end
  where id = p_ticket and (user_id = uid or ops)
  returning * into t;
  if t.id is null then
    perform _fail('TICKET_NOT_FOUND', 'We couldn''t find that conversation.');
  end if;
  if ops then
    perform _notify(t.user_id, 'support_reply', 'Vetsra support replied', left(trim(p_message), 140),
                    jsonb_build_object('ticket_id', t.id));
  end if;
  return to_jsonb(t);
end $$;

create function public.my_tickets() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(to_jsonb(t) order by t.updated_at desc), '[]') from support_tickets t where t.user_id = _uid()
$$;

create function public.my_notifications() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'title', title, 'body', body, 'data', data,
                                               'read', read_at is not null, 'created_at', created_at)
                            order by created_at desc), '[]')
  from (select * from notifications where user_id = _uid() order by created_at desc limit 50) n
$$;

create function public.mark_notifications_read() returns void
language sql security definer set search_path = public, extensions as $$
  update notifications set read_at = now() where user_id = _uid() and read_at is null
$$;
