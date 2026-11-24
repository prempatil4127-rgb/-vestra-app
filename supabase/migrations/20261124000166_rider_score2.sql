-- Smarter rider score: route history and battery.
-- _rider_score weights are now distance 35%, idle 20%, acceptance 15%, rating 15%, route history 10%, battery 5%.
-- Route history: the rider's average pickup-to-delivered time at the order's store over 30 days against the store's
-- average (all riders; _store_trip_avg_s, worked out once per dispatch, not per rider): as fast as the store scores half, full when 50% quicker, none when 50% slower. Smoothed as if
-- they had 3 more trips at the store average; no trips (or no store data) is neutral (half).
-- Battery: the latest reported level (rider_ping p_battery, migration 165) as a share; unknown is neutral (half).
-- Hard rule in _dispatch: a rider whose reported battery is under rider_min_battery (15 by default; 0 turns it off) is
-- not offered new orders, in either pass. Unknown battery never excludes. Every other filter and priority, the
-- batching pass and rescued_from are unchanged (this is 152's _dispatch plus that line in each pass and the store
-- average). The same riders don't count as free in _free_riders or _store_load either (no longer "online" there), so
-- a store whose only riders are on low battery pauses, and the busy ETA and surge see the shortage.

-- The store's trip times over 30 days without reading every delivery.
create index if not exists deliveries_done_idx on public.deliveries (done_at) where status = 'delivered';

-- The store's average pickup-to-delivered seconds over 30 days, or null with no trips.
create or replace function public._store_trip_avg_s(p_store uuid) returns float8
language sql stable security definer set search_path = public, extensions as $$
  select avg(extract(epoch from d.done_at - d.picked_at))::float8
  from deliveries d join orders o on o.id = d.order_id
  where d.status = 'delivered' and d.picked_at is not null and d.done_at > now() - interval '30 days'
    and o.store_id = p_store
$$;

drop function if exists public._rider_score(uuid, extensions.geography);

-- 0 to 1, higher is offered first. Fixed weights; the scales below are where each part reaches its full share.
-- p_store and p_store_avg_s: the order's store and its _store_trip_avg_s, for route history.
create or replace function public._rider_score(p_rider uuid, p_anchor extensions.geography, p_store uuid,
                                               p_store_avg_s float8) returns float8
language sql stable security definer set search_path = public, extensions as $$
  select
    -- Distance: full marks at the store, none from 2 km out. Unknown location counts as at the store (as before).
    0.35 * (1 - least(st_distance(coalesce(rp.last_location, p_anchor), p_anchor) / 2000, 1))
    -- Idle: since their last offer, last finished delivery or going online, whichever is latest; full at 20 minutes.
    + 0.20 * least(coalesce(extract(epoch from now() - greatest(
               (select max(e.at) from order_events e where e.kind = 'rider_offered' and e.data ->> 'rider_id' = p_rider::text),
               (select max(d.done_at) from deliveries d where d.rider_id = p_rider and d.status = 'delivered'),
               (select max(s.started_at) from rider_sessions s where s.rider_id = p_rider and s.ended_at is null))),
             1200) / 1200, 1)
    -- Acceptance over 7 days of offers, as if they had accepted 3 more (no offers yet: 1).
    + 0.15 * (greatest(a.offered - a.passed, 0) + 3) / (a.offered + 3)
    -- Rating, as if they had two more 5-star ratings (none yet: 5 stars), 1 star = 0, 5 stars = 1.
    + 0.15 * ((coalesce(g.total, 0) + 10)::float8 / (g.n + 2) - 1) / 4
    -- Route history: 0.5 at the store average, +-0.5 for each 50% faster or slower; none on either side: 0.5.
    -- (greatest/least skip nulls, so the null case is settled inside them.)
    + 0.10 * least(greatest(0.5 + coalesce((p_store_avg_s - (coalesce(h.total_s, 0) + 3 * p_store_avg_s) / (h.n + 3))
                                           / nullif(p_store_avg_s, 0), 0), 0), 1)
    -- Battery: the reported level as a share; unknown: half.
    + 0.05 * coalesce(rp.battery / 100.0, 0.5)
  from rider_profiles rp
  cross join lateral (select count(*) filter (where e.kind = 'rider_offered')::float8 as offered,
                             count(*) filter (where e.kind = 'rider_passed')::float8 as passed
                      from order_events e
                      where e.data ->> 'rider_id' = p_rider::text and e.kind in ('rider_offered', 'rider_passed')
                        and e.at > now() - interval '7 days') a
  cross join lateral (select sum(rating) as total, count(*) as n from rider_ratings where rider_id = p_rider) g
  cross join lateral (select sum(extract(epoch from d.done_at - d.picked_at))::float8 as total_s, count(*) as n
                      from deliveries d join orders o on o.id = d.order_id
                      where d.rider_id = p_rider and d.status = 'delivered' and d.picked_at is not null
                        and d.done_at > now() - interval '30 days' and o.store_id = p_store) h
  where rp.user_id = p_rider
