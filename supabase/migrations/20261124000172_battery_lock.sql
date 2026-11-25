-- Battery lock. At rider_offline_battery (12% by default; 0 turns it off) a rider goes offline by themselves and can't
-- take an order or go online again until the phone is charged to rider_online_battery (20% by default). "Offline" only:
-- they stay signed in.
-- rider_ping: a known battery at or under the line sets rider_profiles.battery_locked_at, once, while online, and tells
-- the rider (kind 'battery_offline', data {after_trip}). With no order in hand they go offline at once (_rider_offline:
-- is_online off, which closes the session, and any open offer goes straight to the next rider without counting as a
-- pass). Mid-trip they stay online until the trip is done (checked on every ping), with no new offers or trip
-- additions meanwhile. A ping at rider_online_battery or more clears the lock.
-- rider_set_online takes an optional p_battery (old apps don't send it). Going online is refused with BATTERY_LOW when
-- locked and the battery is unknown or under rider_online_battery, or when a known battery is at or under
-- rider_offline_battery; at rider_online_battery or more the lock is cleared.
-- Locked riders are left out of _dispatch (every pass), _free_riders and _store_load, like _battery_low; an unknown
-- battery without a lock never blocks. rider_jobs: battery_locked and online_battery, so the app can explain.

insert into app_config (key, value, is_public) values
  ('rider_offline_battery', '12', false), ('rider_online_battery', '20', false)
on conflict (key) do nothing;

alter table public.rider_profiles add column if not exists battery_locked_at timestamptz;

-- Low battery or locked: no new orders.
create or replace function public._battery_out(p_battery int, p_locked timestamptz) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select p_locked is not null or _battery_low(p_battery)
$$;

-- Takes a rider offline (the session closes with is_online) and hands their open offer to the next rider. The caller
-- makes sure they hold no order.
create or replace function public._rider_offline(p_rider uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare r record;
begin
  update rider_profiles set is_online = false where user_id = p_rider;
  for r in update deliveries set status = 'pending', offered_to = null, offer_expires_at = null
           where offered_to = p_rider and status = 'offered' returning order_id loop
    perform _dispatch(r.order_id);
  end loop;
end $$;

-- 20261124000165_auto_arrive.sql, plus the battery lock.
create or replace function public.rider_ping(p_lat float8, p_lng float8, p_battery int default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  pt geography := _point(p_lat, p_lng);
  near_m float8 := coalesce(_cfg('near_push_m')::float8, 500);
  drop_m float8 := coalesce(_cfg('arrive_drop_m')::float8, 75);
  min_batt int := coalesce(_cfg('rider_min_battery')::int, 15);
  tap_m int := coalesce(_cfg('arrival_radius_m')::int, 0);
  off_at int := coalesce(_cfg('rider_offline_battery')::int, 12);
  on_at int := coalesce(_cfg('rider_online_battery')::int, 20);
  busy boolean;
  locked_now boolean := false;
  nx record;
  batt int := case when p_battery between 0 and 100 then p_battery end;
  r record;
begin
  update rider_profiles set last_location = pt, last_seen_at = now(), battery = batt,
                            battery_low_at = case when batt >= min_batt then null else battery_low_at end,
                            battery_locked_at = case when batt >= on_at then null else battery_locked_at end
  where user_id = uid;
  busy := exists (select 1 from deliveries where rider_id = uid and status in ('assigned', 'picked_up', 'arrived'));
  -- Battery lock, once (the row lock and "is null" stop two pings both setting it), only while online.
  if off_at > 0 and batt <= off_at then
    -- battery_low_at too: the lock's notice replaces the 15% one.
    update rider_profiles set battery_locked_at = now(), battery_low_at = coalesce(battery_low_at, now())
    where user_id = uid and is_online and battery_locked_at is null;
    locked_now := found;
    if locked_now and busy then
      perform _notify(uid, 'battery_offline', format('Battery at %s%%: offline after this trip', batt),
                      format('Finish the orders you have. No new orders until you charge to %s%%.', on_at),
                      jsonb_build_object('after_trip', true));
    elsif locked_now then
      perform _notify(uid, 'battery_offline', format('Battery at %s%%: you''re offline', batt),
                      format('Charge to %s%% to go online.', on_at), jsonb_build_object('after_trip', false));
    end if;
  end if;
  -- Locked with no order in hand (now, or once the trip is done): offline.
  if not busy and exists (select 1 from rider_profiles where user_id = uid and is_online and battery_locked_at is not null) then
    perform _rider_offline(uid);
  end if;
  -- Once per drop under the threshold (the row lock and "is null" stop two pings both sending it).
  if batt < min_batt then
    update rider_profiles set battery_low_at = now() where user_id = uid and is_online and battery_low_at is null;
    if found then
      perform _notify(uid, 'low_battery', format('Charge your phone: new orders paused under %s%%', min_batt),
                      'Plug in to get new orders again. The orders you have stay with you.', '{}'::jsonb);
    end if;
  end if;
  -- A free rider's ping also offers them any order at their store still waiting for a rider.
  if not exists (select 1 from deliveries where (rider_id = uid and status in ('assigned', 'picked_up', 'arrived'))
                    or (offered_to = uid and status = 'offered' and offer_expires_at > now()))
     and exists (select 1 from rider_profiles where user_id = uid and is_online) then
    perform _redispatch((select home_store_id from rider_profiles where user_id = uid));
  end if;
  for r in update deliveries d set silent_alert_at = null from orders o
           where o.id = d.order_id and d.rider_id = uid and d.silent_alert_at is not null
           returning d.order_id, o.customer_id loop
    perform _live(array[r.customer_id], 'delivery', r.order_id);
  end loop;
  -- Once per delivery (the row lock and "is null" stop two pings both sending it).
  for r in update deliveries d set near_notified_at = now() from orders o
           where o.id = d.order_id and d.rider_id = uid and d.status = 'picked_up' and d.mode = 'rider'
             and d.near_notified_at is null and o.address_snapshot ? 'lat'
             and st_distance(pt, _point((o.address_snapshot ->> 'lat')::float8,
                                        (o.address_snapshot ->> 'lng')::float8)) <= near_m
           returning d.order_id, d.rider_id, d.combined_with, o.customer_id, o.order_no loop
    if _rides_along(r.combined_with, r.rider_id) then
      continue;
    end if;
    perform _notify(r.customer_id, 'rider_near', 'Your rider is almost there',
                    format('%s is a few minutes away. Keep your phone close.', r.order_no),
                    jsonb_build_object('order_id', r.order_id));
    perform _live(array[r.customer_id], 'rider_near', r.order_id);
  end loop;
  -- Auto arrived: the trip's next drop, after 3 pings in a row inside its circle.
  if drop_m > 0 then
    select d.id, d.drop_pings, st_distance(pt, _point((o.address_snapshot ->> 'lat')::float8,
                                                      (o.address_snapshot ->> 'lng')::float8)) as dist
    into nx
    from deliveries d join orders o on o.id = d.order_id join stores s on s.id = o.store_id
    where d.rider_id = uid and d.status = 'picked_up' and d.mode = 'rider' and o.status = 'out_for_delivery'
      and o.address_snapshot ? 'lat'
      -- Standing at another door of the trip (arrived, maybe a try-on): a drop next door must wait its turn.
      and not exists (select 1 from deliveries x where x.rider_id = uid and x.status = 'arrived')
    order by st_distance(s.location, st_setsrid(st_makepoint((o.address_snapshot ->> 'lng')::float8,
                                                             (o.address_snapshot ->> 'lat')::float8), 4326)::geography),
             d.assigned_at
    limit 1
    for update of d;
    if nx.id is null then
      null;
    elsif nx.dist > drop_m then
      if nx.drop_pings > 0 then
        update deliveries set drop_pings = 0 where id = nx.id;
      end if;
    elsif nx.drop_pings + 1 >= 3 and (tap_m = 0 or nx.dist <= tap_m) then
      perform _rider_arrive(nx.id, p_lat, p_lng);
    else
      update deliveries set drop_pings = least(drop_pings + 1, 3) where id = nx.id;
    end if;
  end if;
  insert into rider_locations (rider_id, order_id, location)
  select uid, d.order_id, pt from deliveries d
  where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')
    and not exists (select 1 from rider_locations l where l.order_id = d.order_id
                    and l.recorded_at > now() - interval '3 seconds');
  return jsonb_build_object('has_offer', exists (select 1 from deliveries where offered_to = uid
                                                 and status = 'offered' and offer_expires_at > now()));
end $$;

drop function if exists public.rider_set_online(boolean, float8, float8);

-- 20261008000004_fulfilment.sql, plus p_battery and the battery lock.
create or replace function public.rider_set_online(p_online boolean, p_lat float8 default null, p_lng float8 default null,
                                                   p_battery int default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  r record;
  batt int := case when p_battery between 0 and 100 then p_battery end;
  off_at int := coalesce(_cfg('rider_offline_battery')::int, 12);
  on_at int := coalesce(_cfg('rider_online_battery')::int, 20);
begin
  select * into rp from rider_profiles where user_id = uid;
  if p_online and coalesce(rp.kyc_status, 'pending') <> 'approved' then
    perform _fail('KYC_PENDING', 'Your documents are still being checked. We''ll tell you when you can start.');
  end if;
  if p_online and ((rp.battery_locked_at is not null and coalesce(batt < on_at, true)) or (off_at > 0 and batt <= off_at)) then
    perform _fail('BATTERY_LOW', format('Charge your phone to %s%% to go online.', on_at)
                                 || case when batt is not null then format(' It''s at %s%%.', batt) else '' end);
  end if;
  if not p_online and exists (select 1 from deliveries where rider_id = uid
                              and status in ('assigned', 'picked_up', 'arrived')) then
    perform _fail('FINISH_ACTIVE', 'Finish your current order before going offline.');
  end if;
  update rider_profiles set is_online = p_online, last_seen_at = now(),
    last_location = case when p_lat is not null and p_lng is not null then _point(p_lat, p_lng) else last_location end,
    battery = coalesce(batt, battery),
    battery_locked_at = case when batt >= on_at then null else battery_locked_at end
  where user_id = uid;
  if p_online then
    perform _redispatch(rp.home_store_id);
  else
    for r in update deliveries set declined_by = array_append(declined_by, uid), status = 'pending',
                                   offered_to = null, offer_expires_at = null
             where offered_to = uid and status = 'offered' returning order_id loop
      perform _dispatch(r.order_id);
    end loop;
  end if;
  return rider_jobs();
end $$;

-- 20261124000166_rider_score2.sql, plus no offers or trip additions for a locked rider.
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
      and not exists (select 1 from rider_profiles lp where lp.user_id = x.rider_id and lp.battery_locked_at is not null)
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
    and (rp.battery is null or rp.battery >= min_batt) and rp.battery_locked_at is null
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
      and (rp.battery is null or rp.battery >= min_batt) and rp.battery_locked_at is null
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

-- 20261124000166_rider_score2.sql, with locked riders not free.
create or replace function public._free_riders(p_store uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from rider_profiles rp
  where rp.home_store_id = p_store and rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes' and rp.returning_since is null
    and not _cash_blocked(rp.user_id) and not _battery_out(rp.battery, rp.battery_locked_at)
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id
                    and x.status = 'offered' and x.offer_expires_at > now())
$$;

-- 20261124000166_rider_score2.sql, with locked riders neither free nor online.
create or replace function public._store_load(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with r as (
    select rp.user_id,
           exists (select 1 from deliveries d where d.rider_id = rp.user_id
                   and d.status in ('assigned', 'picked_up', 'arrived')) as busy,
           exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') as sos,
           rp.returning_since is not null or _cash_blocked(rp.user_id) as going_back,
           _battery_out(rp.battery, rp.battery_locked_at) as low_battery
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

-- 20261124000152_rider_score.sql, plus battery_locked and online_battery.
create or replace function public.rider_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'online', coalesce(rp.is_online, false), 'kyc_status', rp.kyc_status,
    'rating', _rider_rating(uid),
    'battery_locked', rp.battery_locked_at is not null,
    'online_battery', coalesce(_cfg('rider_online_battery')::int, 20),
    'skips', jsonb_build_object('today', _skips_today(uid), 'limit', coalesce(_cfg('rejection_limit')::int, 3),
                                'fee', coalesce(_cfg('rejection_fee')::bigint, 1000), 'over', _over_skips(uid)),
    'cash', jsonb_build_object('held', _cash_held(uid), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid)),
    'returning', rp.returning_since is not null, 'back_at_store_m', coalesce(_cfg('back_at_store_m')::int, 200),
    'home', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
             from stores where id = rp.home_store_id),
    'offer', (select jsonb_build_object(
                'order_id', o.id, 'order_no', o.order_no, 'mode', o.delivery_mode,
                'expires_in', greatest(ceil(extract(epoch from d.offer_expires_at - now())), 0),
                'pickup', case when o.delivery_mode = 'drone'
                               then (select pd.society from drone_jobs j join drone_pads pd on pd.id = j.pad_id
                                     where j.order_id = o.id)
                               else (select name from stores where id = o.store_id) end,
                'drop', coalesce(o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark', 'Customer'),
                'items', (select sum(qty) from order_items where order_id = o.id),
                'try_at_door', o.try_at_door, 'pay', _rider_pay(o.id))
              from deliveries d join orders o on o.id = d.order_id
              where d.offered_to = uid and d.status = 'offered' and d.offer_expires_at > now()
              order by d.offer_expires_at limit 1),
    'active', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_status', d.status,
                 'mode', o.delivery_mode, 'try_at_door', o.try_at_door, 'payment_method', o.payment_method,
                 'eta_at', o.eta_at,
                 'payment_status', o.payment_status, 'total', o.total, 'final_total', o.final_total,
                 'amount_due', case when o.payment_method = 'pay_at_door' then greatest(o.final_total - _prepaid(o.id), 0) end,
                 'door_choice', o.door_choice,
                 -- The rider waits the minutes set in Console from the moment try-on starts, wherever the app is reopened.
                 'tryon_minutes', coalesce(_cfg('try_at_door_wait_min')::int, 10),
                 'tryon_ends_at', case when o.status = 'trying_on' then
                   (select max(created_at) from audit_logs where table_name = 'orders' and action = 'status'
                      and row_id = o.id::text and after ->> 'status' = 'trying_on')
                   + make_interval(mins => coalesce(_cfg('try_at_door_wait_min')::int, 10)) end,
                 'together_with', coalesce((select order_no from orders where id = d.combined_with), (select xo.order_no from deliveries x join orders xo on xo.id = x.order_id where x.combined_with = o.id and x.status <> 'cancelled' limit 1)),
                 'collect', (select string_agg(format('%s, size %s', p.title, k.size), ' + ')
                             from returns r join return_items ri on ri.return_id = r.id
                             join order_items i on i.id = ri.order_item_id join skus k on k.id = i.sku_id
                             join products p on p.id = k.product_id
                             where r.exchange_order_id = o.id and r.status = 'requested'),
                 'door_payment', (select status from payments where order_id = o.id and purpose = 'at_door'
                                  order by created_at desc limit 1),
                 'store', (select jsonb_build_object('name', name, 'address', address, 'lat', _lat(location),
                                                     'lng', _lng(location)) from stores where id = o.store_id),
                 'drop', o.address_snapshot - 'phone' - 'name',
                 'customer', jsonb_build_object('name', coalesce(o.address_snapshot ->> 'name', 'Customer'),
                                                'phone_last4', right(o.address_snapshot ->> 'phone', 4)),
                 'items', _order_items_json(o.id), 'pay', _rider_pay(o.id))
                 -- The order the rider drives them in (as _batch_fits plans a trip): nearest drop to the store first.
                 order by st_distance(s.location, st_setsrid(st_makepoint((o.address_snapshot ->> 'lng')::float8,
                                                                         (o.address_snapshot ->> 'lat')::float8), 4326)::geography)
                          nulls last, d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id join stores s on s.id = o.store_id
               where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')),
    'today', (select jsonb_build_object('deliveries', count(distinct order_id), 'earnings', coalesce(sum(amount), 0))
              from rider_earnings where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today));
end $$;

-- 20261124000170_checkout_limit.sql, plus rider_offline_battery (0 to 50, 0 = off) and rider_online_battery (0 to 100,
-- never under the offline value).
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
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
