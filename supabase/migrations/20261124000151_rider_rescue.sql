-- Stuck-rider rescue. A rider whose app stops pinging for rider_silent_s (120 s by default, never less) can't strand
-- an order:
--   - Before pickup (delivery 'assigned'): their deliveries go back to dispatch, each on its own, and the rider is kept
--     off them for good (rescued_from: the "nobody free" round clears declined_by, not this). A combined pair (same
--     customer, same address) stays together: only the first order is dispatched, the joined one waits and re-joins
--     whoever takes it (_dispatch, migration 152). The rider and ops (_notify_rider_leads) are told. Earnings and cash
--     are untouched. A rider switched offline (e.g. paused by a KYC rejection) while holding an order is treated the same.
--   - After pickup ('picked_up' / 'arrived'): the goods are with the rider, so nothing moves. The delivery is flagged
--     once (silent_alert_at), ops are alerted, and the customer is told kindly (once for a combined pair). The flag
--     clears when pings come back.
-- Going offline by choice is already refused while holding a delivery (rider_set_online: FINISH_ACTIVE).
-- Runs inside redispatch_all (every 10 s on Supabase cron, every 10 s in the local dev server); an error in it never
-- stops the re-offering that follows.
-- Races: the rider's row is locked and their silence re-checked under the lock, so a ping that lands first wins; after
-- a rescue the rider's own calls fail (_my_delivery locks the delivery and checks rider_id: JOB_NOT_FOUND).

insert into app_config (key, value, is_public) values ('rider_silent_s', '120', false) on conflict (key) do nothing;

alter table public.deliveries add column if not exists silent_alert_at timestamptz;
alter table public.deliveries add column if not exists rescued_from uuid[] not null default '{}';

-- Offers, passes and rescues per rider are looked up by rider (fair rider choice, migration 152, also uses this).
create index if not exists order_events_rider_idx on public.order_events ((data ->> 'rider_id'), at)
  where kind in ('rider_offered', 'rider_passed');
-- Every ping clears the rider's flags: keep that from reading the whole table.
create index if not exists deliveries_silent_idx on public.deliveries (rider_id) where silent_alert_at is not null;

