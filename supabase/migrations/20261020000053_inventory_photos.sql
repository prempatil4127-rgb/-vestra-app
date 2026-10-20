-- Catalog photos on inventory: every item the store screens and the console's inventory page show carries its main
-- product photo (the first of the product's catalog photos), so stock, moves, low stock, pick lists, counts and
-- customer demand show the product, not just its name. Each function is the same as its last version apart from
-- the photo (and the category, which the photo-less fallback uses for its icon).

-- Same as 20261019000048 apart from the photo.
create or replace function public.store_stock(p_query text default null, p_view text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid; term text := nullif(lower(btrim(p_query)), '');
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  if p_view is not null and p_view not in ('put_away', 'flagged', 'low') then
    perform _fail('BAD_VIEW', 'Unknown view.');
  end if;
  return (select coalesce(jsonb_agg(x order by x ->> 'title', x ->> 'size'), '[]') from (
    select jsonb_build_object(
      'sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
      'sku_code', s.sku_code, 'barcode', s.barcode, 'image', (select file_path from product_images where product_id = p.id order by sort limit 1),
      'category_slug', (select slug from categories where id = p.category_id), 'on_hand', v.on_hand, 'reserved', v.reserved,
      'available', v.on_hand - v.reserved, 'pick_face', v.bin_code,
      'category', (select name from categories where id = p.category_id),
      'putaway_to', case when _uses_planogram(sid) and exists (select 1 from shelf_stock r where r.location_id = _sys_loc(sid, 'receiving')
                                                                and r.sku_id = s.id and r.qty > 0)
                         then coalesce((select code from store_locations where id = _putaway_bin(sid, s.id)), 'NONE') end,
      'putaway_room', (select _bin_room(_putaway_bin(sid, s.id)) where _uses_planogram(sid)),
      'locations', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'kind', l.kind, 'qty', ss.qty,
                                                                 'flagged', ss.flagged_at is not null)
                                              order by l.kind <> 'shelf', (l.code = v.bin_code) desc, l.code), '[]')
                    from shelf_stock ss join store_locations l on l.id = ss.location_id
                    where l.store_id = sid and ss.sku_id = s.id and (ss.qty > 0 or ss.flagged_at is not null))) as x
    from inventory v join skus s on s.id = v.sku_id join products p on p.id = s.product_id join brands b on b.id = p.brand_id
    where v.store_id = sid
      and (term is null or lower(p.title) like '%' || term || '%' or lower(s.sku_code) = term or s.barcode = btrim(p_query)
           or exists (select 1 from shelf_stock ss where ss.location_id = _shelf_id(sid, term) and ss.sku_id = s.id
                      and (ss.qty > 0 or ss.flagged_at is not null)))
      and (p_view is null
           or (p_view = 'put_away' and exists (select 1 from shelf_stock ss where ss.location_id = _sys_loc(sid, 'receiving')
                                               and ss.sku_id = s.id and ss.qty > 0))
           or (p_view = 'flagged' and exists (select 1 from shelf_stock ss join store_locations l on l.id = ss.location_id
                                              where l.store_id = sid and ss.sku_id = s.id and ss.flagged_at is not null))
           or (p_view = 'low' and v.on_hand - v.reserved <= 2 and p.status = 'live'))
    order by p.title, s.size limit 100) t);
end $$;

-- Same as 20261019000041 apart from the photo.
create or replace function public._store_items_json(p_order uuid, p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour,
    'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode, 'bin_code', x.shelf,
    'image', (select file_path from product_images where product_id = p.id order by sort limit 1), 'category', (select slug from categories where id = p.category_id),
    'qty', i.qty, 'returned_qty', i.returned_qty, 'unit_price', i.unit_price)
    order by x.shelf nulls last, p.title, s.size), '[]')
  from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
  join brands b on b.id = p.brand_id
  left join lateral (select l.code as shelf from store_locations l
                     where l.id = (_pick_order(p_store, s.id))[1]) x on true
  where i.order_id = p_order
$$;

