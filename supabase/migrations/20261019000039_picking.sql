-- Store Console phase 1: pickers and the order flow to them.
--
-- Pickers clock in, take breaks and clock out. Each confirmed order is given to one online picker: the one with the
-- fewest open orders (ties: who got an order longest ago), up to picker_max_orders at a time (2). "Online" means
-- clocked in, not on a break, and Store Console open in the last 3 minutes. Orders not started yet go back to the
-- queue when their picker goes offline. Assistant managers and managers can move an order to another picker. Every
-- assignment is in the order timeline. The partner app's store mode keeps working alongside.

insert into app_config (key, value, is_public) values ('picker_max_orders', '2', false) on conflict (key) do nothing;

alter table public.orders
  add column picker_id uuid references public.profiles (id),
  add column picker_assigned_at timestamptz,
  add column packed_by uuid references public.profiles (id);
create index orders_picker_idx on public.orders (picker_id) where status in ('confirmed', 'picking');

create table public.picker_shifts (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  picker_id uuid not null references public.profiles (id),
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  ended_by uuid references public.profiles (id),
  break_since timestamptz,
  break_s int not null default 0
);
create unique index picker_shifts_one_open on public.picker_shifts (picker_id) where ended_at is null;
create index picker_shifts_store_idx on public.picker_shifts (store_id, started_at desc);
alter table public.picker_shifts enable row level security;

-- Roles that pick and pack.
create function public._picker_roles() returns public.user_role[] language sql immutable as $$
  select array['store_staff', 'assistant_store_manager', 'store_manager']::user_role[]
$$;

create function public._picker_open(p_picker uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from orders where picker_id = p_picker and status in ('confirmed', 'picking')
$$;

-- Clocked in, not on a break, and Store Console open in the last 3 minutes, at this store.
create function public._picker_online(p_picker uuid, p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from picker_shifts s join profiles p on p.id = s.picker_id
                 where s.picker_id = p_picker and s.store_id = p_store and s.ended_at is null and s.break_since is null
                   and p.store_id = p_store and p.role = any (_picker_roles())
                   and p.last_active_at > now() - interval '3 minutes')
$$;

-- Hands waiting orders to online pickers, oldest order first. Orders not started yet go back from pickers who went
-- offline first.
create function public._assign_pickers(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  maxn int := coalesce(_cfg('picker_max_orders')::int, 2);
  o record;
  pick uuid;
begin
  update orders set picker_id = null, picker_assigned_at = null
  where store_id = p_store and status = 'confirmed' and picker_id is not null and not _picker_online(picker_id, p_store);

  for o in select id, order_no from orders where store_id = p_store and status = 'confirmed' and picker_id is null
           order by confirmed_at nulls last, placed_at for update skip locked loop
    select s.picker_id into pick
    from picker_shifts s
    where s.store_id = p_store and s.ended_at is null and _picker_online(s.picker_id, p_store)
      and _picker_open(s.picker_id) < maxn
    order by _picker_open(s.picker_id),
             (select max(picker_assigned_at) from orders where picker_id = s.picker_id) nulls first
    limit 1;
    exit when pick is null;
    update orders set picker_id = pick, picker_assigned_at = now() where id = o.id;
    perform _notify(pick, 'pick_assigned', 'New order to pick', o.order_no || ' is yours.', jsonb_build_object('order_id', o.id));
  end loop;
end $$;

-- A new order to pick, or a picker with room for one more: hand out orders.
create function public._orders_assign_pickers() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if (new.status = 'confirmed' and new.picker_id is null)
     or (tg_op = 'UPDATE' and old.status in ('confirmed', 'picking') and new.status not in ('confirmed', 'picking')) then
    perform _assign_pickers(new.store_id);
  end if;
  return null;
end $$;

create trigger orders_assign_pickers after insert or update of status on public.orders
for each row execute function public._orders_assign_pickers();

create function public._orders_picker_event() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.picker_id is not null then
    perform _order_event(new.id, 'picker_assigned', jsonb_build_object(
      'picker_id', new.picker_id, 'name', (select full_name from profiles where id = new.picker_id)));
  else
    perform _order_event(new.id, 'picker_released', jsonb_build_object('picker_id', old.picker_id));
  end if;
  return null;
end $$;

create trigger orders_picker_event after update of picker_id on public.orders
for each row when (new.picker_id is distinct from old.picker_id) execute function public._orders_picker_event();

-- Same as 20261008000004 apart from letting assistant managers pick and pack too.
create or replace function public._store_order(p_order uuid) returns public.orders
language plpgsql security definer set search_path = public, extensions as $$
declare o orders;
begin
  perform _require(_picker_roles());
  select * into o from orders where id = p_order and store_id = my_store_id();
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'This order isn''t for your store.');
  end if;
  return o;
end $$;

-- Picker ------------------------------------------------------------------------------------------------------------

-- The picker's screen: their shift, their orders (pick list in shelf order) and today's numbers. Calling it also
-- marks them active (the app calls it every few seconds) and hands out waiting orders.
create function public.picker_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  sh picker_shifts;
begin
  update profiles set last_active_at = now() where id = uid;
  perform _assign_pickers(sid);
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  return jsonb_build_object(
    'shift', case when sh.id is not null then jsonb_build_object(
               'started_at', sh.started_at, 'on_break', sh.break_since is not null, 'break_since', sh.break_since,
               'break_s', sh.break_s) end,
    'max_orders', coalesce(_cfg('picker_max_orders')::int, 2),
    'orders', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
                 'try_at_door', o.try_at_door, 'assigned_at', o.picker_assigned_at, 'eta_at', o.eta_at,
                 'items', _store_items_json(o.id, sid)) order by o.picker_assigned_at), '[]')
               from orders o where o.picker_id = uid and o.status in ('confirmed', 'picking')),
    'today', _picker_today(uid));
