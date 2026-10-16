-- Express shelf (Phase 1): a curated set of fast movers that every dark store keeps in stock and delivers in
-- 10–15 minutes in the inner ring (20–25 in the outer ring). A bag gets the Express time only when every piece
-- is Express and in stock at the serving store; anything else gets the zone's full-catalog time (30–60 min).
-- Ops pick Express products in Console; each zone carries both times.

alter table public.products add column is_express boolean not null default false;
create index products_express_idx on public.products (category_id) where status = 'live' and is_express;

-- rider_eta_min stays the Express time for the zone, so existing apps keep showing the fast promise.
alter table public.zones add column catalog_eta_min int not null default 45 check (catalog_eta_min between 5 and 120);

alter table public.orders add column is_express boolean not null default false;

insert into app_config (key, value, is_public) values
  -- Pieces of each Express size a store should hold; below this it shows up in the Express restock list.
  ('express_min_stock', '3', false)
on conflict (key) do nothing;

-- Checkout: Express ETA when the whole bag is Express ------------------------------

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
    'ok', ok, 'store_id', z.store_id, 'zone_id', z.id, 'lines', lines, 'subtotal', subtotal, 'delivery_fee', fee,
    'discount', disc, 'total', subtotal + fee - disc,
    'coupon_code', case when coupon_error is null then v_code end, 'coupon_error', coupon_error,
    'eta_min', eta, 'express', express and ok, 'express_eta_min', z.rider_eta_min,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min), 'mode', p_mode, 'weight_g', weight, 'drone_available', drone_ok,
    'free_delivery_above', z.free_delivery_above, 'store_open', coalesce(_store_open(z.store_id), false),
    'pay_at_door_max', coalesce(_cfg('pay_at_door_max')::bigint, 1000000));
end $$;

create or replace function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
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
                      payment_method, subtotal, delivery_fee, discount, total, coupon_code, eta_at, is_express)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'discount')::bigint, (q ->> 'total')::bigint,
          q ->> 'coupon_code', now() + make_interval(mins => (q ->> 'eta_min')::int),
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

-- Browsing: Express badge and filter ---------------------------------------------

drop function public.browse(uuid, text, text, text, int, int);
create function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0,
                              p_express boolean default null)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  with q as (select nullif(lower(trim(p_query)), '') as term),
  cat as (
    select id from categories
    where p_category is null or slug = p_category
       or parent_id = (select id from categories where slug = p_category)
  ),
  cards as (
    select p.id, p.title, b.name as brand, c.slug as category, p.occasions, p.is_express,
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
      and (p_express is null or p.is_express = p_express)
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
    'mrp', mrp, 'colour_hex', colour_hex, 'image', image, 'is_new', is_new, 'in_stock', in_stock,
    'is_express', is_express)
    order by in_stock desc, rank desc, created_at desc, id), '[]')
  from page
$$;

create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'category', c.name,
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

create or replace function public.serviceability(p_lat float8, p_lng float8) returns jsonb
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
    'store_id', s.id, 'store_name', s.name, 'zone_id', z.id, 'eta_min', z.rider_eta_min, 'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min),
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society);
end $$;

-- Console: zones carry both ETAs -----------------------------------------------------

create or replace function public.ops_zones() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', z.id, 'name', z.name, 'store_id', z.store_id, 'store', s.code, 'area', st_asgeojson(z.area)::jsonb,
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above, 'rider_eta_min', z.rider_eta_min, 'catalog_eta_min', z.catalog_eta_min,
    'is_active', z.is_active, 'area_km2', round((st_area(z.area) / 1e6)::numeric, 2)) order by s.code, z.name), '[]')
    from zones z join stores s on s.id = z.store_id);
end $$;

create or replace function public.ops_save_zone(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  shape geography;
  zid uuid;
begin
  perform _ops();
  begin
    shape := st_setsrid(st_geomfromgeojson(p ->> 'area'), 4326)::geography;
  exception when others then
    perform _fail('BAD_AREA', 'Draw the delivery area again.');
  end;
  if geometrytype(shape::geometry) <> 'POLYGON' or not st_isvalid(shape::geometry) then
    perform _fail('BAD_AREA', 'The area must be one closed shape that doesn''t cross itself.');
  end if;
  if p ->> 'id' is null then
    insert into zones (store_id, name, area, delivery_fee, free_delivery_above, rider_eta_min, catalog_eta_min, is_active)
    values ((p ->> 'store_id')::uuid, p ->> 'name', shape, coalesce((p ->> 'delivery_fee')::bigint, 2900),
            coalesce((p ->> 'free_delivery_above')::bigint, 99900), coalesce((p ->> 'rider_eta_min')::int, 12),
            coalesce((p ->> 'catalog_eta_min')::int, 45),
            coalesce((p ->> 'is_active')::boolean, true))
    returning id into zid;
  else
    update zones set store_id = coalesce((p ->> 'store_id')::uuid, store_id), name = coalesce(p ->> 'name', name),
      area = shape, delivery_fee = coalesce((p ->> 'delivery_fee')::bigint, delivery_fee),
      free_delivery_above = coalesce((p ->> 'free_delivery_above')::bigint, free_delivery_above),
      rider_eta_min = coalesce((p ->> 'rider_eta_min')::int, rider_eta_min),
      catalog_eta_min = coalesce((p ->> 'catalog_eta_min')::int, catalog_eta_min),
      is_active = coalesce((p ->> 'is_active')::boolean, is_active)
    where id = (p ->> 'id')::uuid returning id into zid;
    if zid is null then
      perform _fail('ZONE_NOT_FOUND', 'Unknown zone.');
    end if;
  end if;
  return (select z from jsonb_array_elements(ops_zones()) z where z ->> 'id' = zid::text);
end $$;

-- Console: put products on or off the Express shelf.
create function public.ops_set_express(p_products uuid[], p_express boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  perform _ops();
  update products set is_express = p_express where id = any (p_products) and is_express <> p_express;
  get diagnostics n = row_count;
  return jsonb_build_object('changed', n,
                            'express_live', (select count(*) from products where is_express and status = 'live'));
end $$;

-- Express sizes running low at a store (or every store), lowest first. Feeds restock requests to brands.
create function public.ops_express_stock(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare target int := coalesce(_cfg('express_min_stock')::int, 3);
begin
  if not (is_ops() or (p_store is not null and p_store = my_store_id())) then
    perform _ops();
  end if;
  return (select jsonb_build_object(
            'target', target,
            'low', coalesce(jsonb_agg(jsonb_build_object(
                     'store', st.code, 'store_id', st.id, 'sku_id', s.id, 'sku_code', s.sku_code, 'title', p.title,
                     'brand', b.name, 'size', s.size, 'colour', s.colour, 'available', x.available,
                     'short_by', target - x.available)
                   order by x.available, st.code, p.title, s.size), '[]'))
          from stores st
          cross join products p
          join brands b on b.id = p.brand_id and b.status = 'approved'
          join skus s on s.product_id = p.id and s.is_active
          left join inventory v on v.store_id = st.id and v.sku_id = s.id
          cross join lateral (select greatest(coalesce(v.on_hand - v.reserved, 0), 0) as available) x
          where st.is_active and (p_store is null or st.id = p_store)
            and p.is_express and p.status = 'live' and x.available < target);
end $$;

-- A store's own Express gaps, for the store app.
create function public.store_express_stock() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  return ops_express_stock(my_store_id());
end $$;

select public._apply_grants();
