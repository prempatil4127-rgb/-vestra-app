-- Geofencing phase 2, rider fences (rider_ping; the app pings while open, as before).
-- At the store: an assigned rider delivery (every one of a batch) whose rider is within arrive_store_m (60 m) of the
-- store on 2 pings in a row gets deliveries.at_store_at, once. store_board orders[] and floor_me order get
-- 'rider_at_store_at' (null once picked up) for "Rider is here" and a handover timer; the picker and the store's
-- managers get a live 'order' event.
-- At the gate: for the trip's next drop only (as auto arrived, migration 165), a picked-up delivery whose address is in
-- a society with gates, within gate_m (50 m) of any gate on 2 pings in a row, gets deliveries.gate_at and gate_name
-- (the gate reached) once; the customer is told (kind 'rider_at_gate', data {order_id, gate}) and gets a live
-- 'delivery' event. A combined pair (same door) is told once.
-- Left the zone: a rider carrying an order (picked up or arrived; not before pickup) more than left_zone_m (1500 m)
-- outside every active zone of its store: ops and admins are told once per delivery (kind 'rider_left_zone', data
-- {order_id, rider_id, metres}); deliveries.left_zone_at. A store with no zone never fires.
-- A new rider on a delivery (rescue, unassign, re-offer) starts its fences afresh: the store, gate, zone and drop
-- marks and counters are cleared when deliveries.rider_id changes. deliveries.society_id keeps the society whose gate
-- was reached (for the gate-to-door time, migration 181).
-- 0 turns a fence off. Everything else in rider_ping (rescue, "almost there", auto arrived, battery, battery lock) is
-- unchanged. Completion (done_location, wrong spot) and the gate-to-door time are in migration 181.

insert into app_config (key, value, is_public) values
  ('arrive_store_m', '60', false), ('gate_m', '50', false), ('wrong_spot_m', '150', false), ('left_zone_m', '1500', false)
on conflict (key) do nothing;

alter table public.deliveries add column if not exists at_store_at timestamptz;
alter table public.deliveries add column if not exists store_pings int not null default 0;
alter table public.deliveries add column if not exists gate_at timestamptz;
alter table public.deliveries add column if not exists gate_name text;  -- the gate the rider reached
alter table public.deliveries add column if not exists gate_pings int not null default 0;
alter table public.deliveries add column if not exists left_zone_at timestamptz;
alter table public.deliveries add column if not exists society_id uuid references public.societies (id) on delete set null;
create index if not exists deliveries_society_gate_idx on public.deliveries (society_id, gate_at) where gate_at is not null;

-- A different rider starts the fences afresh.
create or replace function public._deliveries_new_rider() returns trigger
language plpgsql set search_path = public, extensions as $$
begin
  new.at_store_at := null;
  new.store_pings := 0;
  new.gate_at := null;
  new.gate_name := null;
  new.gate_pings := 0;
  new.society_id := null;
  new.left_zone_at := null;
  new.drop_pings := 0;
  return new;
end $$;
drop trigger if exists deliveries_new_rider on public.deliveries;
create trigger deliveries_new_rider before update of rider_id on public.deliveries
for each row when (new.rider_id is distinct from old.rider_id) execute function public._deliveries_new_rider();

