-- Rider busy map and busy alerts.
-- rider_demand_heat(): for an approved rider, their home store's rider orders of the last 60 minutes, counted per
-- geohash cell of precision 6 (about 1.2 x 0.6 km). Only the cell and its centre leave the database, never an
-- address. Plus the store's busy level, measured as surge and the busy ETA do (orders waiting for a rider against
-- free riders; busy when pressure > 0).
-- Busy alert: once a minute (store_load_check), a store within its hours that is busy tells its approved riders who
-- are offline: notification kind 'store_busy', "Busy at <store>: come online", data {store_id}; at most once per
-- rider per 2 hours. A failure there never stops the load check.

create or replace function public.rider_demand_heat() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  s stores;
  w int;
  f int;
begin
  select * into rp from rider_profiles where user_id = uid;
  if rp.user_id is null or rp.kyc_status <> 'approved' then
    perform _fail('KYC_PENDING', 'The busy map opens once your documents are approved.');
  end if;
  select * into s from stores where id = rp.home_store_id;
  if s.id is null then
    perform _fail('NO_HOME_STORE', 'Ask your store lead to add you to a store.');
  end if;
  w := _waiting_for_rider(s.id);
  f := _free_riders(s.id);
  return jsonb_build_object(
    'store', jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name, 'lat', _lat(s.location), 'lng', _lng(s.location)),
    'precision', 6, 'minutes', 60,
    'cells', (select coalesce(jsonb_agg(jsonb_build_object('gh', gh, 'lat', st_y(c), 'lng', st_x(c), 'orders', n)
                                        order by n desc, gh), '[]')
              from (select gh, count(*)::int as n, st_pointfromgeohash(gh) as c
                    from (select st_geohash(st_setsrid(st_makepoint((o.address_snapshot ->> 'lng')::float8,
                                                                    (o.address_snapshot ->> 'lat')::float8), 4326), 6) as gh
                          from orders o
                          where o.store_id = s.id and o.delivery_mode = 'rider' and o.status <> 'cancelled'
                            and o.placed_at > now() - interval '60 minutes' and o.address_snapshot ? 'lat') o
                    group by gh) t),
    'busy', jsonb_build_object('waiting', w, 'free_riders', f, 'pressure', greatest(w - f, 0), 'busy', w > f));
end $$;

-- Tells offline riders of busy stores to come online. Returns how many were told.
create or replace function public._store_busy_alerts() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare s record; n int := 0; k int;
begin
  for s in select id, name from stores
           where is_active and coalesce(_store_hours_open(id), false) and _waiting_for_rider(id) > _free_riders(id) loop
    insert into notifications (user_id, kind, title, body, data)
    select rp.user_id, 'store_busy', 'Busy at ' || s.name || ': come online',
           'Orders are waiting for a rider. Go online to pick them up.', jsonb_build_object('store_id', s.id)
    from rider_profiles rp
    where rp.home_store_id = s.id and rp.kyc_status = 'approved' and not rp.is_online
      and not exists (select 1 from notifications x where x.user_id = rp.user_id and x.kind = 'store_busy'
                      and x.created_at > now() - interval '2 hours');
    get diagnostics k = row_count;
    n := n + k;
  end loop;
  return n;
end $$;

-- 20261019000046_store_settings.sql, plus the busy alerts at the end (guarded).
create or replace function public.store_load_check() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  s stores;
  l jsonb;
  f numeric;
  high boolean;
  low boolean;
  reason text;
  above numeric := coalesce(_cfg('load_pause_above')::numeric, 1.5);
  below numeric := coalesce(_cfg('load_resume_below')::numeric, 1.2);
  hold interval := make_interval(secs => coalesce(_cfg('load_hold_seconds')::int, 120));
  no_riders boolean := coalesce(_cfg('load_pause_no_riders')::boolean, true);
  paused int := 0;
  reopened int := 0;
begin
  for s in select * from stores where is_active for update loop
    continue when s.pause_reason = 'manual';  -- stays paused until the store manager resumes
    l := _store_load(s.id);
    f := (l ->> 'load_factor')::numeric;
    reason := case when (l ->> 'online_riders')::int = 0 then case when no_riders then 'no_riders' end
                   when f >= above then 'load' end;
    high := reason is not null;
    low := (l ->> 'online_riders')::int > 0 and f <= below;

    -- Outside opening hours, or with auto pause off, a store is never paused.
    if not coalesce(_store_hours_open(s.id), false) or not s.auto_pause then
      update stores set paused_at = null, pause_reason = null, load_high_since = null, load_low_since = null
      where id = s.id;
      continue;
    end if;

    update stores set load_high_since = case when high then coalesce(load_high_since, now()) end,
                      load_low_since = case when low then coalesce(load_low_since, now()) end
    where id = s.id returning * into s;

    if s.paused_at is null and high and s.load_high_since <= now() - hold then
      update stores set paused_at = now(), pause_reason = reason where id = s.id;
      insert into store_load_events (store_id, kind, reason, load_factor, waiting, free_riders, online_riders)
      values (s.id, 'paused', reason, f, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
      perform _notify_store_leads(s.id, 'store_paused', s.code || ' paused for new orders',
        case reason when 'no_riders' then 'No rider is online at the store.'
             else format('%s orders are waiting for %s free riders.', l ->> 'waiting', l ->> 'free_riders') end
        || ' It reopens by itself once riders free up.', jsonb_build_object('store_id', s.id));
      paused := paused + 1;
    elsif s.paused_at is not null and low and s.load_low_since <= now() - hold then
      update stores set paused_at = null, pause_reason = null where id = s.id;
      insert into store_load_events (store_id, kind, load_factor, waiting, free_riders, online_riders)
      values (s.id, 'reopened', f, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
      perform _notify_store_leads(s.id, 'store_reopened', s.code || ' is taking orders again',
        format('Rider load is back to %s.', f), jsonb_build_object('store_id', s.id));
      reopened := reopened + 1;
    end if;
  end loop;
  begin
    perform _store_busy_alerts();
  exception when others then
    raise warning 'store busy alerts failed: %', sqlerrm;
  end;
  return jsonb_build_object('paused', paused, 'reopened', reopened);
end $$;

select public._apply_grants();