$$;

-- The score against the rider's home store (for reports and tests; _dispatch passes the order's store).
create or replace function public._rider_score(p_rider uuid, p_anchor extensions.geography) returns float8
language sql stable security definer set search_path = public, extensions as $$
  select _rider_score(p_rider, p_anchor, rp.home_store_id, _store_trip_avg_s(rp.home_store_id))
  from rider_profiles rp where rp.user_id = p_rider
$$;

-- 20261124000152_rider_score.sql, plus the battery rule in both passes (rider_min_battery; unknown never excludes).
create or replace function public._dispatch(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  d deliveries;
  anchor geography;
  pick uuid;
  mate deliveries;
  waived bigint;
  batch boolean := false;
  secs int := coalesce(_cfg('offer_seconds')::int, 20);
  min_batt int := coalesce(_cfg('rider_min_battery')::int, 15);
  avg_s float8;
begin
  select * into o from orders where id = p_order;
  select * into d from deliveries where order_id = p_order for update;
  if d.id is null or d.status not in ('pending', 'offered') then
    return;
  end if;
  if d.combined_with is not null and exists (select 1 from deliveries p where p.order_id = d.combined_with
                                             and p.status in ('pending', 'offered')) then
    return;
  end if;
  if d.mode = 'rider' then
    select x.* into mate from deliveries x join orders xo on xo.id = x.order_id
    where x.order_id <> o.id and x.mode = 'rider' and x.status = 'assigned'
      and not (x.rider_id = any (d.rescued_from))
      and xo.customer_id = o.customer_id and xo.store_id = o.store_id
      and (xo.address_id = o.address_id
           or (xo.address_snapshot ->> 'lat', xo.address_snapshot ->> 'lng') = (o.address_snapshot ->> 'lat', o.address_snapshot ->> 'lng'))
    order by x.assigned_at desc limit 1;
    if mate.id is not null then
      update deliveries set status = 'assigned', rider_id = mate.rider_id, assigned_at = now(), offered_to = null,
                            offer_expires_at = null, combined_with = mate.order_id
      where id = d.id;
      waived := _waive_delivery_fee(o.id, mate.order_id);
      perform _notify(mate.rider_id, 'delivery_offer', 'Added to your trip: ' || o.order_no,
                      format('Same customer, same address as %s. Pick up both bags.',
                             (select order_no from orders where id = mate.order_id)),
                      jsonb_build_object('order_id', o.id));
      perform _notify(o.customer_id, 'rider_assigned', 'Coming together',
                      format('%s comes with your other order, with %s.%s', o.order_no,
                             coalesce((select full_name from profiles where id = mate.rider_id), 'your rider'),
                             case when waived > 0 then format(' No delivery fee for this one: %s off.', _rs(waived)) else '' end),
                      jsonb_build_object('order_id', o.id));
      return;
    end if;
  end if;
  if d.mode = 'drone' then
    select pd.location into anchor from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = p_order;
  else
    select location into anchor from stores where id = o.store_id;
  end if;
  avg_s := _store_trip_avg_s(o.store_id);

  select rp.user_id into pick
  from rider_profiles rp
  where rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and (d.mode = 'drone' or rp.home_store_id = o.store_id)
    and rp.returning_since is null and not _cash_blocked(rp.user_id)
    and (rp.battery is null or rp.battery >= min_batt)
    and not (rp.user_id = any (d.declined_by)) and not (rp.user_id = any (d.rescued_from))
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                    and x.status = 'offered' and x.offer_expires_at > now())
  order by _on_shift(rp.user_id) desc, rp.fleet = 'own' desc, _rider_score(rp.user_id, anchor, o.store_id, avg_s) desc nulls last,
           rp.last_seen_at desc
  limit 1;

  -- Nobody free: a rider still at the store with room on their trip (_batch_fits checks room, distance and time).
  if pick is null and d.mode = 'rider' then
    select rp.user_id into pick
    from rider_profiles rp
    where rp.is_online and rp.kyc_status = 'approved'
      and rp.last_seen_at > now() - interval '2 minutes'
      and rp.home_store_id = o.store_id
      and rp.returning_since is null and not _cash_blocked(rp.user_id)
      and (rp.battery is null or rp.battery >= min_batt)
      and not (rp.user_id = any (d.declined_by)) and not (rp.user_id = any (d.rescued_from))
      and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                      and x.status = 'offered' and x.offer_expires_at > now())
      and _batch_fits(rp.user_id, o.id)
    order by _on_shift(rp.user_id) desc, rp.fleet = 'own' desc, rp.last_seen_at desc
    limit 1;
    batch := pick is not null;
  end if;

  if pick is null then
    -- Nobody free. Clear the decline list so everyone is asked again on the next round.
    update deliveries set status = 'pending', offered_to = null, offer_expires_at = null, declined_by = '{}'
    where id = d.id;
    return;
  end if;
  update deliveries set status = 'offered', offered_to = pick, offer_expires_at = now() + make_interval(secs => secs)
  where id = d.id;
  if batch then
    perform _notify(pick, 'delivery_offer', 'Add to your trip: ' || o.order_no,
                    format('Same store, drop near your other order. Accept within %s seconds.', secs),
                    jsonb_build_object('order_id', o.id, 'batch', true));
  else
    perform _notify(pick, 'delivery_offer', 'New order ' || o.order_no,
                    format('Accept within %s seconds.', secs), jsonb_build_object('order_id', o.id));
  end if;
