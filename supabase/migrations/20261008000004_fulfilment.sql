-- Dispatch, store app, rider app, payments and drones.

-- Dispatch -----------------------------------------------------------------

-- Offers an order to the nearest free rider for a few seconds.
create function public._dispatch(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  d deliveries;
  anchor geography;
  pick uuid;
  secs int := coalesce(_cfg('offer_seconds')::int, 20);
begin
  select * into o from orders where id = p_order;
  select * into d from deliveries where order_id = p_order for update;
  if d.id is null or d.status not in ('pending', 'offered') then
    return;
  end if;
  if d.mode = 'drone' then
    select pd.location into anchor from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = p_order;
  else
    select location into anchor from stores where id = o.store_id;
  end if;

  select rp.user_id into pick
  from rider_profiles rp
  where rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and (d.mode = 'drone' or rp.home_store_id = o.store_id)
    and not (rp.user_id = any (d.declined_by))
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                    and x.status = 'offered' and x.offer_expires_at > now())
  order by st_distance(coalesce(rp.last_location, anchor), anchor), rp.last_seen_at desc
  limit 1;

  if pick is null then
    -- Nobody free. Clear the decline list so everyone is asked again on the next round.
    update deliveries set status = 'pending', offered_to = null, offer_expires_at = null, declined_by = '{}'
    where id = d.id;
    return;
  end if;
  update deliveries set status = 'offered', offered_to = pick, offer_expires_at = now() + make_interval(secs => secs)
  where id = d.id;
  perform _notify(pick, 'delivery_offer', 'New order ' || o.order_no,
                  format('Accept within %s seconds.', secs), jsonb_build_object('order_id', o.id));
end $$;

-- Re-offers expired offers and unassigned orders. Called by the store app's queue, riders going
-- online, and a once-a-minute job on Supabase.
create function public._redispatch(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare r record;
begin
  for r in
    select d.id, d.order_id, d.status, d.offered_to
    from deliveries d join orders o on o.id = d.order_id
    where (p_store is null or o.store_id = p_store)
      and o.status in ('confirmed', 'picking', 'packed', 'out_for_delivery')
      and (d.status = 'pending' or (d.status = 'offered' and d.offer_expires_at < now()))
  loop
    if r.status = 'offered' then
      update deliveries set declined_by = array_append(declined_by, r.offered_to), status = 'pending',
                            offered_to = null, offer_expires_at = null
      where id = r.id;
    end if;
    perform _dispatch(r.order_id);
  end loop;
end $$;

-- Stock leaves the store when the rider (or drone) takes the bag.
create function public._dispatch_stock(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid := (select store_id from orders where id = p_order);
begin
  update inventory v set on_hand = v.on_hand - i.qty, reserved = v.reserved - i.qty
  from order_items i where i.order_id = p_order and v.store_id = sid and v.sku_id = i.sku_id;
  insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
  select sid, i.sku_id, -i.qty, 'dispatch', p_order, auth.uid() from order_items i where i.order_id = p_order;
end $$;

create function public._rider_pay(p_order uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('base', base, 'distance', (round(km * per_km / 100) * 100)::bigint, 'km', round(km::numeric, 1))
  from (
    select coalesce(_cfg('rider_base_pay')::bigint, 3500) as base,
           coalesce(_cfg('rider_per_km')::bigint, 800) as per_km,
           case when o.delivery_mode = 'drone' then 0
                else st_distance(s.location, _point((o.address_snapshot ->> 'lat')::float8,
                                                    (o.address_snapshot ->> 'lng')::float8)) / 1000 end as km
    from orders o join stores s on s.id = o.store_id where o.id = p_order
  ) t
$$;

-- Store app ----------------------------------------------------------------

create function public._store_order(p_order uuid) returns public.orders
language plpgsql security definer set search_path = public, extensions as $$
declare o orders;
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  select * into o from orders where id = p_order and store_id = my_store_id();
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'This order isn''t for your store.');
  end if;
  return o;
end $$;

create function public._store_items_json(p_order uuid, p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour,
    'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode, 'bin_code', v.bin_code,
    'qty', i.qty, 'returned_qty', i.returned_qty, 'unit_price', i.unit_price)
    order by v.bin_code nulls last, p.title, s.size), '[]')
  from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
  join brands b on b.id = p.brand_id
  left join inventory v on v.sku_id = s.id and v.store_id = p_store
  where i.order_id = p_order
$$;

