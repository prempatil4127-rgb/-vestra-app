-- Confirm location: building outlines from OpenStreetMap (loaded by scripts/load_buildings.mjs from
-- supabase/osm/pune_buildings.geojson), so the "Confirm location" screen can outline what the pin is on.
-- building_at: the approved society around the point (as society_at finds it), else the smallest building holding it,
-- else the nearest building within 15 m; null otherwise. OSM data needs its credit shown (ODbL).

create table if not exists public.buildings (
  id bigint generated always as identity primary key,
  osm_id text not null unique,
  name text,
  kind text,  -- OSM's building= value (house, apartments, yes...)
  area extensions.geography(polygon, 4326) not null
);
create index if not exists buildings_area_idx on public.buildings using gist (area);
alter table public.buildings enable row level security;

-- What the pin is on: null, or {name, area (GeoJSON), source: 'society' | 'building', credit}.
create or replace function public.building_at(p_lat float8, p_lng float8) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  pt geography;
  sid uuid;
  b buildings;
begin
  perform _uid();
  begin
    pt := _point(p_lat, p_lng);
  exception when others then
    pt := null;
  end;
  if pt is null then
    perform _fail('BAD_POINT', 'Pick a place on the map.');
  end if;
  sid := _society_around(pt);
  if sid is not null then
    return (select jsonb_build_object('name', s.name, 'area', st_asgeojson(s.area, 6)::jsonb, 'source', 'society',
                                      'credit', case when s.source = 'osm' then '© OpenStreetMap contributors' end)
            from societies s where s.id = sid);
  end if;
  select * into b from buildings where st_covers(area, pt) order by st_area(area) limit 1;
  if b.id is null then
    select * into b from buildings where st_dwithin(area, pt, 15) order by st_distance(area, pt) limit 1;
  end if;
  if b.id is null then
    return null;
  end if;
  return jsonb_build_object('name', b.name, 'area', st_asgeojson(b.area, 6)::jsonb, 'source', 'building',
                            'credit', '© OpenStreetMap contributors');
end $$;

select public._apply_grants();
