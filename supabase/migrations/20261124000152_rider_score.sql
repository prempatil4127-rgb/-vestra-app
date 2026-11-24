-- Fair rider choice and rating the rider.
-- Rating: after delivery the order's customer rates the rider 1-5 with an optional short note, once (rate_rider).
-- Drone orders have no rider. The rider sees their average and count in rider_jobs ('rating'), ops in ops_riders.
-- Offer order: the hard priorities stay (on shift, own fleet first, and every filter); within them riders are ranked by
-- one score (_rider_score): distance to the store 40%, idle time 25%, acceptance over 7 days 15%, rating 20%. New
-- riders are not penalised: no offers counts as full acceptance and no ratings as five stars (both smoothed, so a few
-- offers or ratings move the score only a little). The batching second pass, the 20 s offer and the decline list are
-- unchanged. Offers and passes come from order_events (rider_offered / rider_passed), indexed by rider in 151.

create table if not exists public.rider_ratings (
  order_id uuid primary key references public.orders (id) on delete cascade,
  rider_id uuid not null references public.profiles (id),
  customer_id uuid not null references public.profiles (id),
  rating int not null check (rating between 1 and 5),
  note text check (char_length(note) <= 200),
  created_at timestamptz not null default now()
);
create index if not exists rider_ratings_rider_idx on public.rider_ratings (rider_id);
alter table public.rider_ratings enable row level security;
-- A rider's last finished delivery (idle time), without reading every delivery.
create index if not exists deliveries_rider_done_idx on public.deliveries (rider_id, done_at) where status = 'delivered';

