-- Geofencing phase 2, ops side of societies (schema in 176). Ops draw a society (outline, name, aliases, delivery
-- rules), add its gates and towers, approve or reject suggestions: ones grouped from customers' saved addresses
-- (ops_society_suggest) and ones imported once from OpenStreetMap (ops_import_societies). Approving a society points
-- the saved addresses inside it at it; rejecting or deleting lets them go.
-- ops_set_config (copied from 175, every key kept) also checks engineer A's rider fence settings (arrive_store_m,
-- gate_m, wrong_spot_m, left_zone_m, inserted here with their defaults) and society_suggest_min.

insert into app_config (key, value, is_public) values
  ('society_suggest_min', '3', false),
  ('arrive_store_m', '60', false),
  ('gate_m', '50', false),
  ('wrong_spot_m', '150', false),
  ('left_zone_m', '1500', false)
on conflict (key) do nothing;

-- A society name for grouping and matching: lower case, no punctuation, single spaces.
create or replace function public._society_key(p text) returns text
language sql immutable as $$
  select nullif(btrim(regexp_replace(regexp_replace(lower(coalesce(p, '')), '[[:punct:]]+', ' ', 'g'), '\s+', ' ', 'g')), '')
$$;

-- A GeoJSON Polygon, or a MultiPolygon's largest part, made valid; null when there is no area.
create or replace function public._geo_polygon(p jsonb) returns extensions.geography
language plpgsql stable set search_path = public, extensions as $$
declare g geometry;
begin
  g := st_collectionextract(st_makevalid(st_setsrid(st_geomfromgeojson(p::text), 4326)), 3);
  if g is null or st_isempty(g) then
    return null;
  end if;
  select d.geom into g from st_dump(g) d order by st_area(d.geom) desc limit 1;
  return g::geography;
exception when others then
  return null;
end $$;

-- One society as ops see it.
create or replace function public._society_ops_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', s.id, 'name', s.name, 'aliases', to_jsonb(s.aliases), 'area', st_asgeojson(s.area)::jsonb, 'rules', s.rules,
    'rules_note', s.rules_note, 'status', s.status, 'source', s.source, 'osm_id', s.osm_id,
    'gates', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'name', g.name, 'lat', _lat(g.location),
                                                           'lng', _lng(g.location), 'note', g.note, 'is_main', g.is_main)
                                        order by g.is_main desc, g.name), '[]')
              from society_gates g where g.society_id = s.id),
    'towers', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'lat', _lat(t.location),
                                                            'lng', _lng(t.location)) order by t.name), '[]')
               from society_towers t where t.society_id = s.id),
    'addresses', (select count(*) from addresses a where a.society_id = s.id))
  from societies s where s.id = p_id
$$;

-- Saved addresses follow a society's approval: inside an approved one they point at it (unless they already point
-- at another), otherwise they let go of it.
create or replace function public._society_link(p_id uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare s societies;
begin
  select * into s from societies where id = p_id;
  update addresses set society_id = null, tower_id = null
  where society_id = p_id and (s.id is null or s.status <> 'approved' or not st_covers(s.area, location));
  if s.status = 'approved' then
    update addresses set society_id = s.id where society_id is null and st_covers(s.area, location);
  end if;
end $$;

-- Ops: the societies, by status (all when p_status is null), approved first, then by name.
create or replace function public.ops_societies(p_status text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(_society_ops_json(s.id)
                                    order by case s.status when 'approved' then 0 when 'suggested' then 1 else 2 end, s.name), '[]')
          from societies s where p_status is null or s.status = p_status);
end $$;

