-- Geofencing phase 2, customer side of societies. society_at tells the app which approved society a pin is in (its
-- rules, gates and towers), so the address form can offer the tower list and the app can show the rules. save_address
-- snaps an address to the approved society around its pin (society_id, and the society name when the shopper left it
-- empty) and takes an optional p_tower_id from that society's towers. The quote's rider ETA adds the society's
-- gate-to-door minutes (_society_inside_min, learnt by migration 180). The address JSON gains society, main_gate and
-- pin_hint in migration 179.

-- The approved society around a point (the smallest, when they overlap).
create or replace function public._society_around(p_pt extensions.geography) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select s.id from societies s where s.status = 'approved' and st_covers(s.area, p_pt) order by st_area(s.area) limit 1
$$;

-- Points an address at the approved society around its pin (or none), keeping its tower only within the same
-- society, and fills the society name when it's empty.
create or replace function public._society_snap(p_address uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare a addresses; sid uuid;
begin
  select * into a from addresses where id = p_address;
  sid := _society_around(a.location);
  update addresses set society_id = sid,
                       tower_id = case when sid is not distinct from a.society_id then a.tower_id end,
                       society = coalesce(nullif(trim(society), ''), (select left(name, 120) from societies where id = sid))
  where id = a.id;
end $$;

-- The approved society at a point, for the address form and the shopper: null, or {id, name, area (GeoJSON), rules,
-- rules_note, gates: [{id, name, lat, lng, note, is_main}], towers: [{id, name}]}, plus credit for one imported from
-- OpenStreetMap (its licence, ODbL, asks for the credit to be shown).
create or replace function public.society_at(p_lat float8, p_lng float8) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select case when s.source = 'osm' then jsonb_build_object('credit', '© OpenStreetMap contributors') else '{}'::jsonb end
  || jsonb_build_object(
    'id', s.id, 'name', s.name, 'area', st_asgeojson(s.area)::jsonb, 'rules', s.rules, 'rules_note', s.rules_note,
    'gates', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'name', g.name, 'lat', _lat(g.location),
                                                           'lng', _lng(g.location), 'note', g.note, 'is_main', g.is_main)
                                        order by g.is_main desc, g.name), '[]')
              from society_gates g where g.society_id = s.id),
    'towers', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name) order by t.name), '[]')
               from society_towers t where t.society_id = s.id))
  from societies s where s.id = _society_around(_point(p_lat, p_lng))
$$;

-- 20261008000003_customer.sql, plus the society snap and an optional p_tower_id (a tower of the address's society:
-- BAD_TOWER otherwise; its name fills an empty tower). Without p_tower_id the address keeps its tower while it stays
-- in the same society and its tower text still names it.
drop function if exists public.save_address(jsonb);
create or replace function public.save_address(p jsonb, p_tower_id uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  pt geography := _point((p ->> 'lat')::float8, (p ->> 'lng')::float8);
  pad uuid := (_pad_near(pt)).id;
  aid uuid;
  t society_towers;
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
  perform _society_snap(aid);
  if p_tower_id is not null then
    select t2.* into t from society_towers t2 join addresses a on a.id = aid and a.society_id = t2.society_id
    where t2.id = p_tower_id;
    if t.id is null then
      perform _fail('BAD_TOWER', 'Pick a tower in this society.');
    end if;
    update addresses set tower_id = t.id, tower = coalesce(nullif(trim(tower), ''), t.name) where id = aid;
  else
    -- The shopper typed another tower than the one picked before: the link no longer holds.
    update addresses a set tower_id = null
    where a.id = aid and a.tower_id is not null
      and lower(coalesce(trim(a.tower), '')) <> lower((select t2.name from society_towers t2 where t2.id = a.tower_id));
  end if;
  if coalesce((p ->> 'is_default')::boolean, false)
     or not exists (select 1 from addresses where user_id = uid and is_default and id <> aid) then
    update addresses set is_default = (id = aid) where user_id = uid;
  end if;
  return _address_json(aid);
end $$;

-- 20261125000175_geo_checkout.sql, plus: rider ETAs inside a society add its gate-to-door minutes.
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
    'rain_fee', case when p_mode = 'drone' then 0 else (g ->> 'rain_fee')::bigint end,
    'cod_allowed', (g ->> 'cod_allowed')::boolean, 'drone_reason', case when nofly then 'no_fly' end)
    || case when usual is not null
            then jsonb_build_object('store_changed', z.store_id <> usual, 'default_store_id', usual,
                                    'store_name', (select name from stores where id = z.store_id))
            else '{}'::jsonb end
    || case when v_drop is not null then jsonb_build_object('drop_id', v_drop) else '{}'::jsonb end;
end $$;

select public._apply_grants();