end $$;

create function public._picker_today(p_picker uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('packed', count(*), 'avg_pick_s', round(avg(extract(epoch from packed - picking)))::int)
  from (select o.id,
               (select min(at) from order_events e where e.order_id = o.id and e.kind = 'picking') as picking,
               (select min(at) from order_events e where e.order_id = o.id and e.kind = 'packed') as packed
        from orders o
        where o.packed_by = p_picker and o.placed_at >= _today_ist()) t
$$;

-- in, out, break, back. Out and break hand back orders not started; an order being picked must be finished or
-- moved by a manager first.
create function public.picker_clock(p_action text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  sh picker_shifts;
  busy text;
begin
  update profiles set last_active_at = now() where id = uid;
  select * into sh from picker_shifts where picker_id = uid and ended_at is null for update;
  if p_action = 'in' then
    if sh.id is null then
      insert into picker_shifts (store_id, picker_id) values (sid, uid);
    end if;
  elsif p_action in ('out', 'break', 'back') then
    if sh.id is null then
      perform _fail('NOT_CLOCKED_IN', 'Clock in first.');
    end if;
    if p_action in ('out', 'break') then
      select order_no into busy from orders where picker_id = uid and status = 'picking' limit 1;
      if busy is not null then
        perform _fail('PICKING_IN_PROGRESS', format('Finish packing %s first, or ask your manager to move it.', busy));
      end if;
      update orders set picker_id = null, picker_assigned_at = null where picker_id = uid and status = 'confirmed';
    end if;
    update picker_shifts set
      break_since = case p_action when 'break' then coalesce(break_since, now()) else null end,
      break_s = break_s + case when p_action in ('back', 'out') and break_since is not null
                               then extract(epoch from now() - break_since)::int else 0 end,
      ended_at = case when p_action = 'out' then now() end
    where id = sh.id;
  else
    perform _fail('BAD_ACTION', 'Unknown action.');
  end if;
  perform _assign_pickers(sid);
  return picker_jobs();
end $$;

create function public._my_pick(p_order uuid) returns public.orders
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _store_order(p_order);
begin
  if o.picker_id is distinct from auth.uid() then
    perform _fail('NOT_YOUR_ORDER', 'This order was given to someone else. Pull down to refresh.');
  end if;
  return o;
end $$;

create function public.picker_start(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _my_pick(p_order);
begin
  perform store_start_picking(o.id);
  return picker_jobs();
end $$;

-- Every piece scanned: packed, by this picker. The scan check is store_mark_packed's.
create function public.picker_pack(p_order uuid, p_scanned text[]) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _my_pick(p_order);
begin
  update orders set packed_by = auth.uid() where id = o.id;
  perform store_mark_packed(o.id, p_scanned);
  return jsonb_build_object('order_no', o.order_no, 'delivery_mode', o.delivery_mode, 'try_at_door', o.try_at_door,
                            'jobs', picker_jobs());
end $$;

-- Managers ----------------------------------------------------------------------------------------------------------

-- The live board: orders by stage, pickers, riders and alerts, for this store only. Every store role can see it.
create function public.store_board() returns jsonb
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
                 'items', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
                 'rider', (select jsonb_build_object('name', coalesce(p.full_name, 'Rider'), 'status', d.status)
                           from deliveries d join profiles p on p.id = coalesce(d.rider_id, d.offered_to)
                           where d.order_id = o.id)) order by o.confirmed_at nulls last, o.placed_at), '[]')
               from orders o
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
    'sla', _sla_live_json(sid),
    'max_orders', coalesce(_cfg('picker_max_orders')::int, 2));
