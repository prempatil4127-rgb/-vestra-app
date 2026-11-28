-- Confirm location: searching societies by name, and a daily cap on Mapbox geocoding (address search).
-- society_search: up to 8 approved societies whose name or an alias holds the words typed (or is close to them):
-- those holding the words first, then nearest first when the app sends where the map is, then the closest spelling.
-- map_quota_take takes 'geocode' too, capped overall (mapbox_daily_geocode, 3000) and per person
-- (mapbox_user_daily_geocode, 200), like directions. ops_map_usage counts geocode. ops_set_config (copied from 185,
-- every key kept) checks the two new caps.

insert into app_config (key, value, is_public) values
  ('mapbox_daily_geocode', '3000', false),
  ('mapbox_user_daily_geocode', '200', false)
on conflict (key) do nothing;

alter table public.map_usage drop constraint if exists map_usage_kind_check;
alter table public.map_usage add constraint map_usage_kind_check check (kind in ('directions', 'isochrone', 'geocode'));
alter table public.map_usage_user drop constraint if exists map_usage_user_kind_check;
alter table public.map_usage_user add constraint map_usage_user_kind_check
  check (kind in ('directions', 'isochrone', 'geocode'));

-- Approved societies matching p_q: [{id, name, lat, lng (centre)}], at most 8. A name or alias holding the words always
-- ranks above a close spelling, however near the close spelling is.
-- shortcut: scores every approved society (about 1600 from OpenStreetMap); add a trigram index on the name key if
-- that grows past tens of thousands.
create or replace function public.society_search(p_q text, p_lat float8 default null, p_lng float8 default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare
  q text := _society_key(left(p_q, 60));
  pt geography;
begin
  perform _uid();
  if q is null or char_length(q) < 2 then
    return '[]';
  end if;
  if p_lat is not null and p_lng is not null then
    begin
      pt := _point(p_lat, p_lng);
    exception when others then
      pt := null;
    end;
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'lat', round(_lat(t.c)::numeric, 6),
                                                 'lng', round(_lng(t.c)::numeric, 6))
                              order by t.rn), '[]')
    from (
      select s.id, s.name, st_centroid(s.area::geometry)::geography as c,
             row_number() over (order by m.hit desc, case when pt is not null then st_distance(s.area, pt) end nulls last,
                                         m.sim desc, s.name) as rn
      from societies s
      cross join lateral (
        select k.name_key, (strpos(k.name_key, q) > 0 or exists (select 1 from unnest(s.aliases) x where strpos(_society_key(x), q) > 0)) as hit,
               greatest(similarity(k.name_key, q), coalesce((select max(similarity(_society_key(x), q)) from unnest(s.aliases) x), 0)) as sim
        from (select _society_key(s.name) as name_key) k) m
      where s.status = 'approved' and (m.hit or m.sim > 0.3)
      order by rn
      limit 8) t);
end $$;

-- 20261127000185_map_quota.sql, plus 'geocode' (a per-person cap like directions).
-- Any signed-in user, before a Mapbox call: true when it may go ahead (and is counted), false over the person's own
-- cap (directions, geocode) or today's overall cap.
create or replace function public.map_quota_take(p_kind text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  cap int;
  mine int;
  n int;
begin
  if p_kind is null or p_kind not in ('directions', 'isochrone', 'geocode') then
    perform _fail('BAD_KIND', 'Use directions, isochrone or geocode.');
  end if;
  if p_kind in ('directions', 'geocode') then
    mine := coalesce((_cfg('mapbox_user_daily_' || p_kind) #>> '{}')::int, case p_kind when 'directions' then 300 else 200 end);
    insert into map_usage_user as u (day, user_id, kind, calls)
    select _ist_day(), uid, p_kind, 1 where mine > 0
    on conflict (day, user_id, kind) do update set calls = u.calls + 1 where u.calls < mine
    returning calls into n;
    if n is null then
      return false;
    end if;
  end if;
  cap := coalesce((_cfg('mapbox_daily_' || p_kind) #>> '{}')::int,
                  case p_kind when 'directions' then 3000 when 'geocode' then 3000 else 100 end);
  n := null;
  insert into map_usage as m (day, kind, calls)
  select _ist_day(), p_kind, 1 where cap > 0
  on conflict (day, kind) do update set calls = m.calls + 1 where m.calls < cap
  returning calls into n;
  if n is null and p_kind in ('directions', 'geocode') then
    -- Refused overall: this call doesn't count against the person either.
    update map_usage_user set calls = calls - 1 where day = _ist_day() and user_id = uid and kind = p_kind;
  end if;
  return n is not null;
end $$;

-- 20261127000185_map_quota.sql, plus geocode.
-- Ops: the last 7 days (IST) of calls, newest first: [{day: 'yyyy-MM-dd', directions, isochrone, geocode}]. The caps
-- are in ops_config.
create or replace function public.ops_map_usage() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select jsonb_agg(jsonb_build_object(
            'day', to_char(d, 'YYYY-MM-DD'),
            'directions', coalesce((select calls from map_usage where day = d::date and kind = 'directions'), 0),
            'isochrone', coalesce((select calls from map_usage where day = d::date and kind = 'isochrone'), 0),
            'geocode', coalesce((select calls from map_usage where day = d::date and kind = 'geocode'), 0))
            order by d desc)
          from generate_series(_ist_day() - 6, _ist_day(), interval '1 day') d);
end $$;

-- 20261127000185_map_quota.sql (every key kept), plus the geocode caps (mapbox_daily_geocode and
-- mapbox_user_daily_geocode: whole numbers 0 to 1000000, 0 stops those calls).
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
  if p_key in ('mapbox_daily_directions', 'mapbox_daily_isochrone', 'mapbox_user_daily_directions',
               'mapbox_daily_geocode', 'mapbox_user_daily_geocode') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between 0 and 1000000) then
    perform _fail('BAD_SETTING', 'Use a whole number of calls a day, from 0 (none) to 1000000.');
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
