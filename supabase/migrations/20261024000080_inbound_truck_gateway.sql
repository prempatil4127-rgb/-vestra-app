-- Inbound Truck Gateway: live fleet tracking from Central to Store Console with real-time GPS & ETA,
-- and picker dock gating with seal verification and directed putaway.

alter table public.inbound_shipments
  add column if not exists truck_plate text,
  add column if not exists driver_name text,
  add column if not exists driver_phone text,
  add column if not exists seal_barcode text,
  add column if not exists current_lat double precision,
  add column if not exists current_lng double precision,
  add column if not exists speed_kmh double precision default 0,
  add column if not exists eta_minutes int,
  add column if not exists gating_code text,
  add column if not exists gating_status text default 'dispatched'
    check (gating_status in ('dispatched', 'in_transit', 'arrived', 'gating', 'gated', 'putaway_done')),
  add column if not exists gated_at timestamptz,
  add column if not exists gated_by uuid references public.profiles(id),
  add column if not exists seal_photo_url text;

-- Central ops dispatches a truck carrying apparel items to a destination darkstore.
create or replace function public.ops_dispatch_truck(
  p_store uuid,
  p_brand uuid,
  p_items jsonb,
  p_truck_plate text,
  p_driver_name text,
  p_driver_phone text,
  p_seal_barcode text,
  p_lat double precision default null,
  p_lng double precision default null,
  p_eta int default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  shid uuid;
  x record;
  code text;
begin
  if not exists (select 1 from stores where id = p_store and is_active) then
    perform _fail('STORE_NOT_FOUND', 'Target store does not exist.');
  end if;
  if not exists (select 1 from brands where id = p_brand) then
    perform _fail('BRAND_NOT_FOUND', 'Brand does not exist.');
  end if;
  if nullif(btrim(p_truck_plate), '') is null then
    perform _fail('TRUCK_PLATE_REQUIRED', 'Enter the vehicle registration plate.');
  end if;
  if nullif(btrim(p_seal_barcode), '') is null then
    perform _fail('SEAL_REQUIRED', 'Enter the tamper-evident seal barcode.');
  end if;

  code := lpad((100000 + (((concat('x', substr(md5(gen_random_uuid()::text), 1, 7)))::bit(28)::int) % 900000))::text, 6, '0');

  insert into inbound_shipments (
    brand_id, store_id, expected_at, created_by,
    truck_plate, driver_name, driver_phone, seal_barcode,
    current_lat, current_lng, speed_kmh, eta_minutes,
    gating_code, gating_status
  ) values (
    p_brand, p_store, current_date, uid,
    upper(btrim(p_truck_plate)), btrim(coalesce(p_driver_name, 'Driver')),
    btrim(coalesce(p_driver_phone, '')), upper(btrim(p_seal_barcode)),
    p_lat, p_lng, 0, coalesce(p_eta, 15),
    code, 'in_transit'
  ) returning id into shid;

  for x in select sku_id, sum(qty)::int as qty from jsonb_to_recordset(p_items) as t(sku_id uuid, qty int) group by sku_id loop
    if not exists (select 1 from skus s join products p on p.id = s.product_id where s.id = x.sku_id and p.brand_id = p_brand) then
      perform _fail('UNKNOWN_ITEM', 'All items must belong to this brand.');
    end if;
    if x.qty is null or x.qty <= 0 then
      perform _fail('BAD_QTY', 'Expected piece counts must be positive.');
    end if;
    insert into inbound_items (shipment_id, sku_id, qty_expected) values (shid, x.sku_id, x.qty);
  end loop;

  return jsonb_build_object(
    'id', shid,
    'gating_code', code,
    'truck_plate', upper(btrim(p_truck_plate)),
    'seal_barcode', upper(btrim(p_seal_barcode)),
    'eta_minutes', coalesce(p_eta, 15),
    'status', 'in_transit'
  );
end $$;

-- Updates live truck GPS coordinates and dynamic ETA as the vehicle moves toward the store.
create or replace function public.ops_update_truck_telematics(
  p_shipment uuid,
  p_lat double precision,
  p_lng double precision,
  p_eta int,
  p_speed double precision default 0
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sh inbound_shipments;
  new_status text;
begin
  perform _ops();
  select * into sh from inbound_shipments where id = p_shipment for update;
  if sh.id is null then
    perform _fail('SHIPMENT_NOT_FOUND', 'Shipment not found.');
  end if;

  new_status := sh.gating_status;
  if p_eta is not null and p_eta <= 3 and sh.gating_status = 'in_transit' then
    new_status := 'arrived';
  end if;

  update inbound_shipments
  set current_lat = p_lat,
      current_lng = p_lng,
      speed_kmh = coalesce(p_speed, 0),
      eta_minutes = p_eta,
      gating_status = new_status,
      updated_at = now()
  where id = p_shipment;

  return jsonb_build_object(
    'id', p_shipment,
    'lat', p_lat,
    'lng', p_lng,
    'eta_minutes', p_eta,
    'gating_status', new_status
  );
end $$;

-- Store Console: Live Inbound Radar showing incoming trucks, map GPS, dynamic ETA, and line items.
-- Filtered to incoming trucks (truck_plate is not null and not yet gated). Seal and gate code omitted.
create or replace function public.store_inbound_radar() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', sh.id,
      'brand', b.name,
      'truck_plate', sh.truck_plate,
      'driver_name', sh.driver_name,
      'driver_phone', sh.driver_phone,
      'current_lat', sh.current_lat,
      'current_lng', sh.current_lng,
      'speed_kmh', sh.speed_kmh,
      'eta_minutes', sh.eta_minutes,
      'gating_status', sh.gating_status,
      'expected_at', sh.expected_at,
      'created_at', sh.created_at,
      'items', (
        select jsonb_agg(jsonb_build_object(
          'sku_id', s.id,
          'title', p.title,
          'size', s.size,
          'colour', s.colour,
          'colour_hex', s.colour_hex,
          'sku_code', s.sku_code,
          'barcode', s.barcode,
          'qty_expected', it.qty_expected,
          'pick_face', inv.bin_code
        ) order by p.title, s.size)
        from inbound_items it
        join skus s on s.id = it.sku_id
        join products p on p.id = s.product_id
        left join inventory inv on inv.store_id = sid and inv.sku_id = s.id
        where it.shipment_id = sh.id
      )
    ) order by sh.eta_minutes nulls last, sh.created_at desc), '[]')
    from inbound_shipments sh
    join brands b on b.id = sh.brand_id
    where sh.store_id = sid
      and sh.status = 'notified'
      and sh.truck_plate is not null
      and coalesce(sh.gating_status, '') <> 'gated'
  );