-- Same as 20261019000042 apart from the photo.
create or replace function public.store_count_start(p_task uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  t count_tasks := _count_task(p_task);
begin
  if t.status not in ('open', 'recount') then
    perform _fail('COUNT_CLOSED', 'This shelf doesn''t need counting now.');
  end if;
  if t.status = 'recount' and t.first_by = uid then
    perform _fail('RECOUNT_BY_SOMEONE_ELSE', 'You did the first count. Someone else does the recount.');
  end if;
  if t.counting_by <> uid and t.counting_since > now() - interval '20 minutes' then
    perform _fail('BEING_COUNTED', format('%s is counting this shelf.', (select full_name from profiles where id = t.counting_by)));
  end if;
  update count_tasks set counting_by = uid, counting_since = now() where id = t.id;
  return jsonb_build_object(
    'id', t.id, 'status', t.status, 'shelf', (select code from store_locations where id = t.location_id),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                'sku_code', s.sku_code, 'barcode', s.barcode, 'image', (select file_path from product_images where product_id = p.id order by sort limit 1)) order by p.title, s.size), '[]')
              from skus s join products p on p.id = s.product_id
              where s.id in (select sku_id from shelf_stock where location_id = t.location_id and (qty > 0 or flagged_at is not null)
                             union select sku_id from count_lines where task_id = t.id)));
end $$;