create function public.store_queue() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  sid := my_store_id();
  perform _redispatch(sid);
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
      'try_at_door', o.try_at_door, 'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'eta_at', o.eta_at,
      'items', _store_items_json(o.id, sid),
      'rider', case when d.rider_id is not null or d.offered_to is not null then jsonb_build_object(
                 'name', (select coalesce(full_name, 'Rider') from profiles where id = coalesce(d.rider_id, d.offered_to)),
                 'status', d.status) end,
      'drone', (select jsonb_build_object('status', j.status, 'society', pd.society)
                from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id))
      order by o.confirmed_at, o.placed_at), '[]')
    from orders o left join deliveries d on d.order_id = o.id
    where o.store_id = sid and o.status in ('confirmed', 'picking', 'packed'));
end $$;

create function public.store_start_picking(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _store_order(p_order);
begin
  o := _set_status(o.id, array['confirmed']::order_status[], 'picking');
  return jsonb_build_object('status', o.status);
end $$;

-- The packer scans every piece. The order can't be packed until the scans match exactly.
create function public.store_mark_packed(p_order uuid, p_scanned text[]) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _store_order(p_order);
  ok boolean;
  d deliveries;
begin
  with expected as (
    select s.id as sku_id, i.qty, s.barcode, s.sku_code
    from order_items i join skus s on s.id = i.sku_id where i.order_id = o.id
  ),
  scanned as (
    select upper(trim(c)) as c, count(*) as n from unnest(coalesce(p_scanned, '{}')) as c group by 1
  ),
  matched as (
    select e.sku_id, e.qty, coalesce(sum(sc.n), 0) as n
    from expected e left join scanned sc on sc.c in (upper(e.barcode), upper(e.sku_code))
    group by e.sku_id, e.qty
  )
  select bool_and(m.n = m.qty) and (select coalesce(sum(n), 0) from scanned) = (select sum(qty) from expected)
  into ok from matched m;

  if not coalesce(ok, false) then
    perform _fail('SCAN_MISMATCH', 'The scanned pieces don''t match this order. Check sizes and colours.');
  end if;
  o := _set_status(o.id, array['picking']::order_status[], 'packed');
  select * into d from deliveries where order_id = o.id;
  if d.rider_id is not null and o.delivery_mode = 'rider' then
    perform _notify(d.rider_id, 'order_packed', o.order_no || ' is packed', 'Pick it up from the counter.',
                    jsonb_build_object('order_id', o.id));
  end if;
  return jsonb_build_object('status', o.status);
end $$;

create function public.store_load_drone(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _store_order(p_order);
  eta int;
begin
  if o.delivery_mode <> 'drone' then
    perform _fail('NOT_DRONE', 'This order goes by rider.');
  end if;
  o := _set_status(o.id, array['packed']::order_status[], 'out_for_delivery');
  perform _dispatch_stock(o.id);
  select pd.drone_eta_min into eta from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id;
  update drone_jobs set status = 'in_flight', eta_at = now() + make_interval(mins => coalesce(eta, 9))
  where order_id = o.id;
  update deliveries set picked_at = now() where order_id = o.id;
  perform _notify(o.customer_id, 'drone_launched', 'Your order is flying',
                  format('%s left the store by drone.', o.order_no), jsonb_build_object('order_id', o.id));
  return jsonb_build_object('status', o.status);
end $$;

create function public.store_pending_shipments() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', sh.id, 'brand', b.name, 'expected_at', sh.expected_at, 'created_at', sh.created_at,
      'items', (select jsonb_agg(jsonb_build_object(
                  'sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                  'sku_code', s.sku_code, 'barcode', s.barcode, 'qty_expected', it.qty_expected)
                  order by p.title, s.size)
                from inbound_items it join skus s on s.id = it.sku_id join products p on p.id = s.product_id
                where it.shipment_id = sh.id)) order by sh.expected_at nulls last, sh.created_at), '[]')
    from inbound_shipments sh join brands b on b.id = sh.brand_id
    where sh.store_id = my_store_id() and sh.status = 'notified');
end $$;

create function public.store_receive_shipment(p_shipment uuid, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_staff', 'store_manager']::user_role[]);
  sh inbound_shipments;
  x record;
  got int := 0;
  bad int := 0;
begin
  select * into sh from inbound_shipments where id = p_shipment and store_id = my_store_id() for update;
  if sh.id is null or sh.status <> 'notified' then
    perform _fail('SHIPMENT_NOT_FOUND', 'This shipment isn''t waiting at your store.');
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
  update inbound_shipments set status = 'received', received_at = now() where id = sh.id;
  perform _notify(bu.user_id, 'shipment_received', 'Shipment received',
                  format('%s pieces added to stock, %s damaged.', got, bad), jsonb_build_object('shipment_id', sh.id))
  from brand_users bu where bu.brand_id = sh.brand_id;
  return jsonb_build_object('received', got, 'damaged', bad);
end $$;

create function public.store_pending_returns() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', r.id, 'kind', r.kind, 'reason', r.reason, 'order_no', o.order_no, 'created_at', r.created_at,
      'items', (select jsonb_agg(jsonb_build_object(
                  'id', ri.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                  'sku_code', s.sku_code, 'barcode', s.barcode, 'qty', ri.qty) order by p.title)
                from return_items ri join order_items i on i.id = ri.order_item_id
                join skus s on s.id = i.sku_id join products p on p.id = s.product_id
                where ri.return_id = r.id)) order by r.created_at), '[]')
    from returns r join orders o on o.id = r.order_id
    where o.store_id = my_store_id() and r.status = 'requested');
