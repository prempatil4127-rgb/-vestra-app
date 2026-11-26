-- Geofencing phase 1, hexagon zones. The Console works out H3 cells itself (the server never does H3 maths: hosted
-- Supabase may have no h3 extension and PGlite has none) and saves a zone as its cells plus their outline. Point in
-- area stays PostGIS on zones.area. A zone keeps either painted geohash squares (migration 017) or hexagons, never
-- both: saving hexes clears the squares, and painting squares (or drawing the area any other way) clears the hexes.
-- ops_heat_points gives the Console demand points to bin into hexes, rounded to 3 decimals (~110 m) for privacy.

alter table public.zones add column if not exists h3_cells text[]
  check (h3_cells is null or cardinality(h3_cells) between 1 and 20000);

-- 20261016000017_coverage.sql, plus hexagons: a new shape drops whichever cell list wasn't saved with it.
create or replace function public._zones_drop_stale_cells() returns trigger
language plpgsql set search_path = public, extensions as $$
begin
  if st_hausdorffdistance(new.area::geometry, old.area::geometry) > 1e-6 then
    if new.geohashes is not distinct from old.geohashes then
      new.geohashes := null;
    end if;
    if new.h3_cells is not distinct from old.h3_cells then
      new.h3_cells := null;
    end if;
  end if;
  return new;
end $$;

-- Saves a zone from H3 cells: p = {zone_id?, store_id, name, h3: [cell ids], area: GeoJSON Polygon or MultiPolygon
-- (the cells' outline, one connected piece), delivery_fee, free_delivery_above, rider_eta_min, catalog_eta_min,
-- is_active}. Returns the zone as ops_zones shows it, plus cells (how many).
create or replace function public.ops_save_zone_hex(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  cells text[];
  shape geometry;
  zid uuid := (p ->> 'zone_id')::uuid;
begin
  perform _ops();
  if jsonb_typeof(p -> 'h3') = 'array' then
    select array_agg(distinct lower(c)) into cells from jsonb_array_elements_text(p -> 'h3') c;
  end if;
  if cells is null then
    perform _fail('NO_CELLS', 'Pick at least one hexagon.');
  end if;
  if cardinality(cells) > 20000 then
    perform _fail('TOO_MANY_CELLS', 'That''s too many hexagons for one zone. Use bigger ones or split it.');
  end if;
  if exists (select 1 from unnest(cells) c where c !~ '^8[0-9a-f]{14}$') then
    perform _fail('BAD_CELL', 'One of the hexagons isn''t valid. Reload and try again.');
  end if;
  begin
    shape := st_setsrid(st_geomfromgeojson(p ->> 'area'), 4326);
  exception when others then
    perform _fail('BAD_AREA', 'Draw the delivery area again.');
  end;
  if shape is null or geometrytype(shape) not in ('POLYGON', 'MULTIPOLYGON') or not st_isvalid(shape) then
    perform _fail('BAD_AREA', 'The area must be closed shapes that don''t cross themselves.');
  end if;
  if st_numgeometries(shape) > 1 then
    perform _fail('ZONE_NOT_CONNECTED', format('The hexagons are in %s separate pieces. Join them or save each as its own zone.',
                                               st_numgeometries(shape)));
  end if;
  shape := st_geometryn(shape, 1);
  if zid is null and (p ->> 'store_id' is null or not exists (select 1 from stores where id = (p ->> 'store_id')::uuid)) then
    perform _fail('STORE_REQUIRED', 'Pick the store this zone belongs to.');
  end if;
  if zid is null and coalesce(trim(p ->> 'name'), '') = '' then
    perform _fail('NAME_REQUIRED', 'Name the zone.');
  end if;

  if zid is null then
    insert into zones (store_id, name, area, h3_cells, geohashes, delivery_fee, free_delivery_above, rider_eta_min,
                       catalog_eta_min, is_active)
    values ((p ->> 'store_id')::uuid, trim(p ->> 'name'), shape::geography, cells, null,
            coalesce((p ->> 'delivery_fee')::bigint, 2900), coalesce((p ->> 'free_delivery_above')::bigint, 99900),
            coalesce((p ->> 'rider_eta_min')::int, 12), coalesce((p ->> 'catalog_eta_min')::int, 45),
            coalesce((p ->> 'is_active')::boolean, true))
    returning id into zid;
  else
    update zones set area = shape::geography, h3_cells = cells, geohashes = null,
      store_id = coalesce((p ->> 'store_id')::uuid, store_id),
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

-- 20261016000017_coverage.sql, now {cells, h3}: cells are the precision 7 geohash squares (the painted ones, or every
-- square whose centre is inside), h3 the zone's saved hexagons (null when it has none).
create or replace function public.ops_zone_cells(p_zone uuid) returns jsonb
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
    return jsonb_build_object('cells', to_jsonb(z.geohashes), 'h3', to_jsonb(z.h3_cells));
  end if;
  box := st_extent(z.area::geometry);
  return jsonb_build_object('h3', to_jsonb(z.h3_cells), 'cells', (
    select coalesce(jsonb_agg(st_geohash(pt, 7)), '[]')
    from generate_series(floor((st_xmin(box) + 180) / w)::int, floor((st_xmax(box) + 180) / w)::int) i
    cross join generate_series(floor((st_ymin(box) + 90) / h)::int, floor((st_ymax(box) + 90) / h)::int) j
    cross join lateral (select st_setsrid(st_makepoint(-180 + (i + 0.5) * w, -90 + (j + 0.5) * h), 4326) as pt) c
    where st_covers(z.area::geometry, pt)));
end $$;

-- Demand points for the hexagon planner: saved addresses ('address' where we deliver, 'outside' where we don't) and
-- orders of the last p_days days ('order'). Rounded to 3 decimals (~110 m) and counted per rounded point (w).
create or replace function public.ops_heat_points(p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare days int := least(greatest(coalesce(p_days, 30), 1), 365);
begin
  perform _ops();
  return (
    select coalesce(jsonb_agg(jsonb_build_object('lat', lat, 'lng', lng, 'kind', kind, 'w', w)), '[]')
    from (
      select round(_lat(a.location)::numeric, 3) as lat, round(_lng(a.location)::numeric, 3) as lng,
             case when exists (select 1 from zones z join stores s on s.id = z.store_id and s.is_active
                               where z.is_active and st_covers(z.area, a.location)) then 'address' else 'outside' end as kind,
             count(*)::int as w
      from addresses a group by 1, 2, 3
      union all
      select round((o.address_snapshot ->> 'lat')::numeric, 3), round((o.address_snapshot ->> 'lng')::numeric, 3), 'order',
             count(*)::int
      from orders o
      where o.status <> 'cancelled' and o.placed_at > now() - make_interval(days => days) and o.address_snapshot ? 'lat'
      group by 1, 2) t);
end $$;

select public._apply_grants();
