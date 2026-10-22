-- Vestra Picker: floor modes and bin checks.
--
-- A person on the floor picks a mode, and the floor offers that kind of work:
--   picking    customer orders (and nothing else, so orders are never kept waiting by a task)
--   putaway    a truck or rider is in: receiving, putaway and rider returns
--   shelf      bins to count: PNA bins, slow bins and excess bins, any of which they can tap to count
--   inventory  looking things up, moving stock, marking damage and reporting excess
-- Cash from a rider is offered in every mode (someone is standing there waiting). Orders go to free people in
-- picking mode first; when nobody in picking mode is free, a free person in another mode gets it, so a customer's
-- order never waits because everyone chose another mode.
--
-- Bins to check: PNA bins come from items not found while picking (as before), slow bins from shelves behind late
-- picks (2 or more late orders in 7 days) and excess bins from pieces reported on a shelf the system doesn't expect.
-- Excess is settled by counting the bin, so stock only changes through a count a manager approves.
-- After a count is handed in, the person sees, for each item that differs, what the system expected and what they
-- counted. The count itself stays blind, and a different person still does any recount.

alter table public.picker_shifts add column mode text not null default 'picking'
  check (mode in ('picking', 'putaway', 'shelf', 'inventory'));

alter table public.count_tasks drop constraint count_tasks_reason_check;
alter table public.count_tasks add constraint count_tasks_reason_check
  check (reason in ('scheduled', 'not_on_shelf', 'slow', 'excess'));
alter table public.count_tasks add column note text;  -- an excess report: what was seen

-- What work each mode is offered.
create function public._mode_kinds(p_mode text) returns text[]
language sql immutable as $$
  select case p_mode when 'putaway' then array['cash', 'return', 'receiving', 'putaway']
                     when 'shelf' then array['cash', 'count']
                     else array['cash'] end
$$;

-- Switch mode. Only while on shift.
create function public.floor_set_mode(p_mode text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles());
begin
  if p_mode is null or p_mode not in ('picking', 'putaway', 'shelf', 'inventory') then
    perform _fail('BAD_MODE', 'Pick picking, putaway, shelf check or inventory.');
  end if;
  update picker_shifts set mode = p_mode where picker_id = uid and ended_at is null;
  if not found then
    perform _fail('NOT_CLOCKED_IN', 'Go online first.');
  end if;
  return floor_me();
end $$;

-- Shelf check: every bin waiting to be counted at my store, worst first, with why it's on the list.
create function public.floor_shelf_list() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles()); sid uuid := my_store_id();
begin
  perform _floor_tasks_sync(sid);
  return (select coalesce(jsonb_agg(x order by x ->> 'rank', x ->> 'shelf'), '[]') from (
    select jsonb_build_object(
      'task_id', f.id, 'shelf', l.code, 'reason', c.reason, 'recount', c.status = 'recount', 'note', c.note,
      'taken_by', case when f.status = 'active' and f.assigned_to <> uid then (select full_name from profiles where id = f.assigned_to) end,
      'mine', f.status = 'active' and f.assigned_to = uid,
      'rank', array_position(array['not_on_shelf', 'excess', 'slow', 'scheduled'], c.reason)) as x
    from floor_tasks f join count_tasks c on c.id = f.ref_id join store_locations l on l.id = c.location_id
    where f.store_id = sid and f.kind = 'count' and f.status <> 'done'
      and not (c.status = 'recount' and c.first_by = uid)) t);  -- you can't recount your own count
end $$;

