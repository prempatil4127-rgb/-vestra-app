-- Truck gateway: the dock and Console messages in plain words (pickers read them standing at a truck).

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
    perform _fail('TRUCK_PLATE_REQUIRED', 'Enter the truck number.');
  end if;
  if nullif(btrim(p_seal_barcode), '') is null then
    perform _fail('SEAL_REQUIRED', 'Enter the seal number on the truck''s lock.');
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
    perform _fail('SHIPMENT_NOT_FOUND', 'This truck isn''t waiting at your store.');
  end if;

  if sh.gating_status = 'gated' then
    perform _fail('ALREADY_GATED', 'This truck is already in.');
  end if;

  if sh.gating_code is not null and btrim(coalesce(p_gating_code, '')) <> sh.gating_code then
    perform _fail('INVALID_GATING_CODE', 'That gate code is wrong. Ask the driver again.');
  end if;

  if sh.seal_barcode is not null and upper(btrim(coalesce(p_seal_barcode, ''))) <> upper(btrim(sh.seal_barcode)) then
    perform _fail('SEAL_MISMATCH', 'This seal isn''t the one the truck left with. Don''t let it in: call your manager.');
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
    perform _fail('TRUCK_NOT_GATED', 'Let this truck in at the gate first: check the driver''s code and scan the seal.');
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

select public._apply_grants();
