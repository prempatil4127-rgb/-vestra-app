-- Vestra Picker, phase 4 (docs/picker-app-plan.pdf): store tasks handed out on the floor.
--
-- Rider returns to check, brand shipments to receive, pieces waiting in Receiving to put away and today's shelves to
-- count become floor tasks, kept in step with the work itself on every refresh: a task opens when there's work and
-- closes when the work is done, whoever did it. A free person (online, no order, no task) is offered the most urgent
-- open task (returns, then receiving, putaway, counts; oldest first) and takes it by starting it, so two people never
-- work the same one. The work is done through the existing store functions. Orders still come first: someone on a
-- task is given an order only when nobody else is free, and the task stays theirs.

create table public.floor_tasks (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  kind text not null check (kind in ('return', 'receiving', 'putaway', 'count')),
  ref_id uuid not null,  -- the return, shipment, count task, or (putaway) the item
  status text not null default 'open' check (status in ('open', 'active', 'done')),
  assigned_to uuid references public.profiles (id),
  started_at timestamptz,
  done_at timestamptz,
  done_by uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create unique index floor_tasks_one_open on public.floor_tasks (store_id, kind, ref_id) where status <> 'done';
create index floor_tasks_assigned_idx on public.floor_tasks (assigned_to) where status = 'active';
alter table public.floor_tasks enable row level security;

-- Opens tasks for work waiting at the store and closes the ones whose work is done.
create function public._floor_tasks_sync(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare recv uuid := _sys_loc(p_store, 'receiving');
begin
  perform _make_count_list(p_store);  -- today's shelves to count, as Store Console's Cycle counts page makes them
  update floor_tasks t set status = 'done', done_at = now(), done_by = coalesce(t.assigned_to, auth.uid())
  where t.store_id = p_store and t.status <> 'done' and case t.kind
    when 'return' then not exists (select 1 from returns r where r.id = t.ref_id and r.status = 'requested')
    when 'receiving' then not exists (select 1 from inbound_shipments s where s.id = t.ref_id and s.status = 'notified')
    when 'putaway' then not exists (select 1 from shelf_stock ss where ss.location_id = recv and ss.sku_id = t.ref_id and ss.qty > 0)
    when 'count' then not exists (select 1 from count_tasks c where c.id = t.ref_id and c.status in ('open', 'recount')
                                                              and c.due_on <= current_date)
  end;

  insert into floor_tasks (store_id, kind, ref_id)
  select p_store, 'return', r.id from returns r join orders o on o.id = r.order_id
  where o.store_id = p_store and r.status = 'requested'
  union all
  select p_store, 'receiving', s.id from inbound_shipments s where s.store_id = p_store and s.status = 'notified'
  union all
  select p_store, 'putaway', ss.sku_id from shelf_stock ss where ss.location_id = recv and ss.qty > 0
  union all
  select p_store, 'count', c.id from count_tasks c
  where c.store_id = p_store and c.status in ('open', 'recount') and c.due_on <= current_date
  on conflict do nothing;
end $$;

-- What a task is about, for the app.
create function public._floor_task_json(p_task uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('id', t.id, 'kind', t.kind, 'ref_id', t.ref_id, 'status', t.status, 'started_at', t.started_at,
    'created_at', t.created_at,
    'code', case t.kind
      when 'putaway' then (select sku_code from skus where id = t.ref_id)
      when 'count' then (select l.code from count_tasks c join store_locations l on l.id = c.location_id where c.id = t.ref_id) end,
    'title', case t.kind
      when 'return' then (select format('Return on %s', o.order_no) from returns r join orders o on o.id = r.order_id where r.id = t.ref_id)
      when 'receiving' then (select format('Shipment from %s', b.name) from inbound_shipments s join brands b on b.id = s.brand_id where s.id = t.ref_id)
      when 'putaway' then (select format('Put away %s', p.title) from skus s join products p on p.id = s.product_id where s.id = t.ref_id)
      else (select format('Count shelf %s', l.code) from count_tasks c join store_locations l on l.id = c.location_id where c.id = t.ref_id) end,
    'detail', case t.kind
      when 'return' then (select format('%s piece%s to check and grade', sum(ri.qty), case when sum(ri.qty) = 1 then '' else 's' end)
                          from return_items ri where ri.return_id = t.ref_id)
      when 'receiving' then (select format('%s pieces expected', sum(qty_expected)) from inbound_items where shipment_id = t.ref_id)
      when 'putaway' then (select format('%s · %s · %s waiting', s.size, s.colour, ss.qty) from skus s
                           join shelf_stock ss on ss.sku_id = s.id and ss.location_id = _sys_loc(t.store_id, 'receiving')
                           where s.id = t.ref_id)
      else (select case c.status when 'recount' then 'Recount: someone else counted it first' else 'Today''s count' end
            from count_tasks c where c.id = t.ref_id) end)
  from floor_tasks t where t.id = p_task
$$;

-- Take a task: the one offered, or any open one. Not while holding an order or another task.
create function public.floor_task_start(p_task uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles()); t floor_tasks;
begin
  select * into t from floor_tasks where id = p_task and store_id = my_store_id() for update;
  if t.id is null or t.status = 'done' then
    perform _fail('TASK_GONE', 'This task is already done.');
  end if;
  if t.status = 'active' and t.assigned_to <> uid then
    perform _fail('TASK_TAKEN', format('%s is on this one.', (select full_name from profiles where id = t.assigned_to)));
  end if;
  if exists (select 1 from orders where picker_id = uid and status in ('confirmed', 'picking')) then
    perform _fail('ORDER_FIRST', 'Finish your order first.');
  end if;
  if exists (select 1 from floor_tasks where assigned_to = uid and status = 'active' and id <> t.id) then
    perform _fail('ONE_TASK', 'Finish or hand back your current task first.');
  end if;
  update floor_tasks set status = 'active', assigned_to = uid, started_at = coalesce(started_at, now()) where id = t.id;
  return floor_me();
end $$;

-- Hand a task back to the queue (the work done so far stays done).
create function public.floor_task_release(p_task uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles());
begin
  update floor_tasks set status = 'open', assigned_to = null, started_at = null
  where id = p_task and assigned_to = uid and status = 'active';
  return floor_me();
end $$;

-- Same as 20261020000063 apart from a task in progress counting as busy.
create or replace function public._floor_busy(p_picker uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from orders where picker_id = p_picker and status = 'picking')
      or exists (select 1 from floor_tasks where assigned_to = p_picker and status = 'active')
$$;

-- Same as 20261020000064 apart from preferring someone who isn't on a task.
create or replace function public._assign_pickers(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  maxn int := coalesce(_cfg('picker_max_orders')::int, 2);
  o record;
  pick uuid;
begin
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

-- Same as 20261020000064 apart from the task in hand and the next one on offer.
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
                    order by array_position(array['return', 'receiving', 'putaway', 'count'], t.kind), t.created_at limit 1) end,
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

select public._apply_grants();