-- 20261124000172_battery_lock.sql, plus the store, gate and zone fences.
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
  store_m float8 := coalesce(_cfg('arrive_store_m')::float8, 60);
  gate_m float8 := coalesce(_cfg('gate_m')::float8, 50);
  zone_m float8 := coalesce(_cfg('left_zone_m')::float8, 1500);
  gt record;
  mins int;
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
  -- At the store: every assigned delivery of the rider (a batch too), on the 2nd ping in a row within arrive_store_m.
  -- store_pings counts them; a ping outside resets it. at_store_at is set once and drives the handover timer.
  if store_m > 0 then
    for r in update deliveries d
             set store_pings = case when c.inside then d.store_pings + 1 else 0 end,
                 at_store_at = case when c.inside and d.store_pings + 1 >= 2 then now() end
             from (select x.id, st_distance(pt, s.location) <= store_m as inside
                   from deliveries x join orders o on o.id = x.order_id join stores s on s.id = o.store_id
                   where x.rider_id = uid and x.status = 'assigned' and x.mode = 'rider' and x.at_store_at is null) c
             where d.id = c.id and (c.inside or d.store_pings > 0)
             returning d.order_id, d.at_store_at loop
      if r.at_store_at is not null then  -- just arrived: the picker and the Store Console refresh
        perform _live(array[(select picker_id from orders where id = r.order_id)]
                      || array(select p.id from profiles p join orders o on o.store_id = p.store_id
                               where o.id = r.order_id and p.role in ('store_manager', 'assistant_store_manager')),
                      'order', r.order_id);
      end if;
    end loop;
  end if;
  -- Left the zone: carrying an order more than left_zone_m outside every active zone of its store; ops are told once
  -- per delivery. A store with no zone never fires. The metres are only worked out for an alert.
  if zone_m > 0 and busy then
    for r in update deliveries d set left_zone_at = now()
             from orders o
             where o.id = d.order_id and d.rider_id = uid and d.status in ('picked_up', 'arrived')
               and d.left_zone_at is null
               and exists (select 1 from zones z where z.store_id = o.store_id and z.is_active)
               and not exists (select 1 from zones z where z.store_id = o.store_id and z.is_active
                               and st_dwithin(z.area, pt, zone_m))
             returning d.order_id, o.order_no,
                       (select round(min(st_distance(z.area, pt)))::int from zones z
                        where z.store_id = o.store_id and z.is_active) as metres loop
      perform _notify(p.id, 'rider_left_zone', format('Rider left the zone: %s', r.order_no),
                      format('%s is %s m outside the delivery zone with this order.',
                             coalesce((select full_name from profiles where id = uid), 'The rider'), r.metres),
                      jsonb_build_object('order_id', r.order_id, 'rider_id', uid, 'metres', r.metres))
      from profiles p where p.role in ('ops', 'admin');
    end loop;
  end if;
  -- The trip's next drop: at the society gate (2 pings in a row within gate_m of any gate), then auto arrived (3 pings
  -- in a row inside arrive_drop_m).
  if drop_m > 0 or gate_m > 0 then
    select d.id, d.order_id, d.drop_pings, d.gate_at, d.gate_pings, d.combined_with, o.customer_id, a.society_id,
           st_distance(pt, _point((o.address_snapshot ->> 'lat')::float8,
                                  (o.address_snapshot ->> 'lng')::float8)) as dist
    into nx
    from deliveries d join orders o on o.id = d.order_id join stores s on s.id = o.store_id
    left join addresses a on a.id = o.address_id
    where d.rider_id = uid and d.status = 'picked_up' and d.mode = 'rider' and o.status = 'out_for_delivery'
      and o.address_snapshot ? 'lat'
      -- Standing at another door of the trip (arrived, maybe a try-on): a drop next door must wait its turn.
      and not exists (select 1 from deliveries x where x.rider_id = uid and x.status = 'arrived')
    order by st_distance(s.location, st_setsrid(st_makepoint((o.address_snapshot ->> 'lng')::float8,
                                                             (o.address_snapshot ->> 'lat')::float8), 4326)::geography),
             d.assigned_at
    limit 1
    for update of d;
    if gate_m > 0 and nx.society_id is not null and nx.gate_at is null then
      select sg.name, st_distance(pt, sg.location) as m into gt
      from society_gates sg where sg.society_id = nx.society_id
      order by st_distance(pt, sg.location) limit 1;
      if gt.m <= gate_m and nx.gate_pings + 1 >= 2 then
        update deliveries set gate_at = now(), gate_name = gt.name, society_id = nx.society_id, gate_pings = 0
        where id = nx.id;
        if not _rides_along(nx.combined_with, uid) then  -- a combined pair (same door) is told once
          mins := _society_inside_min(nx.society_id);
          perform _notify(nx.customer_id, 'rider_at_gate', format('Your rider is at %s', gt.name),
                          case when mins > 0 then format('About %s min to your door.', mins)
                               else 'They''ll be at your door soon.' end,
                          jsonb_build_object('order_id', nx.order_id, 'gate', gt.name));
          perform _live(array[nx.customer_id], 'delivery', nx.order_id);
        end if;
      elsif gt.m <= gate_m then
        update deliveries set gate_pings = gate_pings + 1 where id = nx.id;
      elsif nx.gate_pings > 0 then
        update deliveries set gate_pings = 0 where id = nx.id;
      end if;
    end if;
    if nx.id is null or drop_m <= 0 then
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