-- Ops: creates (no id) or changes a society. p = {id?, name, aliases: [text], area: GeoJSON Polygon, rules
-- (riders_inside | meet_at_gate | security_call), rules_note, status (suggested | approved | rejected)}. Returns it.
create or replace function public.ops_save_society(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sid uuid := (p ->> 'id')::uuid;
  shape geography;
  names text[];
begin
  perform _ops();
  if sid is not null and not exists (select 1 from societies where id = sid) then
    perform _fail('NOT_FOUND', 'That society is gone.');
  end if;
  if (sid is null or p ? 'name') and coalesce(btrim(p ->> 'name'), '') = '' then
    perform _fail('NAME_REQUIRED', 'Name the society.');
  end if;
  if char_length(btrim(p ->> 'name')) > 120 then
    perform _fail('NAME_TOO_LONG', 'Keep the name under 120 letters.');
  end if;
  if sid is null or p ? 'area' then
    shape := _geo_polygon(p -> 'area');
    if shape is null then
      perform _fail('BAD_AREA', 'Draw the society''s outline as one closed shape.');
    end if;
  end if;
  if p ? 'rules' and coalesce(p ->> 'rules', '') not in ('riders_inside', 'meet_at_gate', 'security_call') then
    perform _fail('BAD_RULES', 'Pick riders go inside, meet at the gate, or security calls.');
  end if;
  if char_length(p ->> 'rules_note') > 200 then
    perform _fail('NOTE_TOO_LONG', 'Keep the note under 200 letters.');
  end if;
  if p ? 'status' and coalesce(p ->> 'status', '') not in ('suggested', 'approved', 'rejected') then
    perform _fail('BAD_STATUS', 'Pick suggested, approved or rejected.');
  end if;
  if jsonb_typeof(p -> 'aliases') = 'array' then
    select coalesce(array_agg(distinct btrim(x)) filter (where btrim(x) <> ''), '{}') into names
    from jsonb_array_elements_text(p -> 'aliases') x;
  end if;
  if sid is null then
    insert into societies (name, aliases, area, rules, rules_note, status, source)
    values (btrim(p ->> 'name'), coalesce(names, '{}'), shape, coalesce(p ->> 'rules', 'riders_inside'),
            nullif(btrim(p ->> 'rules_note'), ''), coalesce(p ->> 'status', 'approved'), 'ops')
    returning id into sid;
  else
    update societies set
      name = coalesce(nullif(btrim(p ->> 'name'), ''), name),
      aliases = coalesce(names, aliases),
      area = coalesce(shape, area),
      rules = coalesce(p ->> 'rules', rules),
      rules_note = case when p ? 'rules_note' then nullif(btrim(p ->> 'rules_note'), '') else rules_note end,
      status = coalesce(p ->> 'status', status),
      updated_at = now()
    where id = sid;
  end if;
  perform _society_link(sid);
  return _society_ops_json(sid);
end $$;

-- Ops: deletes a society with its gates and towers (addresses keep their text). Returns ops_societies().
create or replace function public.ops_delete_society(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  delete from societies where id = p_id;
  if not found then
    perform _fail('NOT_FOUND', 'That society is gone.');
  end if;
  return ops_societies();
end $$;

-- Ops: creates (no id) or changes a gate. p = {id?, society_id, name, lat, lng, note, is_main}; within 100 m of the
-- society. One main gate per society. Returns the society.
create or replace function public.ops_save_gate(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  s societies;
  gid uuid := (p ->> 'id')::uuid;
  pt geography;
begin
  perform _ops();
  select * into s from societies where id = coalesce((p ->> 'society_id')::uuid,
                                                     (select society_id from society_gates where id = gid));
  if s.id is null then
    perform _fail('SOCIETY_NOT_FOUND', 'Pick the society this gate belongs to.');
  end if;
  if coalesce(btrim(p ->> 'name'), '') = '' or char_length(btrim(p ->> 'name')) > 60 then
    perform _fail('NAME_REQUIRED', 'Name the gate (up to 60 letters), e.g. Gate 1.');
  end if;
  if char_length(p ->> 'note') > 200 then
    perform _fail('NOTE_TOO_LONG', 'Keep the note under 200 letters.');
  end if;
  begin
    pt := _point((p ->> 'lat')::float8, (p ->> 'lng')::float8);
  exception when others then
    pt := null;
  end;
  if pt is null then
    perform _fail('BAD_POINT', 'Put the gate on the map.');
  end if;
  if not st_dwithin(s.area, pt, 100) then
    perform _fail('GATE_FAR', 'A gate must be on the society''s edge or inside it.');
  end if;
  if coalesce((p ->> 'is_main')::boolean, false) then
    update society_gates set is_main = false where society_id = s.id and id is distinct from gid;
  end if;
  if gid is null then
    insert into society_gates (society_id, name, location, note, is_main)
    values (s.id, btrim(p ->> 'name'), pt, nullif(btrim(p ->> 'note'), ''), coalesce((p ->> 'is_main')::boolean, false));
  else
    update society_gates set name = btrim(p ->> 'name'), location = pt, note = nullif(btrim(p ->> 'note'), ''),
                             is_main = coalesce((p ->> 'is_main')::boolean, false)
    where id = gid and society_id = s.id;
    if not found then
      perform _fail('NOT_FOUND', 'That gate is gone.');
    end if;
  end if;
  return _society_ops_json(s.id);
end $$;

-- Ops: deletes a gate. Returns its society.
create or replace function public.ops_delete_gate(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _ops();
  delete from society_gates where id = p_id returning society_id into sid;
  if sid is null then
    perform _fail('NOT_FOUND', 'That gate is gone.');
  end if;
  return _society_ops_json(sid);
end $$;

-- Ops: creates (no id) or changes a tower. p = {id?, society_id, name, lat?, lng?}; a pin, when given, within 50 m of
-- the society. Names are unique in a society. Returns the society.
create or replace function public.ops_save_tower(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  s societies;
  tid uuid := (p ->> 'id')::uuid;
  pt geography;
begin
  perform _ops();
  select * into s from societies where id = coalesce((p ->> 'society_id')::uuid,
                                                     (select society_id from society_towers where id = tid));
  if s.id is null then
    perform _fail('SOCIETY_NOT_FOUND', 'Pick the society this tower belongs to.');
  end if;
  if coalesce(btrim(p ->> 'name'), '') = '' or char_length(btrim(p ->> 'name')) > 40 then
    perform _fail('NAME_REQUIRED', 'Name the tower (up to 40 letters), e.g. A Wing.');
  end if;
  if exists (select 1 from society_towers where society_id = s.id and lower(name) = lower(btrim(p ->> 'name'))
             and id is distinct from tid) then
    perform _fail('TOWER_EXISTS', 'This society already has a tower with that name.');
  end if;
  if p ->> 'lat' is not null or p ->> 'lng' is not null then
    begin
      pt := _point((p ->> 'lat')::float8, (p ->> 'lng')::float8);
    exception when others then
      pt := null;
    end;
    if pt is null then
      perform _fail('BAD_POINT', 'Put the tower on the map, or leave it off.');
    end if;
    if not st_dwithin(s.area, pt, 50) then
      perform _fail('TOWER_FAR', 'A tower must be inside the society.');
    end if;
  end if;
  if tid is null then
    insert into society_towers (society_id, name, location) values (s.id, btrim(p ->> 'name'), pt);
  else
    update society_towers set name = btrim(p ->> 'name'), location = pt where id = tid and society_id = s.id;
    if not found then
      perform _fail('NOT_FOUND', 'That tower is gone.');
    end if;
  end if;
  return _society_ops_json(s.id);
end $$;

-- Ops: deletes a tower (addresses that named it keep their text). Returns its society.
create or replace function public.ops_delete_tower(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _ops();
  delete from society_towers where id = p_id returning society_id into sid;
  if sid is null then
    perform _fail('NOT_FOUND', 'That tower is gone.');
  end if;
  return _society_ops_json(sid);
end $$;

-- Ops: suggests societies from saved addresses. Addresses with the same society name (lower case, no punctuation)
-- are clustered on the map (pins within about 300 m of each other, at least society_suggest_min of them); a cluster
-- from society_suggest_min (3) or more different shoppers becomes a 'suggested' society from 'orders', its area the
-- pins' hull widened by 40 m (at most 0.5 km²), named as most of them spell it. A cluster over any society already
-- there, whatever its status (so rejected ones stay rejected and a re-run adds nothing), is skipped. Returns how many
-- were made.
-- shortcut: the 300 m is in degrees (0.0027, right for Pune's latitude); project to metres if this runs far from it.
create or replace function public.ops_society_suggest() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare
  least_n int := coalesce((_cfg('society_suggest_min') #>> '{}')::int, 3);
  c record;
  n int := 0;
begin
  perform _ops();
  for c in
    with pins as (
      select _society_key(a.society) as key, btrim(a.society) as name, a.user_id, a.location,
             st_clusterdbscan(a.location::geometry, eps := 0.0027, minpoints := least_n)
               over (partition by _society_key(a.society)) as cid
      from addresses a
      where _society_key(a.society) is not null
    )
    select mode() within group (order by name) as name,
           st_buffer(st_convexhull(st_collect(location::geometry))::geography, 40) as area, count(*) as pins
    from pins where cid is not null
    group by key, cid
    having count(distinct user_id) >= least_n
    order by count(*) desc
  loop
    continue when st_area(c.area) > 500000
               or exists (select 1 from societies s where st_intersects(s.area, c.area));
    insert into societies (name, area, status, source) values (left(c.name, 120), c.area, 'suggested', 'orders');
    n := n + 1;
  end loop;
  return n;
end $$;

-- Ops: imports societies once from OpenStreetMap. p is a GeoJSON FeatureCollection whose features have properties
-- osm_id and name and a Polygon or MultiPolygon (its largest part is kept). Each becomes a 'suggested' society from
-- 'osm'; a known osm_id, a missing name, a bad shape, an area over 0.5 km² (a whole neighbourhood, not a society) or
-- one overlapping an approved society is skipped. Returns {added, skipped}.
create or replace function public.ops_import_societies(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  f jsonb;
  shape geography;
  added int := 0;
  skipped int := 0;
begin
  perform _ops();
  if jsonb_typeof(p -> 'features') is distinct from 'array' then
    perform _fail('BAD_FILE', 'That isn''t a GeoJSON FeatureCollection.');
  end if;
  for f in select x from jsonb_array_elements(p -> 'features') x loop
    shape := case when f #>> '{geometry,type}' in ('Polygon', 'MultiPolygon') then _geo_polygon(f -> 'geometry') end;
    if shape is null or coalesce(btrim(f #>> '{properties,osm_id}'), '') = ''
       or coalesce(btrim(f #>> '{properties,name}'), '') = '' or st_area(shape) > 500000
       or exists (select 1 from societies s where s.status = 'approved' and st_intersects(s.area, shape)) then
      skipped := skipped + 1;
      continue;
    end if;
    insert into societies (name, area, status, source, osm_id)
    values (left(btrim(f #>> '{properties,name}'), 120), shape, 'suggested', 'osm', btrim(f #>> '{properties,osm_id}'))
    on conflict (osm_id) do nothing;
    if found then
      added := added + 1;
    else
      skipped := skipped + 1;
    end if;
  end loop;
  return jsonb_build_object('added', added, 'skipped', skipped);
end $$;

-- 20261125000175_geo_checkout.sql (every key kept), plus the rider fences (metres: arrive_store_m 20 to 300, gate_m
-- 10 to 200, wrong_spot_m 50 to 1000, left_zone_m 200 to 10000) and society_suggest_min (2 to 50 pins).
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  other date;
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key = 'pay_breaker' then
    perform _fail('NOT_ALLOWED', 'Use the online payment switch.');
  end if;
  if p_key in ('pay_breaker_s', 'pay_breaker_min_shoppers', 'order_rate_per_min', 'order_rate_per_hour',
               'quote_rate_per_min', 'drop_rate_per_min')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pay_breaker_s' then 30 else 1 end
                                           and case p_key when 'pay_breaker_s' then 1800 when 'order_rate_per_hour' then 500
                                                          when 'pay_breaker_min_shoppers' then 100 else 300 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: switch-off time 30 to 1800 seconds, shoppers 1 to 100, orders 1 '
                                 'to 300 a minute (1 to 500 an hour), quotes and sale checks 1 to 300 a minute.');
  end if;
  if p_key in ('search_hints', 'popular_searches') and not (
       jsonb_typeof(p_value) = 'array'
       and jsonb_array_length(p_value) between 1 and 20
       and not exists (select 1 from jsonb_array_elements(p_value) w
                       where jsonb_typeof(w) <> 'string' or length(btrim(w #>> '{}')) not between 1 and 30)) then
    perform _fail('BAD_WORDS', 'Use 1 to 20 words or short phrases, each up to 30 letters.');
  end if;
  if p_key = 'surge_enabled' and jsonb_typeof(p_value) <> 'boolean' then
    perform _fail('BAD_SETTING', 'Use true or false.');
  end if;
  if p_key = 'surge_fee' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SURGE_FEE', 'The surge fee is in paise: a whole number from 0 to 10000 (₹0 to ₹100).');
  end if;
  if p_key in ('cash_limit', 'cash_limit_new', 'cash_new_rider_deliveries') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number (limits are in paise: 50000 = ₹500).');
  end if;
  if p_key = 'rider_cycle_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 5 and 120
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 5 to 120.');
  end if;
  if p_key in ('batch_max_orders', 'restock_cover_days', 'substitute_wait_s') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'substitute_wait_s' then 30 else 1 end
                                           and case p_key when 'batch_max_orders' then 5 when 'restock_cover_days' then 60
                                                          else 900 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: orders per trip 1 to 5 (1 turns batching off), cover days 1 to 60, '
                                 'substitute wait 30 to 900 seconds.');
  end if;
  if p_key in ('batch_max_drop_km', 'batch_kmph') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between case p_key when 'batch_kmph' then 5 else 0.1 end
                                           and case p_key when 'batch_kmph' then 60 else 10 end) then
    perform _fail('BAD_SETTING', 'Use a number: drop distance 0.1 to 10 km, speed 5 to 60 km/h.');
  end if;
  if p_key in ('rider_silent_s', 'near_push_m') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rider_silent_s' then 120 else 100 end
                                           and case p_key when 'rider_silent_s' then 900 else 3000 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: silent rider 120 to 900 seconds, near distance 100 to 3000 metres.');
  end if;
  if p_key = 'bag_hold_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 30
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 0 (off) to 30.');
  end if;
  if p_key in ('arrive_drop_m', 'rider_min_battery', 'pick_item_s', 'low_stock_alert_at') and not (
       jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pick_item_s' then 10 else 0 end
                                           and case p_key when 'arrive_drop_m' then 300 when 'pick_item_s' then 600
                                                          else 50 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: arrive distance 0 (off) to 300 metres, battery 0 (off) to 50%, '
                                 'pick time 10 to 600 seconds a piece, low stock 0 to 50 pieces.');
  end if;
  if p_key in ('rider_offline_battery', 'rider_online_battery') then
    if not (jsonb_typeof(p_value) = 'number'
            and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
            and (p_value #>> '{}')::numeric between 0 and case p_key when 'rider_offline_battery' then 50 else 100 end) then
      perform _fail('BAD_SETTING', 'Use a whole number: offline at 0 (off) to 50%, back online at 0 to 100%.');
    end if;
    if (case p_key when 'rider_offline_battery' then (p_value #>> '{}')::int > coalesce(_cfg('rider_online_battery')::int, 20)
                   else (p_value #>> '{}')::int < coalesce(_cfg('rider_offline_battery')::int, 12) end) then
      perform _fail('BAD_SETTING', 'The battery to go back online must be at least the one that takes a rider offline.');
    end if;
  end if;
  if p_key in ('rejection_limit', 'rejection_fee') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and case p_key when 'rejection_limit' then 50 else 100000 end
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number: skips 0 to 50, fee in paise 0 to 100000 (1000 = ₹10).');
  end if;
  if p_key = 'store_theme' and p_value not in ('"diwali"'::jsonb, '"default"'::jsonb) then
    perform _fail('BAD_SETTING', 'Use "diwali" or "default".');
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') then
    p_value := coalesce(p_value, 'null'); -- clearing a date arrives as SQL null: store it as "no date"
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') and jsonb_typeof(p_value) <> 'null' then
    if jsonb_typeof(p_value) <> 'string' or (p_value #>> '{}') !~ '^\d{4}-\d{2}-\d{2}$' then
      perform _fail('BAD_DATE', 'Use a date like "2026-10-20", or null for no date.');
    end if;
    begin
      perform (p_value #>> '{}')::date;
    exception when others then
      perform _fail('BAD_DATE', 'That date doesn''t exist.');
    end;
    select (value #>> '{}')::date into other from app_config
    where key = case p_key when 'store_theme_from' then 'store_theme_to' else 'store_theme_from' end;
    if other is not null and (case p_key when 'store_theme_from' then (p_value #>> '{}')::date > other
                                          else (p_value #>> '{}')::date < other end) then
      perform _fail('BAD_DATE', 'The end date can''t be before the start date.');
    end if;
  end if;
  -- Geofence (migration 174).
  if p_key in ('rain_ring_min', 'night_ring_min', 'peak_ring_min', 'rain_eta_add', 'rain_fee', 'peak_shrink_pressure')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rain_eta_add' then 0 when 'rain_fee' then 0
                                                          when 'peak_shrink_pressure' then 1 else 5 end
                                           and case p_key when 'rain_eta_add' then 60 when 'rain_fee' then 20000
                                                          when 'peak_shrink_pressure' then 50 else 30 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: rings 5 to 30 minutes, rain time 0 to 60 minutes, rain fee 0 to '
                                 '20000 paise (₹200), busy level 1 to 50.');
  end if;
  if p_key in ('night_from', 'night_to') and not (jsonb_typeof(p_value) = 'string'
       and (p_value #>> '{}') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') then
    perform _fail('BAD_SETTING', 'Use a time like "23:00".');
  end if;
  -- Rider fences (migrations 180 to 182) and society suggestions (177).
  if p_key in ('arrive_store_m', 'gate_m', 'wrong_spot_m', 'left_zone_m', 'society_suggest_min')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'arrive_store_m' then 20 when 'gate_m' then 10
                                                          when 'wrong_spot_m' then 50 when 'left_zone_m' then 200 else 2 end
                                           and case p_key when 'arrive_store_m' then 300 when 'gate_m' then 200
                                                          when 'wrong_spot_m' then 1000 when 'left_zone_m' then 10000
                                                          else 50 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: at the store 20 to 300 m, at the gate 10 to 200 m, wrong spot 50 '
                                 'to 1000 m, left the zone 200 to 10000 m, society suggestion 2 to 50 addresses.');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