-- The joined order of a combined pair whose first order is with the same rider (its notices go with the first one).
create or replace function public._rides_along(p_combined_with uuid, p_rider uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select p_combined_with is not null
         and exists (select 1 from deliveries p where p.order_id = p_combined_with and p.rider_id = p_rider
                     and p.status in ('assigned', 'picked_up', 'arrived'))
$$;

create or replace function public._rider_rescue() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare
  silent interval := make_interval(secs => greatest(coalesce(_cfg('rider_silent_s')::int, 120), 120));
  r record;
  went_offline boolean;
  ids uuid[];
  nos text;
  oid uuid;
  n int := 0;
begin
  -- Before pickup: one rider at a time, so a failure for one doesn't stop the rest.
  for r in select distinct d.rider_id
           from deliveries d join rider_profiles rp on rp.user_id = d.rider_id
           where d.status = 'assigned' and d.mode = 'rider'
             and (not rp.is_online or rp.last_seen_at is null or rp.last_seen_at < now() - silent) loop
    begin
      -- Re-checked under the rider's row lock: a ping that got there first keeps the orders.
      select not is_online into went_offline from rider_profiles
      where user_id = r.rider_id and (not is_online or last_seen_at is null or last_seen_at < now() - silent)
      for update;
      if not found then
        continue;
      end if;
      -- Reset every one first, then dispatch: a combined pair's joined order then waits for the first (combined_with
      -- is kept), and combined delivery can't hand one back to this rider (rescued_from).
      with gone as (
        update deliveries d set status = 'pending', rider_id = null, assigned_at = null, offered_to = null,
                                offer_expires_at = null,
                                declined_by = array_append(d.declined_by, r.rider_id),
                                rescued_from = array_append(d.rescued_from, r.rider_id)
        from orders o
        where o.id = d.order_id and d.rider_id = r.rider_id and d.status = 'assigned' and d.mode = 'rider'
          and o.status in ('confirmed', 'picking', 'packed')
        returning d.order_id)
      select array_agg(order_id) into ids from gone;
      if ids is null then
        continue;
      end if;
      select string_agg(order_no, ', ' order by order_no) into nos from orders where id = any (ids);
      foreach oid in array ids loop
        perform _order_event(oid, 'rider_passed', jsonb_build_object('rider_id', r.rider_id, 'reason', 'silent'));
      end loop;
      perform _notify(r.rider_id, 'delivery_reassigned', 'Order moved to another rider',
                      case when went_offline
                           then format('You went offline, so %s went to another rider.', nos)
                           else format('We stopped getting your location, so %s went to another rider. Keep the Vestra '
                                       'app open while you work.', nos) end,
                      jsonb_build_object('order_ids', to_jsonb(ids)));
      perform _notify_rider_leads(r.rider_id, 'rider_silent', 'Rider not responding',
                                  format('%s %s before pickup. %s went back to dispatch.',
                                         coalesce((select full_name from profiles where id = r.rider_id), 'A rider'),
                                         case when went_offline then 'went offline' else 'stopped responding' end, nos),
                                  jsonb_build_object('rider_id', r.rider_id, 'order_ids', to_jsonb(ids)));
      foreach oid in array ids loop
        perform _dispatch(oid);
      end loop;
      n := n + cardinality(ids);
    exception when others then
      raise warning '_rider_rescue: rider %: %', r.rider_id, sqlerrm;
    end;
  end loop;

  -- After pickup: flag once, tell ops and the customer (once for a combined pair).
  for r in update deliveries d set silent_alert_at = now()
           from rider_profiles rp, orders o
           where rp.user_id = d.rider_id and o.id = d.order_id and d.status in ('picked_up', 'arrived')
             and d.mode = 'rider' and d.silent_alert_at is null
             and (rp.last_seen_at is null or rp.last_seen_at < now() - silent)
           returning d.order_id, d.rider_id, d.combined_with, o.order_no, o.customer_id loop
    perform _live(array[r.customer_id], 'delivery', r.order_id);
    if _rides_along(r.combined_with, r.rider_id) then
      continue;
    end if;
    perform _notify(r.customer_id, 'rider_signal_lost', 'Your rider''s signal dropped',
                    format('We can''t see your rider on the map right now. %s is safe with them, and our team is on it.',
                           r.order_no),
                    jsonb_build_object('order_id', r.order_id));
    perform _notify_rider_leads(r.rider_id, 'rider_silent', 'Rider not responding',
                                format('%s has %s (picked up) and stopped responding. Call them.',
                                       coalesce((select full_name from profiles where id = r.rider_id), 'A rider'),
                                       r.order_no),
                                jsonb_build_object('rider_id', r.rider_id, 'order_id', r.order_id));
  end loop;

  -- Pings came back (or the delivery is over): clear the flag.
  for r in update deliveries d set silent_alert_at = null
           from rider_profiles rp, orders o
           where rp.user_id = d.rider_id and o.id = d.order_id and d.silent_alert_at is not null
             and (rp.last_seen_at >= now() - silent or d.status not in ('picked_up', 'arrived'))
           returning d.order_id, o.customer_id loop
    perform _live(array[r.customer_id], 'delivery', r.order_id);
  end loop;
  return n;
end $$;

-- 20261008000004_fulfilment.sql, plus the stuck-rider rescue before re-offering; a failed rescue never stops it.
create or replace function public.redispatch_all() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    perform _rider_rescue();
  exception when others then
    raise warning 'redispatch_all: rescue failed: %', sqlerrm;
  end;
  perform _redispatch(null);
end $$;

-- 20261008000004_fulfilment.sql, plus: a ping clears the "signal dropped" flag on the rider's deliveries.
create or replace function public.rider_ping(p_lat float8, p_lng float8) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  pt geography := _point(p_lat, p_lng);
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
  insert into rider_locations (rider_id, order_id, location)
  select uid, d.order_id, pt from deliveries d
  where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')
    and not exists (select 1 from rider_locations l where l.order_id = d.order_id
                    and l.recorded_at > now() - interval '3 seconds');
  return jsonb_build_object('has_offer', exists (select 1 from deliveries where offered_to = uid
                                                 and status = 'offered' and offer_expires_at > now()));
end $$;

select public._apply_grants();