-- Same as 20261020000050 apart from the photo.
create or replace function public.ops_inventory_report(p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  since timestamptz := now() - make_interval(days => least(greatest(coalesce(p_days, 30), 1), 365));
begin
  perform _ops();
  return (
    with
    sku as (
      select k.id, k.price, k.is_active and p.status = 'live' as sellable, p.title, k.size, k.colour, k.sku_code,
             (select file_path from product_images where product_id = p.id order by sort limit 1) as image,
             1 - b.commission_pct / 100 as brand_share, b.commission_pct / 100 as our_share
      from skus k join products p on p.id = k.product_id join brands b on b.id = p.brand_id
    ),
    inv as (
      select v.store_id,
             count(*) filter (where v.on_hand > 0) as skus,
             coalesce(sum(v.on_hand), 0) as units,
             coalesce(sum(v.reserved), 0) as reserved,
             coalesce(sum(v.on_hand * k.price), 0) as value,
             round(coalesce(sum(v.on_hand * k.price * k.brand_share), 0)) as cost,
             count(*) filter (where k.sellable and v.on_hand - v.reserved <= 0) as out_of_stock,
             count(*) filter (where k.sellable and v.on_hand - v.reserved between 1 and 2) as low_stock,
             coalesce(sum(v.on_hand) filter (where not k.sellable), 0) as dead_units,
             coalesce(sum(v.on_hand * k.price) filter (where not k.sellable), 0) as dead_value
      from inventory v join sku k on k.id = v.sku_id group by v.store_id
    ),
    ord as (
      select o.store_id, count(*) as orders,
             count(*) filter (where o.status = 'cancelled') as cancelled,
             count(*) filter (where o.delivered_at is not null) as delivered,
             count(*) filter (where o.delivered_at > o.eta_at) as late,
             coalesce(sum(o.delivery_fee) filter (where o.delivered_at is not null), 0) as fees,
             coalesce(sum(o.discount) filter (where o.delivered_at is not null), 0) as discounts
      from orders o where o.placed_at >= since group by o.store_id
    ),
    sold as (
      select o.store_id,
             coalesce(sum(i.unit_price * (i.qty - i.returned_qty)), 0) as sales,
             coalesce(sum(i.qty - i.returned_qty), 0) as units,
             round(coalesce(sum(i.unit_price * (i.qty - i.returned_qty) * k.our_share), 0)) as commission
      from orders o join order_items i on i.order_id = o.id join sku k on k.id = i.sku_id
      where o.delivered_at >= since group by o.store_id
    ),
    riders as (
      select o.store_id, coalesce(sum(e.amount), 0) as pay
      from rider_earnings e join orders o on o.id = e.order_id
      where e.kind <> 'tip' and e.created_at >= since group by o.store_id
    ),
    adjust as (
      select m.store_id, coalesce(sum(-m.change), 0) as units, round(coalesce(sum(-m.change * k.price * k.brand_share), 0)) as cost
      from inventory_movements m join sku k on k.id = m.sku_id
      where m.reason = 'adjust' and m.change < 0 and m.created_at >= since  -- shortfalls only: stock added by a count isn't income
      group by m.store_id
    ),
    ret as (
      select o.store_id,
             coalesce(sum(ri.qty) filter (where r.status = 'requested'), 0) as waiting_units,
             coalesce(sum(ri.qty * i.unit_price) filter (where r.status = 'requested'), 0) as waiting_value,
             coalesce(sum(ri.qty) filter (where r.received_at >= since), 0) as received_units,
             coalesce(sum(ri.qty) filter (where ri.grade = 'write_off' and r.received_at >= since), 0) as written_off_units,
             round(coalesce(sum(ri.qty * i.unit_price * k.brand_share) filter (where ri.grade = 'write_off' and r.received_at >= since), 0)) as written_off_cost,
             coalesce(sum(ri.qty) filter (where ri.grade = 'back_to_brand' and r.received_at >= since), 0) as to_brand_units
      from returns r join orders o on o.id = r.order_id join return_items ri on ri.return_id = r.id
      join order_items i on i.id = ri.order_item_id join sku k on k.id = i.sku_id
      group by o.store_id
    ),
    damaged as (
      select sh.store_id, coalesce(sum(it.qty_damaged), 0) as units, coalesce(sum(it.qty_damaged * k.price), 0) as value
      from inbound_shipments sh join inbound_items it on it.shipment_id = sh.id join sku k on k.id = it.sku_id
      where sh.received_at >= since group by sh.store_id
    ),
    asked as (
      select o.store_id, i.sku_id, sum(i.qty) as units, count(distinct o.id) as orders
      from orders o join order_items i on i.order_id = o.id
      where o.placed_at >= since group by o.store_id, i.sku_id
    ),
    top as (
      select a.store_id, jsonb_agg(jsonb_build_object(
               'sku_id', a.sku_id, 'title', k.title, 'size', k.size, 'colour', k.colour, 'sku_code', k.sku_code, 'image', k.image,
               'units', a.units, 'orders', a.orders,
               'available', greatest(coalesce(v.on_hand - v.reserved, 0), 0)) order by a.units desc, k.title) as items
      from (select *, row_number() over (partition by store_id order by units desc, sku_id) as rn from asked) a
      join sku k on k.id = a.sku_id left join inventory v on v.store_id = a.store_id and v.sku_id = a.sku_id
      where a.rn <= 10 group by a.store_id
    )
    select jsonb_build_object('days', least(greatest(coalesce(p_days, 30), 1), 365), 'since', since,
      'stores', coalesce(jsonb_agg(jsonb_build_object(
        'id', s.id, 'code', s.code, 'name', s.name, 'address', s.address, 'lat', _lat(s.location), 'lng', _lng(s.location),
        'city', _city_of(s), 'cluster', s.cluster,
        'open', coalesce(_store_open(s.id), false),
        'stock', jsonb_build_object(
          'skus', coalesce(inv.skus, 0), 'units', coalesce(inv.units, 0), 'reserved', coalesce(inv.reserved, 0),
          'value', coalesce(inv.value, 0), 'cost', coalesce(inv.cost, 0),
          'out_of_stock', coalesce(inv.out_of_stock, 0), 'low_stock', coalesce(inv.low_stock, 0)),
        'sales', jsonb_build_object(
          'orders', coalesce(ord.orders, 0), 'delivered', coalesce(ord.delivered, 0), 'cancelled', coalesce(ord.cancelled, 0),
          'late', coalesce(ord.late, 0), 'units', coalesce(sold.units, 0), 'value', coalesce(sold.sales, 0)),
        'money', jsonb_build_object(
          'commission', coalesce(sold.commission, 0), 'fees', coalesce(ord.fees, 0), 'discounts', coalesce(ord.discounts, 0),
          'rider_pay', coalesce(riders.pay, 0), 'adjustments', coalesce(adjust.cost, 0),
          'written_off', coalesce(ret.written_off_cost, 0),
          'contribution', coalesce(sold.commission, 0) + coalesce(ord.fees, 0) - coalesce(ord.discounts, 0)
                          - coalesce(riders.pay, 0) - coalesce(adjust.cost, 0) - coalesce(ret.written_off_cost, 0)),
        'returns', jsonb_build_object(
          'waiting_units', coalesce(ret.waiting_units, 0), 'waiting_value', coalesce(ret.waiting_value, 0),
          'received_units', coalesce(ret.received_units, 0)),
        'unsellable', jsonb_build_object(
          'off_sale_units', coalesce(inv.dead_units, 0), 'off_sale_value', coalesce(inv.dead_value, 0),
          'damaged_units', coalesce(damaged.units, 0), 'damaged_value', coalesce(damaged.value, 0),
          'written_off_units', coalesce(ret.written_off_units, 0), 'to_brand_units', coalesce(ret.to_brand_units, 0),
          'adjusted_units', coalesce(adjust.units, 0)),
        'demand', coalesce(top.items, '[]'))
        order by _city_of(s), s.cluster nulls last, s.code), '[]'))
    from stores s
    left join inv on inv.store_id = s.id left join ord on ord.store_id = s.id left join sold on sold.store_id = s.id
    left join riders on riders.store_id = s.id left join adjust on adjust.store_id = s.id left join ret on ret.store_id = s.id
    left join damaged on damaged.store_id = s.id left join top on top.store_id = s.id
    where s.is_active);
end $$;

select public._apply_grants();
