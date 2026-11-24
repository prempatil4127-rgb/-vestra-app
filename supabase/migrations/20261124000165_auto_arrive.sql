-- Rider pings: auto "arrived" at the drop, and the phone's battery.
-- Auto arrived: only the trip's next drop counts (nearest to the store first, the order rider_jobs lists them in), so
-- a rider driving past another drop of the same trip never marks it. When 3 pings in a row (about 15 s of dwell) fall
-- within arrive_drop_m of it (75 m by default; 0 turns it off), it becomes 'arrived' exactly as the rider's tap does
-- (_rider_arrive: order status, 'rider_arrived' notification, live 'order' event). deliveries.drop_pings counts the
-- pings in a row; a ping outside resets it. A drop further than arrival_radius_m (the tap's own check) is left to the
-- rider, and nothing counts while the rider stands at another door of the trip ('arrived'). Forward only: only
-- 'picked_up' moves. rider_arrived is now idempotent: tapping after the geofence (or twice)
-- returns rider_jobs() instead of failing with BAD_STATUS.
-- There is no "at the store" state for a rider (assigned goes straight to picked_up with the bag code), so nothing is
-- marked at the store.
-- Battery: rider_ping takes an optional p_battery (0-100; old apps don't send it, and anything else counts as unknown).
-- rider_profiles.battery keeps the latest value. When it drops under rider_min_battery (15 by default; 0 turns it off)
-- while online, the rider is told once (kind 'low_battery'); charging back to the threshold re-arms it. Migration 166
-- keeps such riders out of new offers.
-- The settings are checked in ops_set_config (migration 170).

insert into app_config (key, value, is_public) values
  ('arrive_drop_m', '75', false), ('rider_min_battery', '15', false)
on conflict (key) do nothing;

alter table public.deliveries add column if not exists drop_pings int not null default 0;
alter table public.rider_profiles add column if not exists battery int check (battery between 0 and 100);
alter table public.rider_profiles add column if not exists battery_low_at timestamptz;

drop function if exists public.rider_ping(float8, float8);

-- The arrival itself, shared by the rider's tap and the geofence (20261008000004_fulfilment.sql's rider_arrived body).
create or replace function public._rider_arrive(p_delivery uuid, p_lat float8, p_lng float8) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries;
  o orders;
begin
  select * into d from deliveries where id = p_delivery;
  o := _set_status(d.order_id, array['out_for_delivery']::order_status[], 'arrived');
  update deliveries set status = 'arrived', arrived_at = now(), drop_pings = 0 where id = d.id;
  if p_lat is not null and p_lng is not null then
    insert into rider_locations (rider_id, order_id, location) values (d.rider_id, o.id, _point(p_lat, p_lng));
  end if;
  perform _notify(o.customer_id, 'rider_arrived', 'Your rider is at the door',
                  'Share your delivery code when you have your order.', jsonb_build_object('order_id', o.id));
end $$;

-- 20261008000004_fulfilment.sql, idempotent: already arrived (by the geofence or an earlier tap) just returns the jobs.
create or replace function public.rider_arrived(p_order uuid, p_lat float8 default null, p_lng float8 default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  radius int := coalesce(_cfg('arrival_radius_m')::int, 0);
  dist float8;
begin
  if d.mode = 'rider' and d.status = 'arrived' then
    return rider_jobs();
  end if;
  select * into o from orders where id = p_order;
  if d.mode <> 'rider' or d.status <> 'picked_up' then
    perform _fail('BAD_STATUS', 'Pick up the bag first.');
  end if;
  if radius > 0 then
    if p_lat is null or p_lng is null then
      perform _fail('LOCATION_NEEDED', 'Turn on location so we can confirm you''ve arrived.');
    end if;
    dist := st_distance(_point(p_lat, p_lng), _point((o.address_snapshot ->> 'lat')::float8,
                                                      (o.address_snapshot ->> 'lng')::float8));
    if dist > radius then
      perform _fail('TOO_FAR', format('You''re %s m from the address. Get closer and try again.', round(dist)));
    end if;
  end if;
  perform _rider_arrive(d.id, p_lat, p_lng);
  return rider_jobs();
end $$;

-- 20261124000153_rider_near.sql, plus p_battery and auto arrived.
create or replace function public.rider_ping(p_lat float8, p_lng float8, p_battery int default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  pt geography := _point(p_lat, p_lng);
  near_m float8 := coalesce(_cfg('near_push_m')::float8, 500);
  drop_m float8 := coalesce(_cfg('arrive_drop_m')::float8, 75);
  min_batt int := coalesce(_cfg('rider_min_battery')::int, 15);
  tap_m int := coalesce(_cfg('arrival_radius_m')::int, 0);
  nx record;
  batt int := case when p_battery between 0 and 100 then p_battery end;
  r record;
begin
  update rider_profiles set last_location = pt, last_seen_at = now(), battery = batt,
                            battery_low_at = case when batt >= min_batt then null else battery_low_at end
  where user_id = uid;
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

select public._apply_grants();