end $$;

-- A reported battery under rider_min_battery (unknown: false).
create or replace function public._battery_low(p_battery int) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(p_battery < coalesce(_cfg('rider_min_battery')::int, 15), false)
$$;

-- 20261017000032_rider_cash.sql, plus riders on low battery not counted as free.
create or replace function public._free_riders(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from rider_profiles rp
  where rp.home_store_id = p_store and rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes' and rp.returning_since is null
    and not _cash_blocked(rp.user_id) and not _battery_low(rp.battery)
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id
                    and x.status = 'offered' and x.offer_expires_at > now())
$$;

-- 20261017000032_rider_cash.sql, plus riders on low battery counted as neither free nor online.
create or replace function public._store_load(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with r as (
    select rp.user_id,
           exists (select 1 from deliveries d where d.rider_id = rp.user_id
                   and d.status in ('assigned', 'picked_up', 'arrived')) as busy,
           exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') as sos,
           rp.returning_since is not null or _cash_blocked(rp.user_id) as going_back,
           _battery_low(rp.battery) as low_battery
    from rider_profiles rp
    where rp.home_store_id = p_store and rp.kyc_status = 'approved'
      and rp.is_online and rp.last_seen_at > now() - interval '2 minutes'
  ), n as (
    select (select count(*) from deliveries d join orders o on o.id = d.order_id
            where o.store_id = p_store and d.mode = 'rider' and d.status in ('pending', 'offered')
              and o.status in ('confirmed', 'picking', 'packed'))::int as waiting,
           (select count(*) from r where not busy and not sos and not going_back and not low_battery)::int as free,
           (select count(*) from r where not sos and not low_battery)::int as online
  )
  select jsonb_build_object('waiting', waiting, 'free_riders', free, 'online_riders', online,
                            'load_factor', round(waiting::numeric / greatest(free, 1), 2))
  from n
$$;

select public._apply_grants();