end $$;

-- Grades returned pieces. Good ones go back on the shelf; the refund starts for after-delivery returns.
create function public.store_receive_return(p_return uuid, p_grades jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_staff', 'store_manager']::user_role[]);
  r returns;
  o orders;
  x record;
  amt bigint := 0;
  rid uuid;
begin
  select ret.* into r from returns ret join orders ord on ord.id = ret.order_id
  where ret.id = p_return and ord.store_id = my_store_id() for update of ret;
  if r.id is null or r.status <> 'requested' then
    perform _fail('RETURN_NOT_FOUND', 'This return isn''t waiting at your store.');
  end if;
  select * into o from orders where id = r.order_id;

  for x in select * from jsonb_to_recordset(p_grades) as t(return_item_id uuid, grade return_grade) loop
    update return_items set grade = x.grade where id = x.return_item_id and return_id = r.id;
    if not found or x.grade is null then
      perform _fail('BAD_GRADE', 'Grade every returned piece.');
    end if;
  end loop;
  if exists (select 1 from return_items where return_id = r.id and grade is null) then
    perform _fail('BAD_GRADE', 'Grade every returned piece.');
  end if;

  for x in select ri.qty, i.sku_id, i.unit_price, ri.grade
           from return_items ri join order_items i on i.id = ri.order_item_id where ri.return_id = r.id loop
    if x.grade in ('resell', 'refresh') then
      insert into inventory (store_id, sku_id, on_hand) values (o.store_id, x.sku_id, x.qty)
      on conflict (store_id, sku_id) do update set on_hand = inventory.on_hand + excluded.on_hand;
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (o.store_id, x.sku_id, x.qty, 'return', r.id, uid);
    end if;
    amt := amt + x.unit_price * x.qty;
  end loop;

  if r.kind = 'after_delivery' then
    update order_items i set returned_qty = i.returned_qty + ri.qty
    from return_items ri where ri.return_id = r.id and ri.order_item_id = i.id;
    rid := _refund(o.id, amt, 'Returned after delivery');
    update returns set status = 'refunded', received_at = now(), refund_id = rid where id = r.id;
    if o.status = 'return_requested' then
      perform _set_status(o.id, array['return_requested']::order_status[], 'completed');
    end if;
    perform _notify(o.customer_id, 'refund_started', 'Refund started',
                    format('We got your return for %s. %s is on its way back to you.', o.order_no, _rs(amt)),
                    jsonb_build_object('order_id', o.id));
  else
    update returns set status = 'closed', received_at = now() where id = r.id;
  end if;
  return jsonb_build_object('status', (select status from returns where id = r.id), 'refund', amt);
end $$;

create function public.store_lookup(p_code text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  select jsonb_build_object('sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour,
                            'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode,
                            'on_hand', coalesce(v.on_hand, 0), 'reserved', coalesce(v.reserved, 0), 'bin_code', v.bin_code)
  into r
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id
  left join inventory v on v.sku_id = s.id and v.store_id = my_store_id()
  where upper(s.barcode) = upper(trim(p_code)) or upper(s.sku_code) = upper(trim(p_code));
  if r is null then
    perform _fail('UNKNOWN_CODE', 'No product has this code.');
  end if;
  return r;
end $$;

create function public.store_set_bin(p_sku uuid, p_bin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  sid := my_store_id();
  if coalesce(trim(p_bin), '') !~ '^[A-Za-z0-9-]{1,12}$' then
    perform _fail('BAD_BIN', 'Shelf codes look like A-01-3.');
  end if;
  insert into inventory (store_id, sku_id, bin_code) values (sid, p_sku, upper(trim(p_bin)))
  on conflict (store_id, sku_id) do update set bin_code = excluded.bin_code;
  return jsonb_build_object('bin_code', upper(trim(p_bin)));
end $$;

-- Stock count. Only managers can change the on-hand figure.
create function public.store_count(p_sku uuid, p_counted int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_manager']::user_role[]);
  sid uuid := my_store_id();
  v inventory;
begin
  select * into v from inventory where store_id = sid and sku_id = p_sku for update;
  if v.sku_id is null then
    insert into inventory (store_id, sku_id) values (sid, p_sku) returning * into v;
  end if;
  if p_counted is null or p_counted < 0 then
    perform _fail('BAD_QTY', 'Enter the number you counted.');
  end if;
  if p_counted < v.reserved then
    perform _fail('COUNT_BELOW_RESERVED', format('%s of these are held for open orders. Finish those first.', v.reserved));
  end if;
  if p_counted <> v.on_hand then
    update inventory set on_hand = p_counted where store_id = sid and sku_id = p_sku;
    insert into inventory_movements (store_id, sku_id, change, reason, by_user)
    values (sid, p_sku, p_counted - v.on_hand, 'adjust', uid);
  end if;
  return jsonb_build_object('on_hand', p_counted, 'change', p_counted - v.on_hand);
end $$;

create function public.store_dashboard() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid; today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  sid := my_store_id();
  return jsonb_build_object(
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = sid),
    'queue', (select jsonb_build_object(
                'confirmed', count(*) filter (where status = 'confirmed'),
                'picking', count(*) filter (where status = 'picking'),
                'packed', count(*) filter (where status = 'packed'))
              from orders where store_id = sid),
    'today', (select jsonb_build_object(
                'orders', count(*) filter (where status <> 'cancelled'),
                'delivered', count(*) filter (where status in ('delivered', 'return_requested', 'completed')))
              from orders where store_id = sid and (placed_at at time zone 'Asia/Kolkata')::date = today),
    'avg_pack_seconds', (select round(avg(extract(epoch from l.created_at - o.confirmed_at)))
                         from orders o join audit_logs l on l.table_name = 'orders' and l.row_id = o.id::text
                           and l.action = 'status' and l.after ->> 'status' = 'packed'
                         where o.store_id = sid and (o.placed_at at time zone 'Asia/Kolkata')::date = today),
    'low_stock', (select coalesce(jsonb_agg(jsonb_build_object('sku_id', s.id, 'title', p.title, 'size', s.size,
                                                               'colour', s.colour, 'available', v.on_hand - v.reserved)
                                            order by v.on_hand - v.reserved, p.title), '[]')
                  from (select * from inventory where store_id = sid and on_hand - reserved <= 2
                        order by on_hand - reserved limit 30) v
                  join skus s on s.id = v.sku_id and s.is_active join products p on p.id = s.product_id
                  where p.status = 'live'),
    'riders_online', (select count(*) from rider_profiles where home_store_id = sid and is_online
                      and last_seen_at > now() - interval '2 minutes'),
    'pending_shipments', (select count(*) from inbound_shipments where store_id = sid and status = 'notified'),
    'pending_returns', (select count(*) from returns r join orders o on o.id = r.order_id
                        where o.store_id = sid and r.status = 'requested'));
end $$;

-- Rider app ----------------------------------------------------------------

create function public._my_delivery(p_order uuid) returns public.deliveries
language plpgsql security definer set search_path = public, extensions as $$
declare d deliveries;
begin
  select * into d from deliveries
  where order_id = p_order and rider_id = _require(array['rider']::user_role[]) for update;
  if d.id is null then
    perform _fail('JOB_NOT_FOUND', 'This order isn''t assigned to you.');
  end if;
  return d;
end $$;

create function public.rider_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'online', coalesce(rp.is_online, false), 'kyc_status', rp.kyc_status,
    'home', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
             from stores where id = rp.home_store_id),
    'offer', (select jsonb_build_object(
                'order_id', o.id, 'order_no', o.order_no, 'mode', o.delivery_mode,
                'expires_in', greatest(ceil(extract(epoch from d.offer_expires_at - now())), 0),
                'pickup', case when o.delivery_mode = 'drone'
                               then (select pd.society from drone_jobs j join drone_pads pd on pd.id = j.pad_id
                                     where j.order_id = o.id)
                               else (select name from stores where id = o.store_id) end,
                'drop', coalesce(o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark', 'Customer'),
                'items', (select sum(qty) from order_items where order_id = o.id),
                'try_at_door', o.try_at_door, 'pay', _rider_pay(o.id))
              from deliveries d join orders o on o.id = d.order_id
              where d.offered_to = uid and d.status = 'offered' and d.offer_expires_at > now()
              order by d.offer_expires_at limit 1),
    'active', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_status', d.status,
                 'mode', o.delivery_mode, 'try_at_door', o.try_at_door, 'payment_method', o.payment_method,
                 'payment_status', o.payment_status, 'total', o.total, 'final_total', o.final_total,
                 'amount_due', case when o.payment_method = 'pay_at_door' then o.final_total end,
                 'door_payment', (select status from payments where order_id = o.id and purpose = 'at_door'
                                  order by created_at desc limit 1),
                 'store', (select jsonb_build_object('name', name, 'address', address, 'lat', _lat(location),
                                                     'lng', _lng(location)) from stores where id = o.store_id),
                 'drop', o.address_snapshot - 'phone' - 'name',
                 'customer', jsonb_build_object('name', coalesce(o.address_snapshot ->> 'name', 'Customer'),
                                                'phone_last4', right(o.address_snapshot ->> 'phone', 4)),
                 'items', _order_items_json(o.id), 'pay', _rider_pay(o.id))
                 order by d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')),
    'today', (select jsonb_build_object('deliveries', count(distinct order_id), 'earnings', coalesce(sum(amount), 0))
              from rider_earnings where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today));
end $$;

create function public.rider_set_online(p_online boolean, p_lat float8 default null, p_lng float8 default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  r record;
begin
  select * into rp from rider_profiles where user_id = uid;
  if p_online and coalesce(rp.kyc_status, 'pending') <> 'approved' then
    perform _fail('KYC_PENDING', 'Your documents are still being checked. We''ll tell you when you can start.');
  end if;
  if not p_online and exists (select 1 from deliveries where rider_id = uid
                              and status in ('assigned', 'picked_up', 'arrived')) then
    perform _fail('FINISH_ACTIVE', 'Finish your current order before going offline.');
  end if;
  update rider_profiles set is_online = p_online, last_seen_at = now(),
    last_location = case when p_lat is not null and p_lng is not null then _point(p_lat, p_lng) else last_location end
  where user_id = uid;
  if p_online then
    perform _redispatch(rp.home_store_id);
  else
    for r in update deliveries set declined_by = array_append(declined_by, uid), status = 'pending',
                                   offered_to = null, offer_expires_at = null
             where offered_to = uid and status = 'offered' returning order_id loop
      perform _dispatch(r.order_id);
    end loop;
  end if;
  return rider_jobs();
end $$;

create function public.rider_ping(p_lat float8, p_lng float8) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  pt geography := _point(p_lat, p_lng);
begin
  update rider_profiles set last_location = pt, last_seen_at = now() where user_id = uid;
  -- A free rider's ping also offers them any order at their store still waiting for a rider.
  if not exists (select 1 from deliveries where (rider_id = uid and status in ('assigned', 'picked_up', 'arrived'))
                    or (offered_to = uid and status = 'offered' and offer_expires_at > now()))
     and exists (select 1 from rider_profiles where user_id = uid and is_online) then
    perform _redispatch((select home_store_id from rider_profiles where user_id = uid));
  end if;
  insert into rider_locations (rider_id, order_id, location)
  select uid, d.order_id, pt from deliveries d
  where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')
    and not exists (select 1 from rider_locations l where l.order_id = d.order_id
                    and l.recorded_at > now() - interval '3 seconds');
  return jsonb_build_object('has_offer', exists (select 1 from deliveries where offered_to = uid
                                                 and status = 'offered' and offer_expires_at > now()));
end $$;

create function public.rider_accept(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  d deliveries;
  o orders;
begin
  update deliveries set status = 'assigned', rider_id = uid, assigned_at = now(), offered_to = null,
                        offer_expires_at = null
  where order_id = p_order and offered_to = uid and status = 'offered' and offer_expires_at > now()
  returning * into d;
  if d.id is null then
    perform _fail('OFFER_EXPIRED', 'This order went to another rider.');
  end if;
  select * into o from orders where id = p_order;
  perform _notify(o.customer_id, 'rider_assigned', 'Rider assigned',
                  format('%s will deliver %s.', coalesce((select full_name from profiles where id = uid), 'Your rider'),
                         o.order_no), jsonb_build_object('order_id', o.id));
  return rider_jobs();
end $$;

create function public.rider_decline(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider']::user_role[]);
begin
  update deliveries set declined_by = array_append(declined_by, uid), status = 'pending', offered_to = null,
                        offer_expires_at = null
  where order_id = p_order and offered_to = uid and status = 'offered';
  if found then
    perform _dispatch(p_order);
  end if;
  return rider_jobs();
end $$;

-- The bag QR code holds the order number, so the rider can't leave with someone else's bag.
create function public.rider_pickup(p_order uuid, p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
begin
  select * into o from orders where id = p_order;
  if d.mode <> 'rider' or d.status <> 'assigned' then
    perform _fail('BAD_STATUS', 'This order is already picked up.');
  end if;
  if upper(trim(coalesce(p_code, ''))) <> o.order_no then
    perform _fail('WRONG_BAG', 'This bag is for a different order.');
  end if;
  if o.status <> 'packed' then
    perform _fail('NOT_PACKED', 'This order isn''t packed yet. Ask the store team.');
  end if;
  o := _set_status(o.id, array['packed']::order_status[], 'out_for_delivery');
  update deliveries set status = 'picked_up', picked_at = now() where id = d.id;
  perform _dispatch_stock(o.id);
  perform _notify(o.customer_id, 'out_for_delivery', 'On the way', format('%s has left the store.', o.order_no),
                  jsonb_build_object('order_id', o.id));
  return rider_jobs();
end $$;

create function public.rider_arrived(p_order uuid, p_lat float8 default null, p_lng float8 default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  radius int := coalesce(_cfg('arrival_radius_m')::int, 0);
  dist float8;
begin
  select * into o from orders where id = p_order;
  if d.mode <> 'rider' or d.status <> 'picked_up' then
    perform _fail('BAD_STATUS', 'Pick up the bag first.');
  end if;
  if radius > 0 then
    if p_lat is null or p_lng is null then
      perform _fail('LOCATION_NEEDED', 'Turn on location so we can confirm you''ve arrived.');
    end if;
    dist := st_distance(_point(p_lat, p_lng), _point((o.address_snapshot ->> 'lat')::float8,
                                                      (o.address_snapshot ->> 'lng')::float8));
    if dist > radius then
      perform _fail('TOO_FAR', format('You''re %s m from the address. Get closer and try again.', round(dist)));
    end if;
  end if;
  o := _set_status(o.id, array['out_for_delivery']::order_status[], 'arrived');
  update deliveries set status = 'arrived', arrived_at = now() where id = d.id;
  if p_lat is not null and p_lng is not null then
    insert into rider_locations (rider_id, order_id, location) values (d.rider_id, o.id, _point(p_lat, p_lng));
  end if;
  perform _notify(o.customer_id, 'rider_arrived', 'Your rider is at the door',
                  'Share your delivery code when you have your order.', jsonb_build_object('order_id', o.id));
  return rider_jobs();
end $$;

create function public.rider_start_tryon(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
begin
  select * into o from orders where id = d.order_id;
  if not o.try_at_door then
    perform _fail('NO_TRY_ON', 'This order doesn''t include try at the door.');
  end if;
  perform _set_status(o.id, array['arrived']::order_status[], 'trying_on');
  return rider_jobs();
end $$;

-- Works out what the customer keeps. Prepaid orders get the difference refunded;
-- pay-at-door orders get a UPI payment request for the final amount.
create function public.rider_finalize(p_order uuid, p_returned jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  x record;
  kept bigint;
  v_final bigint;
  rid uuid;
begin
  select * into o from orders where id = d.order_id for update;
  if o.status not in ('arrived', 'trying_on') then
    perform _fail('BAD_STATUS', 'Mark yourself arrived first.');
  end if;
  if o.final_total is not null then
    perform _fail('ALREADY_FINALIZED', 'The bill for this order is already settled.');
  end if;
  if jsonb_array_length(coalesce(p_returned, '[]')) > 0 then
    if not o.try_at_door then
      perform _fail('NO_TRY_ON', 'This order doesn''t include try at the door.');
    end if;
    insert into returns (order_id, kind, reason, status) values (o.id, 'at_door', 'Returned at the door', 'requested')
    returning id into rid;
    for x in select * from jsonb_to_recordset(p_returned) as t(order_item_id uuid, qty int) loop
      update order_items set returned_qty = x.qty
      where id = x.order_item_id and order_id = o.id and x.qty between 1 and qty;
      if not found then
        perform _fail('BAD_RETURN_ITEM', 'Check the returned pieces and try again.');
      end if;
      insert into return_items (return_id, order_item_id, qty) values (rid, x.order_item_id, x.qty);
    end loop;
  end if;

  select coalesce(sum(unit_price * (qty - returned_qty)), 0) into kept from order_items where order_id = o.id;
  v_final := kept + o.delivery_fee - least(o.discount, kept);
  update orders set final_total = v_final where id = o.id;

  if o.payment_method = 'online' and o.payment_status = 'paid' and o.total > v_final then
    perform _refund(o.id, o.total - v_final, 'Returned at the door');
  elsif o.payment_method = 'pay_at_door' and v_final > 0 then
    insert into payments (order_id, purpose, amount) values (o.id, 'at_door', v_final);
  end if;
  return jsonb_build_object('final_total', v_final, 'kept_subtotal', kept,
                            'amount_due', case when o.payment_method = 'pay_at_door' then v_final else 0 end,
                            'refund', case when o.payment_method = 'online' then greatest(o.total - v_final, 0) else 0 end);
end $$;

-- Hands the order over. A wrong code is counted (and not rolled back), so this returns errors instead of raising.
create function public.rider_complete(p_order uuid, p_otp text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  pay jsonb;
  max_tries int := 5;
begin
  select * into o from orders where id = d.order_id;
  if o.status not in ('arrived', 'trying_on') then
    perform _fail('BAD_STATUS', 'Mark yourself arrived first.');
  end if;
  if o.final_total is null then
    perform rider_finalize(o.id, '[]');
    select * into o from orders where id = o.id;
  end if;
  if o.payment_method = 'pay_at_door' and o.final_total > 0
     and not exists (select 1 from payments where order_id = o.id and purpose = 'at_door' and status = 'captured') then
    perform _fail('PAYMENT_PENDING', 'Waiting for the customer''s UPI payment.');
  end if;
  if d.otp_attempts >= max_tries then
    perform _fail('OTP_LOCKED', 'Too many wrong codes. Call Vetsra support to finish this delivery.');
  end if;
  if coalesce(trim(p_otp), '') <> d.otp then
    update deliveries set otp_attempts = otp_attempts + 1 where id = d.id;
    return jsonb_build_object('ok', false, 'error', 'BAD_OTP', 'attempts_left', max_tries - d.otp_attempts - 1);
  end if;

  update deliveries set status = 'delivered', done_at = now() where id = d.id;
  perform _set_status(o.id, array['arrived', 'trying_on']::order_status[], 'delivered');
  if o.payment_method = 'pay_at_door' then
    update orders set payment_status = 'paid' where id = o.id;
  end if;
  update drone_jobs set status = 'delivered' where order_id = o.id;
  pay := _rider_pay(o.id);
  insert into rider_earnings (rider_id, order_id, kind, amount)
  values (d.rider_id, o.id, 'base', (pay ->> 'base')::bigint), (d.rider_id, o.id, 'distance', (pay ->> 'distance')::bigint)
  on conflict do nothing;
  perform _notify(o.customer_id, 'delivered', 'Delivered', format('%s is delivered. Enjoy!', o.order_no),
                  jsonb_build_object('order_id', o.id));
  return jsonb_build_object('ok', true);
end $$;

create function public.rider_earnings_summary() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  return jsonb_build_object(
    'today', (select coalesce(sum(amount), 0) from rider_earnings
              where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today),
    'week', (select coalesce(sum(amount), 0) from rider_earnings
             where rider_id = uid and created_at > now() - interval '7 days'),
    'unpaid', (select coalesce(sum(amount), 0) from rider_earnings where rider_id = uid and paid_at is null),
    'recent', (select coalesce(jsonb_agg(jsonb_build_object('order_no', o.order_no, 'amount', t.amount, 'at', t.at)
                                         order by t.at desc), '[]')
               from (select order_id, sum(amount) as amount, max(created_at) as at from rider_earnings
                     where rider_id = uid group by order_id order by max(created_at) desc limit 30) t
               join orders o on o.id = t.order_id));
end $$;

-- Payments (called by Edge Functions with the service key) -----------------

create function public.begin_online_payment(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare o orders;
begin
  select * into o from orders where id = p_order and customer_id = _uid();
  if o.id is null or o.status <> 'placed' or o.payment_method <> 'online' then
    perform _fail('NOTHING_TO_PAY', 'This order doesn''t need a payment.');
  end if;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'amount', o.total, 'currency', 'INR',
                            'name', o.address_snapshot ->> 'name', 'phone', o.address_snapshot ->> 'phone');
end $$;

create function public.door_payment_due(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  p payments;
begin
  if not exists (select 1 from deliveries where order_id = p_order and rider_id = _require(array['rider']::user_role[])) then
    perform _fail('JOB_NOT_FOUND', 'This order isn''t assigned to you.');
  end if;
  select * into p from payments where order_id = p_order and purpose = 'at_door' order by created_at desc limit 1;
  if p.id is null then
    perform _fail('NOTHING_TO_PAY', 'Settle the bill first.');
  end if;
  return jsonb_build_object('payment_id', p.id, 'amount', p.amount, 'status', p.status,
                            'order_no', (select order_no from orders where id = p_order));
end $$;

create function public.register_payment_order(p_order uuid, p_provider_order text, p_purpose text default 'order')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare o orders; pid uuid;
begin
  select * into o from orders where id = p_order;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'Unknown order.');
  end if;
  if p_purpose = 'order' then
    insert into payments (order_id, purpose, provider_order_id, amount) values (o.id, 'order', p_provider_order, o.total)
    returning id into pid;
  else
    update payments set provider_order_id = p_provider_order
    where id = (select id from payments where order_id = o.id and purpose = 'at_door' and status = 'created'
                order by created_at desc limit 1)
    returning id into pid;
  end if;
  if pid is null then
    perform _fail('NOTHING_TO_PAY', 'No payment is waiting for this order.');
  end if;
  return jsonb_build_object('payment_id', pid);
end $$;

-- Razorpay webhook calls this after checking the signature. Safe to call twice.
create function public.confirm_payment(p_provider_order text, p_provider_payment text, p_method text, p_amount bigint)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p payments; o orders;
begin
  select * into p from payments where provider_order_id = p_provider_order for update;
  if p.id is null then
    perform _fail('PAYMENT_NOT_FOUND', 'Unknown payment.');
  end if;
  if p.status = 'captured' then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;
  if p_amount <> p.amount then
    perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', p.amount, p_amount));
  end if;
  update payments set status = 'captured', provider_payment_id = p_provider_payment, method = p_method, paid_at = now()
  where id = p.id;
  select * into o from orders where id = p.order_id;
  if p.purpose = 'order' then
    update orders set payment_status = 'paid' where id = o.id;
    if o.status = 'placed' then
      perform _confirm(o.id);
    elsif o.status = 'cancelled' then
      perform _refund(o.id, p.amount, 'Paid after the order was cancelled');
    end if;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create function public.refunds_to_process() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('refund_id', r.id, 'amount', r.amount, 'order_no', o.order_no,
                                               'provider_payment_id', p.provider_payment_id)), '[]')
  from refunds r join orders o on o.id = r.order_id left join payments p on p.id = r.payment_id
  where r.status = 'processing' and r.provider_refund_id is null
$$;

create function public.mark_refund(p_refund uuid, p_status public.refund_status, p_provider_refund text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r refunds; refunded bigint; paid bigint;
begin
  update refunds set status = p_status, provider_refund_id = coalesce(p_provider_refund, provider_refund_id)
  where id = p_refund returning * into r;
  if r.id is null then
    perform _fail('REFUND_NOT_FOUND', 'Unknown refund.');
  end if;
  if p_status = 'processed' then
    select coalesce(sum(amount), 0) into refunded from refunds where order_id = r.order_id and status = 'processed';
    select coalesce(sum(amount), 0) into paid from payments where order_id = r.order_id and status = 'captured';
    update orders set payment_status = case when refunded >= paid then 'refunded'::payment_state
                                            else 'partially_refunded'::payment_state end
    where id = r.order_id;
    perform _notify(o.customer_id, 'refund_done', 'Refund sent',
                    format('%s is back in your account for %s.', _rs(r.amount), o.order_no),
                    jsonb_build_object('order_id', o.id))
    from orders o where o.id = r.order_id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Scheduled jobs -------------------------------------------------------------

create function public.expire_unpaid_orders() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0;
begin
  for r in select id from orders where status = 'placed' and payment_method = 'online'
           and placed_at < now() - make_interval(mins => coalesce(_cfg('payment_timeout_min')::int, 15)) loop
    perform _cancel(r.id, array['placed']::order_status[], 'Payment not completed');
    n := n + 1;
  end loop;
  return n;
end $$;

create function public.complete_old_orders() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0;
begin
  for r in select id from orders where status = 'delivered'
           and delivered_at < now() - make_interval(hours => coalesce(_cfg('return_window_hours')::int, 24)) loop
    perform _set_status(r.id, array['delivered']::order_status[], 'completed');
    n := n + 1;
  end loop;
  return n;
end $$;

create function public.redispatch_all() returns void
language sql security definer set search_path = public, extensions as $$ select _redispatch(null) $$;

-- Drone partner webhook. Failed or cancelled flights fall back to a rider when the bag is still in the store.
create function public.drone_event(p_order uuid, p_status public.drone_status, p_eta timestamptz default null,
                                   p_event jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare j drone_jobs; o orders;
begin
  update drone_jobs set status = p_status, eta_at = coalesce(p_eta, eta_at), last_event = p_event
  where order_id = p_order returning * into j;
  if j.id is null then
    perform _fail('DRONE_JOB_NOT_FOUND', 'Unknown drone job.');
  end if;
  select * into o from orders where id = p_order;

  if p_status = 'landed' and o.status = 'out_for_delivery' then
    perform _set_status(o.id, array['out_for_delivery']::order_status[], 'arrived');
    update deliveries set status = 'arrived', arrived_at = now() where order_id = o.id and rider_id is not null;
    perform _notify(o.customer_id, 'drone_landed', 'Your order has landed',
                    format('It''s at the %s pad. Share your delivery code at the door.',
                           (select society from drone_pads where id = j.pad_id)), jsonb_build_object('order_id', o.id));
  elsif p_status in ('failed', 'cancelled') then
    if o.status in ('confirmed', 'picking', 'packed') then
      update orders set delivery_mode = 'rider' where id = o.id;
      update deliveries set mode = 'rider', rider_id = null, status = 'pending', offered_to = null,
                            offer_expires_at = null, declined_by = '{}', assigned_at = null
      where order_id = o.id;
      perform _dispatch(o.id);
      perform _notify(o.customer_id, 'drone_fallback', 'Coming by rider instead',
                      'The drone can''t fly right now, so a rider will bring your order.', jsonb_build_object('order_id', o.id));
    else
      perform _notify(p.id, 'drone_problem', 'Drone problem on ' || o.order_no, p_status::text,
                      jsonb_build_object('order_id', o.id))
      from profiles p where p.role in ('ops', 'admin');
    end if;
  end if;
  return jsonb_build_object('ok', true);
end $$;
