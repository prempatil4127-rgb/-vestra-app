-- Geofencing phase 3: the delivery area on the address screen, and a waitlist for places we don't deliver to yet.
-- service_area: the outlines of active zones whose store is within 8 km of a point (simplified to about 10 m), whether
-- the point is served right now (the serviceability rules: rain, night, busy and closures included) and whether it is
-- covered at all (an active zone of an active store, outside permanent no-delivery areas).
-- join_waitlist (customers): saves the point once per shopper per ~200 m, at most 10 waiting points a shopper
-- (WAITLIST_FULL); ALREADY_SERVED where the point is covered, even while rain or a closure stops deliveries for now.
-- When a zone is added, changed or switched on (any save path: a trigger on zones), waitlisters it now covers get one
-- 'now_serving' notification each and are marked notified. ops_heat_points shows pending waitlist points.

create table if not exists public.waitlist (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  location extensions.geography(point, 4326) not null,
  created_at timestamptz not null default now(),
  notified_at timestamptz
);
create index if not exists waitlist_location_idx on public.waitlist using gist (location) where notified_at is null;
create index if not exists waitlist_user_idx on public.waitlist (user_id);
alter table public.waitlist enable row level security;

-- A permanent no-delivery area over the point for this store (or every store): not a place we will serve.
create or replace function public._never_here(p_store uuid, p_pt extensions.geography) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from special_areas a
                 where a.kind = 'no_delivery' and a.is_active and a.ends_at is null
                   and (a.starts_at is null or a.starts_at <= now())
                   and (a.store_id is null or a.store_id = p_store) and st_covers(a.area, p_pt))
$$;

-- We cover the point: an active zone of an active store holds it, outside permanent no-delivery areas. Whether it is
-- served right now (rain, night, busy, timed closures, store hours) is serviceability's question, not this one.
create or replace function public._covered(p_pt extensions.geography) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from zones z join stores s on s.id = z.store_id and s.is_active
                 where st_covers(z.area, p_pt) and z.is_active and not _never_here(z.store_id, p_pt))
$$;

-- The delivery area near a point: {served, covered, areas: [{store_id, store_name, area (GeoJSON)}]}.
create or replace function public.service_area(p_lat float8, p_lng float8) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare pt geography;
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
  return jsonb_build_object(
    'served', coalesce((serviceability(p_lat, p_lng) ->> 'serviceable')::boolean, false),
    'covered', _covered(pt),
    'areas', (select coalesce(jsonb_agg(jsonb_build_object(
                'store_id', s.id, 'store_name', s.name,
                'area', st_asgeojson(st_simplifypreservetopology(z.area::geometry, 0.0001), 6)::jsonb)
                order by s.name, z.rider_eta_min), '[]')
              from zones z join stores s on s.id = z.store_id and s.is_active
              where z.is_active and st_dwithin(s.location, pt, 8000)));
end $$;

-- A shopper asks to hear when we deliver to a point: {joined: true}, or {joined: false, already: true} when they're on
-- the list within 200 m of it. One join at a time per shopper (a lock), so a double tap can't add the point twice.
create or replace function public.join_waitlist(p_lat float8, p_lng float8) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['customer']::user_role[]);
  pt geography;
begin
  begin
    pt := _point(p_lat, p_lng);
  exception when others then
    pt := null;
  end;
  if pt is null then
    perform _fail('BAD_POINT', 'Pick a place on the map.');
  end if;
  if _covered(pt) then
    perform _fail('ALREADY_SERVED', 'We already deliver here. Save it as an address and order.');
  end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));
  if exists (select 1 from waitlist where user_id = uid and notified_at is null and st_dwithin(location, pt, 200)) then
    return jsonb_build_object('joined', false, 'already', true);
  end if;
  if (select count(*) from waitlist where user_id = uid and notified_at is null) >= 10 then
    perform _fail('WAITLIST_FULL', 'You''re waiting for 10 places already. We''ll tell you when we reach them.');
  end if;
  insert into waitlist (user_id, location) values (uid, pt);
  return jsonb_build_object('joined', true);
end $$;

-- A zone was added, changed or switched on: tell the waitlisters it now covers, once each. Nothing to do when the
-- save left the shape, the store and the switch as they were.
create or replace function public._zone_waitlist_notify() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare w record;
begin
  if not new.is_active or not exists (select 1 from stores where id = new.store_id and is_active) then
    return null;
  end if;
  if tg_op = 'UPDATE' and old.is_active and new.store_id = old.store_id
     and st_equals(new.area::geometry, old.area::geometry) then
    return null;
  end if;
  -- One notification a shopper, even with several waiting points in the zone.
  for w in
    with done as (
      update waitlist set notified_at = now()
      where id in (select l.id from waitlist l
                   where st_covers(new.area, l.location) and l.notified_at is null
                     and not _never_here(new.store_id, l.location))
      returning user_id, location)
    select user_id, (array_agg(location))[1] as location from done group by user_id
  loop
    perform _notify(w.user_id, 'now_serving', 'Vestra now delivers to your area',
                    'Add your address and order: we deliver there now.',
                    jsonb_build_object('lat', _lat(w.location), 'lng', _lng(w.location)));
  end loop;
  return null;
end $$;

drop trigger if exists zones_waitlist_notify on public.zones;
create trigger zones_waitlist_notify after insert or update of area, is_active, store_id on public.zones
for each row execute function public._zone_waitlist_notify();


-- 20261125000173_geo_zones.sql, plus 'waitlist' points (shoppers still waiting for us to deliver there).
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
      group by 1, 2
      union all
      select round(_lat(w.location)::numeric, 3), round(_lng(w.location)::numeric, 3), 'waitlist', count(*)::int
      from waitlist w where w.notified_at is null
      group by 1, 2) t);
end $$;

select public._apply_grants();