end $$;

-- Central Ops issues or verifies the 6-digit Inbound Gating Pass for the truck.
create or replace function public.store_issue_gating_pass(p_shipment uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sh inbound_shipments;
  code text;
begin
  perform _ops();
  select * into sh from inbound_shipments where id = p_shipment for update;
  if sh.id is null or sh.status <> 'notified' then
    perform _fail('SHIPMENT_NOT_FOUND', 'Shipment is not pending.');
  end if;

  code := coalesce(sh.gating_code, lpad((100000 + (((concat('x', substr(md5(gen_random_uuid()::text), 1, 7)))::bit(28)::int) % 900000))::text, 6, '0'));

  update inbound_shipments
  set gating_code = code,
      gating_status = case when gating_status = 'in_transit' then 'arrived' else gating_status end,
      updated_at = now()
  where id = p_shipment;

  return jsonb_build_object(
    'id', p_shipment,
    'gating_code', code,
    'truck_plate', sh.truck_plate,
    'seal_barcode', sh.seal_barcode,
    'gating_status', sh.gating_status
  );
end $$;

-- Picker Handheld: Gates the truck into the store dock by verifying the 6-digit pass & physical seal barcode.
-- Gate-in checks the truck in ('gated'). Piece counting and inventory additions occur in store_receive_shipment.
create or replace function public.picker_gate_in_truck(
  p_shipment uuid,
  p_gating_code text,
  p_seal_barcode text,
  p_seal_photo text default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  sh inbound_shipments;
begin
  select * into sh from inbound_shipments where id = p_shipment and store_id = sid for update;
  if sh.id is null or sh.status <> 'notified' then
    perform _fail('SHIPMENT_NOT_FOUND', 'This truck is not pending gate-in at your store.');
  end if;

  if sh.gating_status = 'gated' then
    perform _fail('ALREADY_GATED', 'This truck has already been gated in.');
  end if;

  if sh.gating_code is not null and btrim(coalesce(p_gating_code, '')) <> sh.gating_code then
    perform _fail('INVALID_GATING_CODE', 'Gate pass code does not match.');
  end if;

  if sh.seal_barcode is not null and upper(btrim(coalesce(p_seal_barcode, ''))) <> upper(btrim(sh.seal_barcode)) then
    perform _fail('SEAL_MISMATCH', 'Physical seal barcode does not match manifest seal.');
  end if;

  update inbound_shipments
  set gating_status = 'gated',
      gated_at = now(),
      gated_by = uid,
      seal_photo_url = p_seal_photo,
      updated_at = now()
  where id = sh.id;

  return jsonb_build_object(
    'id', sh.id,
    'status', sh.status,
    'gating_status', 'gated',
    'truck_plate', sh.truck_plate
  );
end $$;

-- Pending shipments waiting to be counted and received at the store.
-- Dispatched trucks only appear once gated in at the dock (one truck, one place).
create or replace function public.store_pending_shipments() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require(_picker_roles());
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', sh.id,
      'brand', b.name,
      'expected_at', sh.expected_at,
      'created_at', sh.created_at,
      'truck_plate', sh.truck_plate,
      'gating_status', sh.gating_status,
      'items', (
        select jsonb_agg(jsonb_build_object(
          'sku_id', s.id,
          'title', p.title,
          'size', s.size,
          'colour', s.colour,
          'colour_hex', s.colour_hex,
          'sku_code', s.sku_code,
          'barcode', s.barcode,
          'qty_expected', it.qty_expected
        ) order by p.title, s.size)
        from inbound_items it
        join skus s on s.id = it.sku_id
        join products p on p.id = s.product_id
        where it.shipment_id = sh.id
      )
    ) order by sh.expected_at nulls last, sh.created_at), '[]')
    from inbound_shipments sh
    join brands b on b.id = sh.brand_id
    where sh.store_id = my_store_id()
      and sh.status = 'notified'
      and (sh.truck_plate is null or sh.gating_status = 'gated')
  );
