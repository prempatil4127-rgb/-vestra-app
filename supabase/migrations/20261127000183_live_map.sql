-- Geofencing phase 3: the ops live map. ops_live_map gives the Console, every 10 seconds, the stores (rain mode,
-- busy pressure, paused), the riders who are online or were seen in the last 30 minutes (position, battery, free / with
-- an offer / on a trip, signal lost, and the drops they still carry, in ETA order; finished drops are left out) and the
-- orders still waiting for a rider. Riders with no known position yet are left out, so every pin has lat/lng. Ops and admins
-- see every store (or the one asked for); a store manager sees only their own. No customer names or phone numbers:
-- order numbers and drop pins only.

create or replace function public.ops_live_map(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['ops', 'admin', 'store_manager']::user_role[]);
  me profiles;
  sids uuid[];
begin
  select * into me from profiles where id = uid;
  if me.role = 'store_manager' then
    if me.store_id is null or (p_store is not null and p_store is distinct from me.store_id) then
      perform _fail('NOT_ALLOWED', 'You can only see your own store.');
    end if;
    p_store := me.store_id;
  end if;
  select coalesce(array_agg(id), '{}') into sids from stores where is_active and (p_store is null or id = p_store);
  return jsonb_build_object(
    'stores', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', s.id, 'name', s.name, 'lat', _lat(s.location), 'lng', _lng(s.location), 'rain_mode', s.rain_mode,
                 'pressure', x.pressure, 'busy', x.pressure > 0, 'paused', s.paused_at is not null) order by s.name), '[]')
               from stores s cross join lateral (select _eta_pressure(s.id, 0) as pressure) x
               where s.id = any (sids)),
    'riders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', rp.user_id, 'name', p.full_name, 'lat', _lat(rp.last_location), 'lng', _lng(rp.last_location),
                 'last_seen_at', rp.last_seen_at, 'online', rp.is_online, 'battery', rp.battery,
                 'battery_locked', rp.battery_locked_at is not null,
                 'status', case when t.drops is not null then 'on_trip' when t.offer then 'offer' else 'free' end,
                 'store_id', rp.home_store_id, 'signal_lost', coalesce(t.silent, false),
                 'drops', coalesce(t.drops, '[]')) order by p.full_name), '[]')
               from rider_profiles rp
               join profiles p on p.id = rp.user_id
               cross join lateral (
                 select jsonb_agg(jsonb_build_object('order_id', o.id, 'order_no', o.order_no,
                                                     'lat', (o.address_snapshot ->> 'lat')::float8,
                                                     'lng', (o.address_snapshot ->> 'lng')::float8,
                                                     'status', o.status, 'eta_at', o.eta_at) order by o.eta_at)
                          filter (where d.rider_id = rp.user_id) as drops,
                        bool_or(d.rider_id = rp.user_id and d.silent_alert_at is not null) as silent,
                        bool_or(d.offered_to = rp.user_id and d.status = 'offered' and d.offer_expires_at > now()) as offer
                 from deliveries d join orders o on o.id = d.order_id
                 where (d.rider_id = rp.user_id and d.status in ('assigned', 'picked_up', 'arrived'))
                    or (d.offered_to = rp.user_id and d.status = 'offered')) t
               where rp.kyc_status = 'approved' and rp.home_store_id = any (sids) and rp.last_location is not null
                 and (rp.is_online or rp.last_seen_at > now() - interval '30 minutes')),
    'waiting', (select coalesce(jsonb_agg(jsonb_build_object(
                  'order_id', o.id, 'order_no', o.order_no, 'lat', (o.address_snapshot ->> 'lat')::float8,
                  'lng', (o.address_snapshot ->> 'lng')::float8, 'status', o.status, 'store_id', o.store_id,
                  'placed_at', o.placed_at) order by o.placed_at), '[]')
                from orders o join deliveries d on d.order_id = o.id
                where o.store_id = any (sids) and d.mode = 'rider' and d.status in ('pending', 'offered')
                  and o.status in ('confirmed', 'picking', 'packed')));
end $$;

select public._apply_grants();