-- Inventory: pieces on a shelf the system doesn't expect. The bin goes on the shelf-check list to be counted.
create function public.floor_report_excess(p_sku uuid, p_shelf text, p_qty int, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  loc uuid := _shelf_id(sid, p_shelf);
  what text := (select format('%s · %s', p.title, s.size) from skus s join products p on p.id = s.product_id where s.id = p_sku);
begin
  if loc is null or (select kind from store_locations where id = loc) <> 'shelf' then
    perform _fail('SHELF_NOT_FOUND', 'Scan the shelf the extra pieces are on.');
  end if;
  if what is null then
    perform _fail('ITEM_NOT_FOUND', 'Scan the item.');
  end if;
  if p_qty is null or p_qty <= 0 then
    perform _fail('BAD_QTY', 'Enter how many extra pieces you see.');
  end if;
  insert into count_tasks (store_id, location_id, reason, note)
  select sid, loc, 'excess', format('%s extra %s seen%s', p_qty, what, coalesce(': ' || nullif(btrim(p_note), ''), ''))
  where not exists (select 1 from count_tasks where location_id = loc and status <> 'done');
  -- A bin already waiting for a count gets counted anyway: the report doesn't add a second check.
  return jsonb_build_object('shelf', upper(btrim(p_shelf)), 'already_listed', not found, 'me', floor_me());
end $$;

-- Hand in a count from the floor: the same as Store Console's, plus each differing item's expected and counted.
create function public.floor_count_submit(p_task uuid, p_counts jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb := store_count_submit(p_task, p_counts);
begin
  -- A recount is someone else's: hand the floor task back so another person can take it.
  if r ->> 'status' = 'recount' then
    update floor_tasks set status = 'open', assigned_to = null, started_at = null
    where kind = 'count' and ref_id = p_task and status = 'active';
  end if;
  return r || jsonb_build_object('me', floor_me(), 'lines', (
    select coalesce(jsonb_agg(jsonb_build_object('title', p.title, 'size', s.size, 'colour', s.colour,
                                                 'expected', coalesce(c.recount_expected, c.expected),
                                                 'counted', coalesce(c.recount_qty, c.first_qty)) order by p.title, s.size), '[]')
    from count_lines c join skus s on s.id = c.sku_id join products p on p.id = s.product_id
    where c.task_id = p_task and coalesce(c.recount_qty, c.first_qty) <> coalesce(c.recount_expected, c.expected)));
end $$;

-- Same as 20261019000042 apart from adding slow bins.
create or replace function public._make_count_list(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into count_tasks (store_id, location_id, reason)
  select distinct l.store_id, l.id, 'not_on_shelf'
  from shelf_stock ss join store_locations l on l.id = ss.location_id
  where l.store_id = p_store and ss.flagged_at is not null
    and not exists (select 1 from count_tasks t where t.location_id = l.id and t.status <> 'done')
  on conflict do nothing;

  -- Slow bins: pick faces behind 2 or more late picks in the last 7 days.
  insert into count_tasks (store_id, location_id, reason)
  select p_store, l.id, 'slow'
  from store_locations l
  where l.store_id = p_store and l.kind = 'shelf' and l.is_active
    and not exists (select 1 from count_tasks t where t.location_id = l.id and t.status <> 'done')
    and (select count(distinct o.id) from orders o join order_items i on i.order_id = o.id
         join inventory v on v.store_id = p_store and v.sku_id = i.sku_id
         where o.store_id = p_store and o.pick_on_time = false and o.picked_at > now() - interval '7 days'
           and v.bin_code = l.code) >= 2
  on conflict do nothing;

  insert into count_tasks (store_id, location_id, reason)
  select p_store, x.id, 'scheduled' from (
    select l.id,
           coalesce((select max(done_at) from count_tasks t where t.location_id = l.id and t.status = 'done'),
                    l.created_at - interval '1 year') as last,
           exists (select 1 from shelf_stock ss join inventory_movements m on m.sku_id = ss.sku_id
                   where ss.location_id = l.id and ss.qty > 0 and m.store_id = p_store and m.reason = 'dispatch'
                     and m.created_at > now() - interval '7 days') as fast
    from store_locations l
    where l.store_id = p_store and l.kind = 'shelf' and l.is_active
      and exists (select 1 from shelf_stock ss where ss.location_id = l.id and ss.qty > 0)
      and not exists (select 1 from count_tasks t where t.location_id = l.id and t.status <> 'done')
  ) x
  where x.last < now() - case when x.fast then interval '7 days' else interval '30 days' end
  order by x.last, x.id
  limit greatest(coalesce(_cfg('count_daily_shelves')::int, 10)
                 - (select count(*) from count_tasks where store_id = p_store and reason = 'scheduled'
                    and (status <> 'done' or due_on = current_date)), 0)
  on conflict do nothing;
end $$;

-- Same as 20261021000067 apart from naming why a bin is on the list.
create or replace function public._floor_task_json(p_task uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('id', t.id, 'kind', t.kind, 'ref_id', t.ref_id, 'status', t.status, 'started_at', t.started_at,
    'created_at', t.created_at,
    'code', case t.kind
      when 'putaway' then (select sku_code from skus where id = t.ref_id)
      when 'count' then (select l.code from count_tasks c join store_locations l on l.id = c.location_id where c.id = t.ref_id) end,
    'title', case t.kind
      when 'cash' then (select format('Collect cash from %s', coalesce(full_name, 'a rider')) from profiles where id = t.ref_id)
      when 'return' then (select format('Return on %s', o.order_no) from returns r join orders o on o.id = r.order_id where r.id = t.ref_id)
      when 'receiving' then (select format('Shipment from %s', b.name) from inbound_shipments s join brands b on b.id = s.brand_id where s.id = t.ref_id)
      when 'putaway' then (select format('Put away %s', p.title) from skus s join products p on p.id = s.product_id where s.id = t.ref_id)
      else (select format('Count shelf %s', l.code) from count_tasks c join store_locations l on l.id = c.location_id where c.id = t.ref_id) end,
    'detail', case t.kind
      when 'cash' then (select format('%s is back at the store. Count it and enter the total.', coalesce(staff_code, 'The rider'))
                        from profiles where id = t.ref_id)
      when 'return' then (select format('%s piece%s to check and grade', sum(ri.qty), case when sum(ri.qty) = 1 then '' else 's' end)
                          from return_items ri where ri.return_id = t.ref_id)
      when 'receiving' then (select format('%s pieces expected', sum(qty_expected)) from inbound_items where shipment_id = t.ref_id)
      when 'putaway' then (select format('%s · %s · %s waiting', s.size, s.colour, ss.qty) from skus s
                           join shelf_stock ss on ss.sku_id = s.id and ss.location_id = _sys_loc(t.store_id, 'receiving')
                           where s.id = t.ref_id)
      else (select case when c.status = 'recount' then 'Recount: someone else counted it first'
                        else case c.reason when 'not_on_shelf' then 'PNA bin' when 'slow' then 'Slow bin'
                                           when 'excess' then 'Excess bin' else 'Today''s count' end end
            from count_tasks c where c.id = t.ref_id) end,
    'reason', (select c.reason from count_tasks c where c.id = t.ref_id and t.kind = 'count'))
  from floor_tasks t where t.id = p_task
$$;

-- Same as 20261021000069 apart from the mode, what is waiting in each, and offering work by mode.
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
               'items', _store_items_json(o.id, o.store_id)) end,
    'today', jsonb_build_object('online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                                'result', _attendance_result(coalesce(a.online_s, 0)), 'first_in', a.first_in),
    'rules', jsonb_build_object('full_s', round(coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600),
                                'half_s', round(coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600),
                                'auto_break_s', round(coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60)));
end $$;

-- Same as 20261021000069 apart from giving orders to picking mode first.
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
    order by s.mode <> 'picking',  -- picking mode first; anyone free if nobody in picking mode is
             exists (select 1 from floor_tasks t where t.assigned_to = s.picker_id and t.status = 'active'),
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
