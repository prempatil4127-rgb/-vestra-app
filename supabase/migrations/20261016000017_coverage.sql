-- Coverage planner: decide which streets each dark store serves by painting geohash cells over a demand
-- heatmap. A zone saved this way keeps its cells, and its delivery area is the union of those cells.
-- Precision 7 cells are about 150 m x 150 m in Pune; the planner sends mixed precisions after merging
-- complete groups of 32 cells into their parent.

alter table public.zones add column geohashes text[]
  check (geohashes is null or cardinality(geohashes) between 1 and 20000);

-- Drawing the area any other way (circle, GeoJSON) drops the painted cells, so the two never disagree. Saving the
-- same shape back (e.g. switching the zone off on the Zones page) keeps them, despite GeoJSON rounding.
create function public._zones_drop_stale_cells() returns trigger
language plpgsql set search_path = public, extensions as $$
begin
  if new.geohashes is not distinct from old.geohashes
     and st_hausdorffdistance(new.area::geometry, old.area::geometry) > 1e-6 then
    new.geohashes := null;
  end if;
  return new;
end $$;

create trigger zones_drop_stale_cells before update of area on public.zones
for each row execute function public._zones_drop_stale_cells();

-- Demand per geohash cell: saved customer addresses (including where we don't deliver yet) and recent orders.
create function public.ops_coverage_heat(p_precision int default 7, p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare prec int := least(greatest(coalesce(p_precision, 7), 5), 8);
begin
  perform _ops();
  return (
    with a as (
      select st_geohash(a.location::geometry, prec) as gh, a.user_id,
             not exists (select 1 from zones z join stores s on s.id = z.store_id and s.is_active
                         where z.is_active and st_covers(z.area, a.location)) as unserved
      from addresses a
    ),
    o as (
      select st_geohash(st_setsrid(st_makepoint((o.address_snapshot ->> 'lng')::float8,
                                                (o.address_snapshot ->> 'lat')::float8), 4326), prec) as gh,
             coalesce(o.final_total, o.total) as amount
      from orders o
      where o.status <> 'cancelled' and o.placed_at > now() - make_interval(days => least(greatest(p_days, 1), 365))
        and o.address_snapshot ? 'lat'
    ),
    cells as (
      select gh, count(distinct user_id) as customers, count(distinct user_id) filter (where unserved) as unserved,
             0 as orders, 0::bigint as sales
      from a group by gh
      union all
      select gh, 0, 0, count(*), sum(amount) from o group by gh
    )
    select jsonb_build_object(
      'precision', prec,
      'cells', coalesce(jsonb_agg(jsonb_build_object('gh', gh, 'customers', customers, 'unserved', unserved,
                                                     'orders', orders, 'sales', sales)), '[]'))
    from (select gh, sum(customers)::int as customers, sum(unserved)::int as unserved, sum(orders)::int as orders,
                 sum(sales)::bigint as sales
          from cells group by gh) t);
end $$;

-- The precision 7 cells of a zone: the painted ones, or for a circle zone, every cell whose centre is inside.
create function public.ops_zone_cells(p_zone uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  z zones;
  w float8 := 360.0 / 262144;  -- precision 7: 18 bits of longitude
  h float8 := 180.0 / 131072;  -- and 17 bits of latitude
  box box2d;
begin
  perform _ops();
  select * into z from zones where id = p_zone;
  if z.id is null then
    perform _fail('ZONE_NOT_FOUND', 'Unknown zone.');
  end if;
  if z.geohashes is not null then
    return to_jsonb(z.geohashes);
  end if;
  box := st_extent(z.area::geometry);
  return (select coalesce(jsonb_agg(st_geohash(pt, 7)), '[]')
          from generate_series(floor((st_xmin(box) + 180) / w)::int, floor((st_xmax(box) + 180) / w)::int) i
          cross join generate_series(floor((st_ymin(box) + 90) / h)::int, floor((st_ymax(box) + 90) / h)::int) j
          cross join lateral (select st_setsrid(st_makepoint(-180 + (i + 0.5) * w, -90 + (j + 0.5) * h), 4326) as pt) c
          where st_covers(z.area::geometry, pt));
end $$;

-- Saves a zone from painted cells. The cells must form one connected area (holes are fine).
create function public.ops_save_zone_cells(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  cells text[];
  shape geometry;
  parts int;
  zid uuid := (p ->> 'id')::uuid;
begin
  perform _ops();
  select array_agg(distinct lower(c)) into cells from jsonb_array_elements_text(p -> 'cells') c;
  if cells is null then
    perform _fail('NO_CELLS', 'Paint at least one cell.');
  end if;
  if cardinality(cells) > 20000 then
    perform _fail('TOO_MANY_CELLS', 'That''s too many cells for one zone. Use a coarser brush or split it.');
  end if;
  if exists (select 1 from unnest(cells) c where c !~ '^[0-9b-hjkmnp-z]{5,8}$') then
    perform _fail('BAD_CELL', 'One of the cells isn''t a valid map square. Reload and try again.');
  end if;
  if zid is null and (p ->> 'store_id' is null or not exists (select 1 from stores where id = (p ->> 'store_id')::uuid)) then
    perform _fail('STORE_REQUIRED', 'Pick the store this zone belongs to.');
  end if;
  if coalesce(trim(p ->> 'name'), '') = '' and zid is null then
    perform _fail('NAME_REQUIRED', 'Name the zone.');
  end if;

  -- Snap to a fine grid first so neighbouring squares share exact edges and merge cleanly.
  shape := st_makevalid(st_unaryunion(st_snaptogrid(st_collect(array(select st_geomfromgeohash(c) from unnest(cells) c)),
                                                    1e-9)));
  shape := st_setsrid(st_collectionextract(shape, 3), 4326);
  parts := st_numgeometries(shape);
  if parts > 1 then
    perform _fail('ZONE_NOT_CONNECTED',
                  format('The painted area is in %s separate pieces. Join them or save each as its own zone.', parts));
  end if;
  shape := st_geometryn(shape, 1);

  if zid is null then
    insert into zones (store_id, name, area, geohashes, delivery_fee, free_delivery_above, rider_eta_min,
                       catalog_eta_min, is_active)
    values ((p ->> 'store_id')::uuid, trim(p ->> 'name'), shape::geography, cells,
            coalesce((p ->> 'delivery_fee')::bigint, 2900), coalesce((p ->> 'free_delivery_above')::bigint, 99900),
            coalesce((p ->> 'rider_eta_min')::int, 12), coalesce((p ->> 'catalog_eta_min')::int, 45),
            coalesce((p ->> 'is_active')::boolean, true))
    returning id into zid;
  else
    update zones set area = shape::geography, geohashes = cells,
      name = coalesce(nullif(trim(p ->> 'name'), ''), name),
      delivery_fee = coalesce((p ->> 'delivery_fee')::bigint, delivery_fee),
      free_delivery_above = coalesce((p ->> 'free_delivery_above')::bigint, free_delivery_above),
      rider_eta_min = coalesce((p ->> 'rider_eta_min')::int, rider_eta_min),
      catalog_eta_min = coalesce((p ->> 'catalog_eta_min')::int, catalog_eta_min),
      is_active = coalesce((p ->> 'is_active')::boolean, is_active)
    where id = zid returning id into zid;
    if zid is null then
      perform _fail('ZONE_NOT_FOUND', 'Unknown zone.');
    end if;
  end if;
  return (select z || jsonb_build_object('cells', cardinality(cells))
          from jsonb_array_elements(ops_zones()) z where z ->> 'id' = zid::text);
end $$;

select public._apply_grants();