-- A rider's average stars (one decimal) and how many, or null with no ratings yet.
create or replace function public._rider_rating(p_rider uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select case when count(*) = 0 then null
              else jsonb_build_object('avg', round(avg(rating)::numeric, 1), 'count', count(*)) end
  from rider_ratings where rider_id = p_rider
$$;

create or replace function public.rate_rider(p_order uuid, p_rating int, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  d deliveries;
  note text := nullif(btrim(p_note), '');
begin
  if p_rating is null or p_rating not between 1 and 5 then
    perform _fail('BAD_RATING', 'Choose 1 to 5 stars.');
  end if;
  if char_length(note) > 200 then
    perform _fail('NOTE_TOO_LONG', 'Keep the note under 200 characters.');
  end if;
  select * into o from orders where id = p_order and customer_id = uid;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  select * into d from deliveries where order_id = o.id;
  if d.mode is distinct from 'rider' or d.rider_id is null then
    perform _fail('NO_RIDER', 'This order didn''t come with a rider.');
  end if;
  if d.status <> 'delivered' then
    perform _fail('NOT_DELIVERED', 'You can rate your rider after the order is delivered.');
  end if;
  insert into rider_ratings (order_id, rider_id, customer_id, rating, note)
  values (o.id, d.rider_id, uid, p_rating, note) on conflict (order_id) do nothing;
  if not found then
    perform _fail('ALREADY_RATED', 'You''ve already rated this rider.');
  end if;
  return jsonb_build_object('order_id', o.id, 'rating', p_rating, 'note', note);
end $$;

-- 0 to 1, higher is offered first. Fixed weights; the scales below are where each part reaches its full share.
create or replace function public._rider_score(p_rider uuid, p_anchor extensions.geography) returns float8
language sql stable security definer set search_path = public, extensions as $$
  select
    -- Distance: full marks at the store, none from 2 km out. Unknown location counts as at the store (as before).
    0.40 * (1 - least(st_distance(coalesce(rp.last_location, p_anchor), p_anchor) / 2000, 1))
    -- Idle: since their last offer, last finished delivery or going online, whichever is latest; full at 20 minutes.
    + 0.25 * least(coalesce(extract(epoch from now() - greatest(
               (select max(e.at) from order_events e where e.kind = 'rider_offered' and e.data ->> 'rider_id' = p_rider::text),
               (select max(d.done_at) from deliveries d where d.rider_id = p_rider and d.status = 'delivered'),
               (select max(s.started_at) from rider_sessions s where s.rider_id = p_rider and s.ended_at is null))),
             1200) / 1200, 1)
    -- Acceptance over 7 days of offers, as if they had accepted 3 more (no offers yet: 1).
    + 0.15 * (greatest(a.offered - a.passed, 0) + 3) / (a.offered + 3)
    -- Rating, as if they had two more 5-star ratings (none yet: 5 stars), 1 star = 0, 5 stars = 1.
    + 0.20 * ((coalesce(g.total, 0) + 10)::float8 / (g.n + 2) - 1) / 4
  from rider_profiles rp
  cross join lateral (select count(*) filter (where e.kind = 'rider_offered')::float8 as offered,
                             count(*) filter (where e.kind = 'rider_passed')::float8 as passed
                      from order_events e
                      where e.data ->> 'rider_id' = p_rider::text and e.kind in ('rider_offered', 'rider_passed')
                        and e.at > now() - interval '7 days') a
  cross join lateral (select sum(rating) as total, count(*) as n from rider_ratings where rider_id = p_rider) g
  where rp.user_id = p_rider
$$;

-- 20261124000147_rider_batching.sql, with the free riders ranked by _rider_score inside the hard priorities, and a
-- rider rescued from this order (rescued_from, migration 151) never offered it or joined to it again. The joined order
-- of a rescued combined pair waits while its first order looks for a rider, then joins whoever takes it.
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

  select rp.user_id into pick
  from rider_profiles rp
  where rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and (d.mode = 'drone' or rp.home_store_id = o.store_id)
    and rp.returning_since is null and not _cash_blocked(rp.user_id)
    and not (rp.user_id = any (d.declined_by)) and not (rp.user_id = any (d.rescued_from))
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                    and x.status = 'offered' and x.offer_expires_at > now())
  order by _on_shift(rp.user_id) desc, rp.fleet = 'own' desc, _rider_score(rp.user_id, anchor) desc nulls last,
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

-- 20261124000147_rider_batching.sql, plus the rider's own rating ('rating': {avg, count}, or null with none yet).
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

-- 20261017000033_rider_skips_profile.sql, plus each rider's rating ('rating': {avg, count}, or null).
create or replace function public.ops_riders() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare week_start timestamptz := date_trunc('week', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', r.user_id, 'name', p.full_name, 'phone', p.phone, 'kyc_status', r.kyc_status,
    'vehicle_no', r.vehicle_no, 'bio', _rider_bio(r), 'store', s.code, 'store_id', r.home_store_id, 'fleet', r.fleet, 'partner', r.partner,
    'online', r.is_online and r.last_seen_at > now() - interval '2 minutes', 'last_seen_at', r.last_seen_at,
    'lat', _lat(r.last_location), 'lng', _lng(r.last_location),
    'rating', _rider_rating(r.user_id),
    'active_order', (select o.order_no from deliveries d join orders o on o.id = d.order_id
                     where d.rider_id = r.user_id and d.status in ('assigned', 'picked_up', 'arrived') limit 1),
    'week_deliveries', _rider_done(r.user_id, week_start, now()),
    'week_pay', (select coalesce(sum(amount), 0) from rider_earnings where rider_id = r.user_id and created_at >= week_start),
    'documents', (select coalesce(jsonb_object_agg(k.doc_type, jsonb_build_object(
                    'id', k.id, 'status', k.status, 'note', k.note, 'file_path', k.file_path,
                    'uploaded_at', k.updated_at)), '{}')
                  from kyc_documents k where k.user_id = r.user_id),
    'docs_done', (select count(*) from kyc_documents k
                  where k.user_id = r.user_id and k.doc_type = any (_rider_docs()) and k.status <> 'rejected'))
    order by r.kyc_status, p.full_name), '[]')
    from rider_profiles r join profiles p on p.id = r.user_id left join stores s on s.id = r.home_store_id);
end $$;

select public._apply_grants();
