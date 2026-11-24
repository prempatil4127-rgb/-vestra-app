-- "Almost there". When a rider's ping puts them within near_push_m (500 m by default) of a picked-up delivery's drop,
-- that order's customer is told once (notification kind 'rider_near', data {order_id}; live topic 'rider_near').
-- near_notified_at makes sure it's never sent twice; a combined pair (same customer, same door) gets one notice.
-- A batched trip is handled per delivery: only the drop that is near.

insert into app_config (key, value, is_public) values ('near_push_m', '500', false) on conflict (key) do nothing;

alter table public.deliveries add column if not exists near_notified_at timestamptz;

-- 20261124000151_rider_rescue.sql, plus the "almost there" notice.
create or replace function public.rider_ping(p_lat float8, p_lng float8) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  pt geography := _point(p_lat, p_lng);
  near_m float8 := coalesce(_cfg('near_push_m')::float8, 500);
  r record;
begin
  update rider_profiles set last_location = pt, last_seen_at = now() where user_id = uid;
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
  insert into rider_locations (rider_id, order_id, location)
  select uid, d.order_id, pt from deliveries d
  where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')
    and not exists (select 1 from rider_locations l where l.order_id = d.order_id
                    and l.recorded_at > now() - interval '3 seconds');
  return jsonb_build_object('has_offer', exists (select 1 from deliveries where offered_to = uid
                                                 and status = 'offered' and offer_expires_at > now()));
end $$;

select public._apply_grants();