end $$;

-- Move an order to another picker (or back to the queue with null). Shows in the order's timeline with who did it.
create function public.store_move_order(p_order uuid, p_picker uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  o orders := _store_order(p_order);
begin
  if o.status not in ('confirmed', 'picking') then
    perform _fail('BAD_STATUS', 'Only orders waiting or being picked can move.');
  end if;
  if p_picker is not null and not exists (select 1 from picker_shifts s join profiles p on p.id = s.picker_id
                                          where s.picker_id = p_picker and s.ended_at is null and s.store_id = o.store_id
                                            and p.store_id = o.store_id) then
    perform _fail('PICKER_NOT_CLOCKED_IN', 'Pick someone clocked in at this store.');
  end if;
  if p_picker is not distinct from o.picker_id then
    perform _fail('SAME_PICKER', 'This order is already with them.');
  end if;
  update orders set picker_id = p_picker, picker_assigned_at = case when p_picker is not null then now() end where id = o.id;
  if p_picker is not null then
    perform _notify(p_picker, 'pick_assigned', 'Order moved to you', o.order_no || ' is yours now.', jsonb_build_object('order_id', o.id));
  end if;
  if o.picker_id is not null then
    perform _notify(o.picker_id, 'pick_moved', format('%s moved', o.order_no),
                    'Your manager gave it to someone else.', jsonb_build_object('order_id', o.id));
  end if;
  if p_picker is null then
    perform _assign_pickers(o.store_id);
  end if;
  return store_board();
end $$;

-- End a picker's shift for them (they forgot to clock out, or left). Orders being picked must be moved first.
create function public.store_clock_out_picker(p_picker uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sh picker_shifts;
  busy text;
begin
  select * into sh from picker_shifts where picker_id = p_picker and ended_at is null and store_id = my_store_id() for update;
  if sh.id is null then
    perform _fail('NOT_CLOCKED_IN', 'They aren''t clocked in.');
  end if;
  select order_no into busy from orders where picker_id = p_picker and status = 'picking' limit 1;
  if busy is not null then
    perform _fail('PICKING_IN_PROGRESS', format('Move %s to someone else first.', busy));
  end if;
  update orders set picker_id = null, picker_assigned_at = null where picker_id = p_picker and status = 'confirmed';
  update picker_shifts set ended_at = now(), ended_by = uid,
    break_s = break_s + coalesce(extract(epoch from now() - break_since)::int, 0), break_since = null
  where id = sh.id;
  perform _assign_pickers(sh.store_id);
  return store_board();
end $$;

-- Server, every few seconds: hand out waiting orders, including ones held by pickers who went offline.
create function public.picker_check() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare s record; n int := 0;
begin
  for s in select distinct store_id from orders where status = 'confirmed' loop
    perform _assign_pickers(s.store_id);
    n := n + 1;
  end loop;
  return jsonb_build_object('stores', n);
end $$;

-- Same as 20261017000032 with picker_check kept for the server.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' loop
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

select public._apply_grants();
