-- Geofencing phase 1: ride-time rings, live zone modes and special areas. Migration 175 applies them wherever
-- serviceability, fees and ETA are worked out.
-- Rings: per store, the area a rider reaches in N minutes (8, 10, 12 or any 5 to 30; the Console gets them from the
-- Mapbox Isochrone API), with an extra delivery fee (paise) and ETA minutes for pins in that ring. A pin's ring is the
-- smallest ring holding it; a pin inside the zone but outside every ring counts as the largest ring.
-- Modes (only shrink a store that has rings): rain mode (per store, set by ops or the store's manager) serves pins
-- within rain_ring_min and adds rain_eta_add minutes and a rain_fee (without rings it only adds those); night (IST
-- between night_from and night_to) serves pins within night_ring_min; peak (store pressure, as busy ETA and surge
-- count it, at peak_shrink_pressure or more) serves pins within peak_ring_min. The store's own busy pause
-- (store_load_check) is unchanged and stays the last resort: it pauses on its own, higher, load thresholds.
-- Special areas (ops): no_delivery (with a time window: an event closure), no_cod, drone_no_fly, extra_fee; for every
-- store (store_id null) or one store.

create table if not exists public.store_rings (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id) on delete cascade,
  minutes int not null check (minutes between 5 and 30),
  area extensions.geography(geometry, 4326) not null,  -- Polygon or MultiPolygon
  fee_add bigint not null default 0 check (fee_add >= 0),
  eta_add int not null default 0 check (eta_add >= 0),
  updated_at timestamptz not null default now(),
  unique (store_id, minutes)
);
create index if not exists store_rings_area_idx on public.store_rings using gist (area);
alter table public.store_rings enable row level security;

create table if not exists public.special_areas (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('no_delivery', 'no_cod', 'drone_no_fly', 'extra_fee')),
  name text not null,
  area extensions.geography(geometry, 4326) not null,  -- Polygon or MultiPolygon
  store_id uuid references public.stores (id) on delete cascade,  -- null: every store
  fee_add bigint not null default 0 check (fee_add >= 0),
  eta_add int not null default 0 check (eta_add >= 0),
  starts_at timestamptz,
  ends_at timestamptz,
  is_active boolean not null default true,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (starts_at is null or ends_at is null or ends_at > starts_at)
);
create index if not exists special_areas_area_idx on public.special_areas using gist (area) where is_active;
alter table public.special_areas enable row level security;

alter table public.stores add column if not exists rain_mode boolean not null default false;

insert into app_config (key, value, is_public) values
  ('rain_ring_min', '10', false),
  ('rain_eta_add', '5', false),
  ('rain_fee', '1000', false),
  ('night_from', '"23:00"', false),
  ('night_to', '"06:00"', false),
  ('night_ring_min', '8', false),
  ('peak_shrink_pressure', '2', false),
  ('peak_ring_min', '10', false)
on conflict (key) do nothing;

-- "8 PM", "8:30 PM", or "26 Nov, 8 PM" when it isn't today (IST).
create or replace function public._ist_clock(p_at timestamptz) returns text
language sql stable set search_path = public, extensions as $$
  select case when _ist(p_at)::date <> _ist_day() then to_char(_ist(p_at), 'FMDD Mon') || ', ' else '' end
         || to_char(_ist(p_at), case when extract(minute from _ist(p_at)) = 0 then 'FMHH12 AM' else 'FMHH12:MI AM' end)
$$;

