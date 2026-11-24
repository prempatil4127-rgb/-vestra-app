-- Rider batching. When no rider is free, a new rider order may be offered (the usual offer_seconds offer, re-offered as
-- before) to a rider who is still at the store with other orders from it, as one trip, when:
--   - they hold fewer than batch_max_orders (2) orders, all assigned and none picked up yet (they haven't left);
--   - the new drop is within batch_max_drop_km (1.5) of each of their drops;
--   - every order in the trip still arrives by its promised time (eta_at): the rider leaves when the last bag should be
--     packed, drops nearest-to-store first, riding at batch_kmph (15, straight-line) with 2 minutes at each door.
-- A free rider is always preferred: batching only uses spare room on riders already going. rider_accept takes the
-- rider's row lock and refuses a trip already at batch_max_orders (BATCH_FULL); a delivery still has one rider_id, set
-- only by accepting a live offer made to that rider. A rider becomes "returning" only after their last drop.
-- (Combined delivery, migration 101, still joins the same customer's order to the same address without an offer.)
-- rider_jobs lists active jobs in that drop order (nearest to the store first), so Drop 1 / Drop 2 follow the route.

insert into app_config (key, value, is_public) values
  ('batch_max_orders', '2', false), ('batch_max_drop_km', '1.5', false), ('batch_kmph', '15', false)
on conflict (key) do nothing;

-- Whether p_order can join p_rider's trip now.
create function public._batch_fits(p_rider uuid, p_order uuid) returns boolean
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  o orders;
  shop geography;
  maxn int := coalesce(_cfg('batch_max_orders')::int, 2);
  max_m float8 := coalesce(_cfg('batch_max_drop_km')::float8, 1.5) * 1000;
  kmph float8 := greatest(coalesce(_cfg('batch_kmph')::float8, 15), 1);
  trip uuid[];
  jobs int;
  t timestamptz;
  prev geography;
  r record;
begin
  select * into o from orders where id = p_order;
  if o.id is null or o.delivery_mode <> 'rider' or not (o.address_snapshot ? 'lat') then
    return false;
  end if;
  select location into shop from stores where id = o.store_id;
  select count(*), array_agg(order_id) into jobs, trip
  from deliveries where rider_id = p_rider and status in ('assigned', 'picked_up', 'arrived');
  if jobs = 0 or jobs >= maxn
     or exists (select 1 from deliveries x join orders xo on xo.id = x.order_id
                where x.rider_id = p_rider and x.status in ('assigned', 'picked_up', 'arrived')
                  and (x.status <> 'assigned' or x.mode <> 'rider' or xo.store_id <> o.store_id
                       or not (xo.address_snapshot ? 'lat')
                       or st_distance(_point((xo.address_snapshot ->> 'lat')::float8, (xo.address_snapshot ->> 'lng')::float8),
                                      _point((o.address_snapshot ->> 'lat')::float8, (o.address_snapshot ->> 'lng')::float8)) > max_m)) then
    return false;
  end if;
  trip := trip || o.id;

  -- They leave when the last bag of the trip should be packed.
  select max(case when xo.status = 'packed' then now()
                  when xo.status = 'picking' and xo.pick_started_at is not null
                    then greatest(now(), xo.pick_started_at + make_interval(secs => coalesce(xo.pick_allowed_s, 0)))
                  else now() + make_interval(secs => _pick_allowed(xo.id)) end)
  into t from orders xo where xo.id = any (trip);
  prev := shop;
  for r in select z.drop_at, z.eta_at
           from (select _point((xo.address_snapshot ->> 'lat')::float8, (xo.address_snapshot ->> 'lng')::float8) as drop_at,
                        xo.eta_at
                 from orders xo where xo.id = any (trip)) z
           order by st_distance(shop, z.drop_at) loop
    t := t + make_interval(secs => st_distance(prev, r.drop_at) / 1000 / kmph * 3600);
    if t > r.eta_at then
      return false;
    end if;
    t := t + interval '2 minutes';
    prev := r.drop_at;
  end loop;
  return true;
end $$;

-- 20261024000102_combined_fee.sql, plus offering the order to a rider still at the store as a batch when nobody is free.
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
begin
  select * into o from orders where id = p_order;
  select * into d from deliveries where order_id = p_order for update;
  if d.id is null or d.status not in ('pending', 'offered') then
    return;
  end if;
  if d.mode = 'rider' then
    select x.* into mate from deliveries x join orders xo on xo.id = x.order_id
    where x.order_id <> o.id and x.mode = 'rider' and x.status = 'assigned'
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

  select rp.user_id into pick
  from rider_profiles rp
  where rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and (d.mode = 'drone' or rp.home_store_id = o.store_id)
    and rp.returning_since is null and not _cash_blocked(rp.user_id)
    and not (rp.user_id = any (d.declined_by))
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                    and x.status = 'offered' and x.offer_expires_at > now())
  order by _on_shift(rp.user_id) desc, rp.fleet = 'own' desc, st_distance(coalesce(rp.last_location, anchor), anchor),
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
      and not (rp.user_id = any (d.declined_by))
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

-- 20261008000004_fulfilment.sql, plus: one accept at a time per rider (row lock), and never more than batch_max_orders
-- orders on a trip, all still at the store.
create or replace function public.rider_accept(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  d deliveries;
  o orders;
begin
  perform 1 from rider_profiles where user_id = uid for update;
  if exists (select 1 from deliveries where rider_id = uid and status in ('picked_up', 'arrived'))
     or (select count(*) from deliveries where rider_id = uid and status = 'assigned')
        >= coalesce(_cfg('batch_max_orders')::int, 2) then
    perform _fail('BATCH_FULL', 'Finish the orders you have first.');
  end if;
  update deliveries set status = 'assigned', rider_id = uid, assigned_at = now(), offered_to = null,
                        offer_expires_at = null
  where order_id = p_order and offered_to = uid and status = 'offered' and offer_expires_at > now()
  returning * into d;
  if d.id is null then
    perform _fail('OFFER_EXPIRED', 'This order went to another rider.');
  end if;
  select * into o from orders where id = p_order;
  perform _notify(o.customer_id, 'rider_assigned', 'Rider assigned',
                  format('%s will deliver %s.', coalesce((select full_name from profiles where id = uid), 'Your rider'),
                         o.order_no), jsonb_build_object('order_id', o.id));
  return rider_jobs();
end $$;

-- 20261017000031_rider_return.sql, plus: only after the rider's last drop of the trip.
create or replace function public._rider_returning() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from deliveries where rider_id = new.rider_id and id <> new.id
                 and status in ('assigned', 'picked_up', 'arrived')) then
    update rider_profiles set returning_since = now() where user_id = new.rider_id;
  end if;
  return new;
end $$;

-- 20261114000143_live_rider_eta.sql, plus checks for the new settings: batch_max_orders, batch_max_drop_km, batch_kmph
-- (migration 147), restock_cover_days (146) and substitute_wait_s (145).
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  other date;
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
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

-- 20261029000113_door_trial_timer.sql, with active jobs in drop order (nearest to the store first, as a batch is
-- planned) instead of the order they were accepted in, so the rider app's Drop 1 / Drop 2 match the route.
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


select public._apply_grants();
