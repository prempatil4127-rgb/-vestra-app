-- Inventory and store performance for central: every store's stock (pieces, value at selling price, and cost: what
-- Vestra owes the brand after its commission), what sold and what it earned, losses, returns waiting, stock that
-- can't be sold, and what customers are asking for. The console adds stores up by city, cluster or all of India, so
-- each figure here is per store and simple to sum.
--
-- Stores get a city (backfilled from the store code) and a cluster (a group of stores central chooses).
--
-- "Contribution" is what the store earned Vestra in the period minus the direct costs Vestra records: commission on
-- goods kept by customers, plus delivery fees, minus discounts, rider pay, stock found missing in counts (at cost) and
-- written-off returns.
-- It is not profit: rent, staff and packaging aren't in the system.

alter table public.stores add column city text, add column cluster text;

-- A store's city when central hasn't set one: from the city part of its code (PNQ-BAN-01 is Pune).
create function public._city_of(p_store public.stores) returns text language sql immutable as $$
  select coalesce(nullif(btrim(p_store.city), ''), case split_part(p_store.code, '-', 1)
    when 'PNQ' then 'Pune' when 'BOM' then 'Mumbai' when 'BLR' then 'Bengaluru' when 'DEL' then 'Delhi'
    when 'HYD' then 'Hyderabad' when 'MAA' then 'Chennai' when 'CCU' then 'Kolkata' when 'AMD' then 'Ahmedabad'
    else split_part(p_store.code, '-', 1) end)
$$;

-- Central: a store's city and cluster (empty clears the cluster).
create function public.ops_set_store_area(p_store uuid, p_city text, p_cluster text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  if length(btrim(coalesce(p_city, ''))) < 2 then
    perform _fail('CITY_REQUIRED', 'Give the store a city.');
  end if;
  update stores set city = btrim(p_city), cluster = nullif(btrim(coalesce(p_cluster, '')), '') where id = p_store;
  if not found then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_area', 'stores', p_store::text, jsonb_build_object('city', btrim(p_city), 'cluster', nullif(btrim(coalesce(p_cluster, '')), '')));
  return jsonb_build_object('city', btrim(p_city), 'cluster', nullif(btrim(coalesce(p_cluster, '')), ''));
end $$;

-- Every active store's figures for the last p_days days (stock figures are as of now). Money in paise.
create function public.ops_inventory_report(p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  since timestamptz := now() - make_interval(days => least(greatest(coalesce(p_days, 30), 1), 365));
begin
  perform _ops();
  return (
    with
    sku as (
      select k.id, k.price, k.is_active and p.status = 'live' as sellable, p.title, k.size, k.colour, k.sku_code,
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
               'sku_id', a.sku_id, 'title', k.title, 'size', k.size, 'colour', k.colour, 'sku_code', k.sku_code,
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