-- 20261024000108_staff_views.sql, plus orders[].rider_at_store_at.
create or replace function public.store_board() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_store_roles());
  sid uuid := my_store_id();
begin
  update profiles set last_active_at = now() where id = uid;
  perform _assign_pickers(sid);
  return jsonb_build_object(
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name, 'open', coalesce(_store_open(id), false))
              from stores where id = sid),
    'orders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
                 'try_at_door', o.try_at_door, 'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'eta_at', o.eta_at,
                 'picker', (select jsonb_build_object('id', p.id, 'name', p.full_name) from profiles p where p.id = o.picker_id),
                 'assigned_at', o.picker_assigned_at,
                 -- "Rider is here": set while the rider waits for the bag (null once picked up).
                 'rider_at_store_at', (select at_store_at from deliveries where order_id = o.id and status = 'assigned'),
                 'items', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
                 'km', round((st_distance(st.location, _point((o.address_snapshot ->> 'lat')::float8,
                                                              (o.address_snapshot ->> 'lng')::float8)) / 1000)::numeric, 1),
                 'rider', (select jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, 'Rider'), 'status', d.status)
                           from deliveries d join profiles p on p.id = coalesce(d.rider_id, d.offered_to)
                           where d.order_id = o.id)) order by o.confirmed_at nulls last, o.placed_at), '[]')
               from orders o join stores st on st.id = o.store_id
               where o.store_id = sid and o.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on')),
    'pickers', (select coalesce(jsonb_agg(x order by x ->> 'state' <> 'online', x ->> 'name'), '[]') from (
                 select jsonb_build_object(
                   'id', p.id, 'name', coalesce(p.full_name, 'Picker'), 'role', p.role, 'last_active_at', p.last_active_at,
                   'state', case when s.id is null then 'off' when s.break_since is not null then 'break'
                                 when p.last_active_at > now() - interval '3 minutes' then 'online' else 'no_signal' end,
                   'shift_started', s.started_at, 'break_since', s.break_since,
                   'open', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'order_no', o.order_no, 'status', o.status)
                                                     order by o.picker_assigned_at), '[]')
                            from orders o where o.picker_id = p.id and o.status in ('confirmed', 'picking')),
                   'today', _picker_today(p.id)) as x
                 from profiles p left join picker_shifts s on s.picker_id = p.id and s.ended_at is null
                 where p.store_id = sid and (p.role = 'store_staff' or s.id is not null)) t),
    'riders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'),
                 'state', case when not (rp.is_online and rp.last_seen_at > now() - interval '2 minutes') then 'offline'
                               when exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') then 'sos'
                               when d.status in ('picked_up', 'arrived') then 'delivering'
                               when d.status = 'assigned' then 'to_store'
                               when _cash_blocked(rp.user_id) then 'cash_limit'
                               when rp.returning_since is not null then 'returning'
                               else 'free' end,
                 'order_no', (select order_no from orders where id = d.order_id))
                 order by rp.is_online desc, p.full_name), '[]')
               from rider_profiles rp join profiles p on p.id = rp.user_id
               left join lateral (select * from deliveries x where x.rider_id = rp.user_id
                                  and x.status in ('assigned', 'picked_up', 'arrived') order by x.assigned_at desc limit 1) d on true
               where rp.home_store_id = sid and rp.kyc_status = 'approved'),
    -- Paid orders booked while the store was closed; they come in at opening time.
    'booked', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'order_no', o.order_no, 'scheduled_for', o.scheduled_for,
                                                            'items', (select coalesce(sum(qty), 0) from order_items where order_id = o.id))
                                         order by o.scheduled_for), '[]')
               from orders o where o.store_id = sid and o.status = 'placed' and o.scheduled_for > now()),
    'sla', _sla_live_json(sid),
    'max_orders', coalesce(_cfg('picker_max_orders')::int, 2));