end $$;

-- Store Receive Shipment: Counts actual pieces received and damaged, adding counted stock to RECEIVING.
-- Dispatched trucks must be gated in at the dock before piece counting.
create or replace function public.store_receive_shipment(p_shipment uuid, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sh inbound_shipments;
  x record;
  got int := 0;
  bad int := 0;
begin
  select * into sh from inbound_shipments where id = p_shipment and store_id = my_store_id() for update;
  if sh.id is null or sh.status <> 'notified' then
    perform _fail('SHIPMENT_NOT_FOUND', 'This shipment isn''t waiting at your store.');
  end if;

  if sh.truck_plate is not null and coalesce(sh.gating_status, '') <> 'gated' then
    perform _fail('TRUCK_NOT_GATED', 'This truck must be gated in at the dock before counting and receiving.');
  end if;

  for x in select * from jsonb_to_recordset(p_items) as t(sku_id uuid, received int, damaged int) loop
    if coalesce(x.received, 0) < 0 or coalesce(x.damaged, 0) < 0 then
      perform _fail('BAD_QTY', 'Quantities can''t be negative.');
    end if;
    update inbound_items set qty_received = coalesce(x.received, 0), qty_damaged = coalesce(x.damaged, 0)
    where shipment_id = sh.id and sku_id = x.sku_id;
    if not found then
      perform _fail('UNKNOWN_ITEM', 'A scanned item isn''t on this shipment.');
    end if;
    if coalesce(x.received, 0) > 0 then
      insert into inventory (store_id, sku_id, on_hand) values (sh.store_id, x.sku_id, x.received)
      on conflict (store_id, sku_id) do update set on_hand = inventory.on_hand + excluded.on_hand;
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (sh.store_id, x.sku_id, x.received, 'inbound', sh.id, uid);
    end if;
    got := got + coalesce(x.received, 0);
    bad := bad + coalesce(x.damaged, 0);
  end loop;

  update inbound_shipments
  set status = 'received',
      received_at = now(),
      updated_at = now()
  where id = sh.id;
  perform _notify(bu.user_id, 'shipment_received', 'Shipment received',
                  format('%s pieces added to stock, %s damaged.', got, bad), jsonb_build_object('shipment_id', sh.id))
  from brand_users bu where bu.brand_id = sh.brand_id;

  return jsonb_build_object('received', got, 'damaged', bad);
end $$;

-- Central Ops: Real-time radar of all inbound trucks across darkstores with GPS coordinates, dynamic ETA, and items.
create or replace function public.ops_inbound_trucks(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', sh.id,
      'brand_id', b.id,
      'brand', b.name,
      'store_id', st.id,
      'store_name', st.name,
      'store_code', st.code,
      'store_lat', _lat(st.location),
      'store_lng', _lng(st.location),
      'truck_plate', sh.truck_plate,
      'driver_name', sh.driver_name,
      'driver_phone', sh.driver_phone,
      'seal_barcode', sh.seal_barcode,
      'current_lat', sh.current_lat,
      'current_lng', sh.current_lng,
      'speed_kmh', sh.speed_kmh,
      'eta_minutes', sh.eta_minutes,
      'gating_status', sh.gating_status,
      'gating_code', sh.gating_code,
      'expected_at', sh.expected_at,
      'created_at', sh.created_at,
      'gated_at', sh.gated_at,
      'items', (
        select jsonb_agg(jsonb_build_object(
          'sku_id', s.id,
          'title', p.title,
          'size', s.size,
          'colour', s.colour,
          'colour_hex', s.colour_hex,
          'sku_code', s.sku_code,
          'barcode', s.barcode,
          'qty_expected', it.qty_expected
        ) order by p.title, s.size)
        from inbound_items it
        join skus s on s.id = it.sku_id
        join products p on p.id = s.product_id
        where it.shipment_id = sh.id
      )
    ) order by sh.eta_minutes nulls last, sh.created_at desc), '[]')
    from inbound_shipments sh
    join brands b on b.id = sh.brand_id
    join stores st on st.id = sh.store_id
    where (p_store is null or sh.store_id = p_store)
      and sh.truck_plate is not null
  );
end $$;

select public._apply_grants();
