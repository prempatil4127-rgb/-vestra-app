-- Vestra Picker: shifts left open overnight end by themselves.
--
-- A shift still open from an earlier IST day (the app left on, or closed without signing out) ends at its last
-- heartbeat the next time the store's floor is looked at, unless that person is holding an order or a task. That day's
-- full / half / absent result already comes from its online time; this only closes the shift so the new day starts
-- with "Start your shift" and Store Console stops showing them clocked in.

alter table public.shift_events drop constraint shift_events_kind_check;
alter table public.shift_events add constraint shift_events_kind_check
  check (kind in ('online', 'break', 'auto_break', 'back', 'sign_out', 'auto_sign_out'));

create function public._end_stale_shifts(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare sh picker_shifts; at timestamptz;
begin
  for sh in select s.* from picker_shifts s
            where s.store_id = p_store and s.ended_at is null and _ist_day(s.started_at) < _ist_day()
              and not _floor_busy(s.picker_id)
              and not exists (select 1 from orders where picker_id = s.picker_id and status in ('confirmed', 'picking'))
            for update skip locked
  loop
    at := greatest(coalesce(sh.last_beat, sh.started_at), sh.started_at);
    update picker_shifts set ended_at = at, break_since = null,
      break_s = break_s + greatest(coalesce(extract(epoch from at - break_since)::int, 0), 0)
    where id = sh.id;
    insert into shift_events (shift_id, picker_id, store_id, kind, at) values (sh.id, sh.picker_id, sh.store_id, 'auto_sign_out', at);
    update attendance_days set last_out = at where picker_id = sh.picker_id and day = _ist_day(at);
  end loop;
end $$;

-- Same as 20261021000067 apart from ending shifts left open overnight first.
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
    'next_task', case when sh.id is not null and sh.break_since is null and o.id is null
                       and not exists (select 1 from floor_tasks where assigned_to = uid and status = 'active') then
                   (select _floor_task_json(t.id) from floor_tasks t
                    where t.store_id = me.store_id and t.status = 'open'
                    order by array_position(array['cash', 'return', 'receiving', 'putaway', 'count'], t.kind), t.created_at limit 1) end,
    'order', case when o.id is not null then jsonb_build_object(
               'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
               'offered_at', o.picker_assigned_at, 'accept_s', coalesce(_cfg('offer_accept_s')::int, 45),
               'pick_started_at', o.pick_started_at, 'pick_allowed_s', coalesce(o.pick_allowed_s, _pick_allowed(o.id)),
               'pieces', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
               'items', _store_items_json(o.id, o.store_id)) end,
    'today', jsonb_build_object('online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                                'result', _attendance_result(coalesce(a.online_s, 0)), 'first_in', a.first_in),
    'rules', jsonb_build_object('full_s', round(coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600),
                                'half_s', round(coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600),
                                'auto_break_s', round(coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60)));
end $$;

-- Same as 20261021000066 apart from ending shifts left open overnight first.
create or replace function public._assign_pickers(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  maxn int := coalesce(_cfg('picker_max_orders')::int, 2);
  o record;
  pick uuid;
begin
  perform _end_stale_shifts(p_store);
  -- Offers not started in time are missed and go back to the queue.
  update order_offers f set missed_at = now()
  from orders x
  where x.id = f.order_id and f.picker_id = x.picker_id and f.accepted_at is null and f.missed_at is null
    and x.store_id = p_store and x.status = 'confirmed'
    and x.picker_assigned_at < now() - make_interval(secs => coalesce(_cfg('offer_accept_s')::int, 45));
  update orders set picker_id = null, picker_assigned_at = null
  where store_id = p_store and status = 'confirmed' and picker_id is not null
    and (not _picker_online(picker_id, p_store)
         or picker_assigned_at < now() - make_interval(secs => coalesce(_cfg('offer_accept_s')::int, 45)));

  for o in select id, order_no from orders where store_id = p_store and status = 'confirmed' and picker_id is null
           order by confirmed_at nulls last, placed_at for update skip locked loop
    select s.picker_id into pick
    from picker_shifts s
    where s.store_id = p_store and s.ended_at is null and _picker_online(s.picker_id, p_store)
      and _picker_open(s.picker_id) < maxn
    order by exists (select 1 from floor_tasks t where t.assigned_to = s.picker_id and t.status = 'active'),
             exists (select 1 from order_offers f where f.order_id = o.id and f.picker_id = s.picker_id and f.missed_at is not null),
             _picker_open(s.picker_id),
             (select max(picker_assigned_at) from orders where picker_id = s.picker_id) nulls first
    limit 1;
    exit when pick is null;
    update orders set picker_id = pick, picker_assigned_at = now() where id = o.id;
    perform _notify(pick, 'pick_assigned', 'New order to pick', o.order_no || ' is yours.', jsonb_build_object('order_id', o.id));
  end loop;
end $$;

select public._apply_grants();