-- Everything the geofence says about delivering from p_store to p_pt at p_at (now, or a closed store's next opening
-- for an order placed for later):
-- {served, area_reason (null | no_delivery | closed_area | rain | night | busy_edge), area_msg, ring_min (null without
-- rings), ring_fee, ring_eta, area_fee (ring + extra-fee areas), area_eta, rain, rain_fee, rain_eta, cod_allowed,
-- no_fly (a drone_no_fly area covers the pin)}. Null for no store. Special-area windows and night are judged at p_at;
-- rain and busy edge only apply now. For fees and ETA a pin outside every ring counts as the largest ring; for the
-- rain, night and peak limits it is beyond all of them. One special-area lookup and one ring lookup; the store's
-- pressure only when peak shrink could matter.
drop function if exists public._pin_rules(uuid, extensions.geography);
create or replace function public._pin_rules(p_store uuid, p_pt extensions.geography, p_at timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sa record;
  rg record;
  rain boolean;
  has_rings boolean;
  live boolean := coalesce(p_at, now()) <= now() + interval '1 minute';  -- not an order for later
  at timestamptz := coalesce(p_at, now());
  nf time := coalesce(_cfg('night_from') #>> '{}', '23:00')::time;
  nt time := coalesce(_cfg('night_to') #>> '{}', '06:00')::time;
  t time := _ist(coalesce(p_at, now()))::time;
  reach int;  -- the pin's ring for the mode limits: beyond all of them when outside every ring
  reason text;
  msg text;
begin
  if p_store is null or p_pt is null then
    return null;
  end if;
  select coalesce(bool_or(kind = 'no_delivery'), false) as closed,
         coalesce(bool_or(kind = 'no_delivery' and ends_at is null), false) as forever,
         max(ends_at) filter (where kind = 'no_delivery') as until,
         coalesce(bool_or(kind = 'no_cod'), false) as no_cod,
         coalesce(bool_or(kind = 'drone_no_fly'), false) as no_fly,
         coalesce(sum(fee_add) filter (where kind = 'extra_fee'), 0)::bigint as fee,
         coalesce(sum(eta_add) filter (where kind = 'extra_fee'), 0)::int as eta
  into sa
  from special_areas
  where is_active and st_covers(area, p_pt) and (store_id is null or store_id = p_store)
    and (starts_at is null or starts_at <= at) and (ends_at is null or ends_at > at);
  select s.rain_mode and live into rain from stores s where s.id = p_store;
  select r.minutes, r.fee_add, r.eta_add, st_covers(r.area, p_pt) as inside into rg
  from store_rings r where r.store_id = p_store
  order by not st_covers(r.area, p_pt), case when st_covers(r.area, p_pt) then r.minutes else -r.minutes end
  limit 1;
  has_rings := rg.minutes is not null;
  reach := case when rg.inside then rg.minutes else 1000000 end;

  if sa.closed and sa.forever then
    reason := 'no_delivery';
    msg := 'We don''t deliver to this spot.';
  elsif sa.closed then
    reason := 'closed_area';
    msg := format('This area is closed until %s.', _ist_clock(sa.until));
  elsif has_rings and coalesce(rain, false) and reach > coalesce((_cfg('rain_ring_min') #>> '{}')::int, 10) then
    reason := 'rain';
    msg := 'It''s raining: we''re delivering closer to the store for now.';
  elsif has_rings and nf <> nt and (case when nf < nt then t >= nf and t < nt else t >= nf or t < nt end)
        and reach > coalesce((_cfg('night_ring_min') #>> '{}')::int, 8) then
    reason := 'night';
    msg := format('We''ll be back here at %s.',
                  to_char(nt, case when extract(minute from nt) = 0 then 'FMHH12 AM' else 'FMHH12:MI AM' end));
  elsif has_rings and live and reach > coalesce((_cfg('peak_ring_min') #>> '{}')::int, 10) then
    if _eta_pressure(p_store) >= coalesce((_cfg('peak_shrink_pressure') #>> '{}')::int, 2) then
      reason := 'busy_edge';
      msg := 'We''re very busy: we''re delivering closer to the store for now. Try again soon.';
    end if;
  end if;

  return jsonb_build_object(
    'served', reason is null, 'area_reason', reason, 'area_msg', msg,
    'ring_min', rg.minutes, 'ring_fee', coalesce(rg.fee_add, 0), 'ring_eta', coalesce(rg.eta_add, 0),
    'area_fee', coalesce(rg.fee_add, 0) + sa.fee, 'area_eta', coalesce(rg.eta_add, 0) + sa.eta,
    'rain', coalesce(rain, false),
    'rain_fee', case when rain then coalesce((_cfg('rain_fee') #>> '{}')::bigint, 1000) else 0 end,
    'rain_eta', case when rain then coalesce((_cfg('rain_eta_add') #>> '{}')::int, 5) else 0 end,
    'cod_allowed', not sa.no_cod, 'no_fly', sa.no_fly);
end $$;

-- When the geofence is judged for this store: now, or its next opening while it is outside its hours (an order then
-- is for later).
create or replace function public._geo_at(p_store uuid) returns timestamptz
language sql stable security definer set search_path = public, extensions as $$
  select case when p_store is null or coalesce(_store_hours_open(p_store), true) then now()
              else _next_opening(p_store) end
$$;

-- A drone_no_fly area over this point (a pad, or a pin) for this store, now.
create or replace function public._no_fly(p_store uuid, p_pt extensions.geography) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select p_pt is not null and exists (
    select 1 from special_areas
    where kind = 'drone_no_fly' and is_active and st_covers(area, p_pt) and (store_id is null or store_id = p_store)
      and (starts_at is null or starts_at <= now()) and (ends_at is null or ends_at > now()))
$$;

-- A GeoJSON Polygon or MultiPolygon, or null when it isn't one.
create or replace function public._geo_area(p jsonb) returns extensions.geography
language plpgsql stable set search_path = public, extensions as $$
declare g geometry;
begin
  g := st_setsrid(st_geomfromgeojson(p::text), 4326);
  if g is null or geometrytype(g) not in ('POLYGON', 'MULTIPOLYGON') or not st_isvalid(g) then
    return null;
  end if;
  return g::geography;
exception when others then
  return null;
end $$;

-- Rings ---------------------------------------------------------------------------------------------------------------

-- Ops: a store's rings, smallest first: [{minutes, area (GeoJSON), fee_add, eta_add, updated_at}].
create or replace function public.ops_store_rings(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from stores where id = p_store) then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('minutes', minutes, 'area', st_asgeojson(area)::jsonb,
                                                       'fee_add', fee_add, 'eta_add', eta_add, 'updated_at', updated_at)
                                    order by minutes), '[]')
          from store_rings where store_id = p_store);
end $$;

-- Ops: replaces all of a store's rings with p_rings [{minutes, area GeoJSON, fee_add, eta_add}] (an empty list
-- removes them: the store then works as it did before rings). Returns ops_store_rings.
create or replace function public.ops_save_store_rings(p_store uuid, p_rings jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  perform _ops();
  if not exists (select 1 from stores where id = p_store) then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  if jsonb_typeof(p_rings) is distinct from 'array' or jsonb_array_length(p_rings) > 6 then
    perform _fail('BAD_RING', 'Send up to 6 rings.');
  end if;
  for r in select x from jsonb_array_elements(p_rings) x loop
    if jsonb_typeof(r -> 'minutes') is distinct from 'number' or (r ->> 'minutes')::numeric not between 5 and 30
       or (r ->> 'minutes')::numeric <> trunc((r ->> 'minutes')::numeric) then
      perform _fail('BAD_RING', 'Each ring is a whole number of minutes from 5 to 30.');
    end if;
    if coalesce((r ->> 'fee_add')::numeric, 0) not between 0 and 100000
       or coalesce((r ->> 'eta_add')::numeric, 0) not between 0 and 60 then
      perform _fail('BAD_RING', 'Extra fee is 0 to 100000 paise (₹1000) and extra time 0 to 60 minutes.');
    end if;
    if _geo_area(r -> 'area') is null then
      perform _fail('BAD_AREA', format('The %s-minute ring''s shape isn''t a closed area.', r ->> 'minutes'));
    end if;
  end loop;
  if (select count(distinct (x ->> 'minutes')::int) from jsonb_array_elements(p_rings) x) < jsonb_array_length(p_rings) then
    perform _fail('BAD_RING', 'Two rings have the same minutes.');
  end if;
  delete from store_rings where store_id = p_store;
  insert into store_rings (store_id, minutes, area, fee_add, eta_add)
  select p_store, (x ->> 'minutes')::int, _geo_area(x -> 'area'), coalesce((x ->> 'fee_add')::bigint, 0),
         coalesce((x ->> 'eta_add')::int, 0)
  from jsonb_array_elements(p_rings) x;
  return ops_store_rings(p_store);
end $$;

-- Rain mode -----------------------------------------------------------------------------------------------------------

-- Ops for any store, or the store's own manager. Returns {store_id, rain_mode}.
create or replace function public.ops_set_rain_mode(p_store uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['ops', 'admin', 'store_manager']::user_role[]);
  me profiles;
begin
  select * into me from profiles where id = uid;
  if me.role = 'store_manager' and me.store_id is distinct from p_store then
    perform _fail('NOT_ALLOWED', 'You can only change your own store.');
  end if;
  update stores set rain_mode = coalesce(p_on, false) where id = p_store;
  if not found then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'rain_mode', 'stores', p_store::text, jsonb_build_object('rain_mode', coalesce(p_on, false)));
  return jsonb_build_object('store_id', p_store, 'rain_mode', coalesce(p_on, false));
end $$;

-- Special areas -------------------------------------------------------------------------------------------------------

-- Ops: every special area, newest first, with active_now (switched on and inside its time window).
create or replace function public.ops_special_areas() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', a.id, 'kind', a.kind, 'name', a.name, 'area', st_asgeojson(a.area)::jsonb, 'store_id', a.store_id,
      'store', s.code, 'fee_add', a.fee_add, 'eta_add', a.eta_add, 'starts_at', a.starts_at, 'ends_at', a.ends_at,
      'is_active', a.is_active,
      'active_now', a.is_active and (a.starts_at is null or a.starts_at <= now()) and (a.ends_at is null or a.ends_at > now()))
    order by a.created_at desc), '[]')
    from special_areas a left join stores s on s.id = a.store_id);
end $$;

-- Ops: creates (no id) or changes a special area. p = {id?, kind, name, area GeoJSON, store_id?, fee_add, eta_add,
-- starts_at?, ends_at?, is_active}. Returns ops_special_areas().
create or replace function public.ops_save_special_area(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  shape geography := _geo_area(p -> 'area');
  starts timestamptz;
  ends timestamptz;
begin
  if coalesce(p ->> 'kind', '') not in ('no_delivery', 'no_cod', 'drone_no_fly', 'extra_fee') then
    perform _fail('BAD_KIND', 'Pick no delivery, no cash, drone no-fly or extra fee.');
  end if;
  if coalesce(trim(p ->> 'name'), '') = '' then
    perform _fail('NAME_REQUIRED', 'Name the area.');
  end if;
  if shape is null then
    perform _fail('BAD_AREA', 'The area must be closed shapes that don''t cross themselves.');
  end if;
  if p ->> 'store_id' is not null and not exists (select 1 from stores where id = (p ->> 'store_id')::uuid) then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  if coalesce((p ->> 'fee_add')::numeric, 0) not between 0 and 100000 or coalesce((p ->> 'eta_add')::numeric, 0) not between 0 and 60 then
    perform _fail('BAD_FEE', 'Extra fee is 0 to 100000 paise (₹1000) and extra time 0 to 60 minutes.');
  end if;
  begin
    starts := (p ->> 'starts_at')::timestamptz;
    ends := (p ->> 'ends_at')::timestamptz;
  exception when others then
    perform _fail('BAD_TIMES', 'Use a date and time for the start and end.');
  end;
  if starts is not null and ends is not null and ends <= starts then
    perform _fail('BAD_TIMES', 'The end must be after the start.');
  end if;
  if p ->> 'id' is null then
    insert into special_areas (kind, name, area, store_id, fee_add, eta_add, starts_at, ends_at, is_active, created_by)
    values (p ->> 'kind', trim(p ->> 'name'), shape, (p ->> 'store_id')::uuid, coalesce((p ->> 'fee_add')::bigint, 0),
            coalesce((p ->> 'eta_add')::int, 0), starts, ends, coalesce((p ->> 'is_active')::boolean, true), uid);
  else
    update special_areas set kind = p ->> 'kind', name = trim(p ->> 'name'), area = shape,
      store_id = (p ->> 'store_id')::uuid, fee_add = coalesce((p ->> 'fee_add')::bigint, 0),
      eta_add = coalesce((p ->> 'eta_add')::int, 0), starts_at = starts, ends_at = ends,
      is_active = coalesce((p ->> 'is_active')::boolean, true), updated_at = now()
    where id = (p ->> 'id')::uuid;
    if not found then
      perform _fail('NOT_FOUND', 'That area is gone.');
    end if;
  end if;
  return ops_special_areas();
end $$;

-- Ops: removes a special area. Returns ops_special_areas().
create or replace function public.ops_delete_special_area(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  delete from special_areas where id = p_id;
  if not found then
    perform _fail('NOT_FOUND', 'That area is gone.');
  end if;
  return ops_special_areas();
end $$;

select public._apply_grants();