end $$;

-- 20261030000128_gift_wrap.sql, plus order.rider_at_store_at.
create or replace function public.floor_me() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  me profiles;
  sh picker_shifts;
  a attendance_days;
  o orders;
begin
  select * into me from profiles where id = uid;
  if me.store_id is not null then
    perform _end_stale_shifts(me.store_id);
  end if;
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  select * into a from attendance_days where picker_id = uid and day = _ist_day();
  select * into o from orders where picker_id = uid and status in ('confirmed', 'picking') order by picker_assigned_at limit 1;
  if me.store_id is not null then
    perform _floor_tasks_sync(me.store_id);
  end if;
  return jsonb_build_object(
    'id', me.id, 'name', me.full_name, 'role', me.role, 'phone', me.phone, 'staff_code', me.staff_code,
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = me.store_id),
    'state', case when sh.id is null then 'off' when sh.break_since is not null then 'break' else 'online' end,
    'shift', case when sh.id is not null then jsonb_build_object(
               'started_at', sh.started_at, 'online_s', sh.online_s, 'break_since', sh.break_since,
               'auto_breaks', sh.auto_breaks) end,
    'busy', _floor_busy(uid),
    'server_now', now(),
    'task', (select _floor_task_json(id) from floor_tasks where assigned_to = uid and status = 'active' limit 1),
    -- Offered only to someone free: online, no order, no task of their own.
    'mode', coalesce(sh.mode, 'picking'),
    -- What's waiting in each mode, for the mode switcher.
    'waiting', jsonb_build_object(
      'picking', (select count(*) from orders where store_id = me.store_id and status = 'confirmed' and picker_id is null),
      'putaway', (select count(*) from floor_tasks where store_id = me.store_id and status = 'open'
                  and kind in ('return', 'receiving', 'putaway')),
      -- the same bins floor_shelf_list shows: not your own recounts
      'shelf', (select count(*) from floor_tasks f join count_tasks c on c.id = f.ref_id
                where f.store_id = me.store_id and f.kind = 'count' and f.status <> 'done'
                  and not (c.status = 'recount' and c.first_by = uid))),
    'next_task', case when sh.id is not null and sh.break_since is null and o.id is null
                       and not exists (select 1 from floor_tasks where assigned_to = uid and status = 'active') then
                   (select _floor_task_json(t.id) from floor_tasks t
                    where t.store_id = me.store_id and t.status = 'open' and t.kind = any(_mode_kinds(sh.mode))
                      and not exists (select 1 from count_tasks c where t.kind = 'count' and c.id = t.ref_id
                                      and c.status = 'recount' and c.first_by = uid)  -- never your own recount
                    order by array_position(array['cash', 'return', 'receiving', 'putaway', 'count'], t.kind), t.created_at limit 1) end,
    'order', case when o.id is not null then jsonb_build_object(
               'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
               'offered_at', o.picker_assigned_at, 'accept_s', coalesce(_cfg('offer_accept_s')::int, 45),
               'pick_started_at', o.pick_started_at, 'pick_allowed_s', coalesce(o.pick_allowed_s, _pick_allowed(o.id)),
               'pieces', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
               'gift', o.gift_fee > 0, 'gift_note', o.gift_note,
               'rider_at_store_at', (select at_store_at from deliveries where order_id = o.id and status = 'assigned'),
               'items', _store_items_json(o.id, o.store_id)) end,
    'today', jsonb_build_object('online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                                'result', _attendance_result(coalesce(a.online_s, 0)), 'first_in', a.first_in),
    'rules', jsonb_build_object('full_s', round(coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600),
                                'half_s', round(coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600),
                                'auto_break_s', round(coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60)));
end $$;

select public._apply_grants();
