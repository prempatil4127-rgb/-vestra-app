-- Vestra Picker, phase 5 (docs/picker-app-plan.pdf): cash collection on the floor.
--
-- A rider holding cash who slides "Back at store" in the rider app (within back_at_store_m of their home store, now
-- 150 m) opens a cash task, offered before any other task to a free person on the floor. A rider already at the store
-- can do the same from their Cash screen. The picker counts the cash blind (they aren't told the amount) and enters
-- what they counted; it's recorded as a store deposit like the counter's. If it's short, the rider still holds the
-- difference and the store manager, assistant manager and rider are told. A deposit made another way (UPI, or at the
-- counter) closes the task.

-- The plan's 150 m, unless someone already changed the setting.
update app_config set value = '150' where key = 'back_at_store_m' and value = '200';

alter table public.floor_tasks drop constraint floor_tasks_kind_check;
alter table public.floor_tasks add constraint floor_tasks_kind_check
  check (kind in ('cash', 'return', 'receiving', 'putaway', 'count'));
comment on column public.floor_tasks.ref_id is 'The return, shipment, count task, item (putaway) or rider (cash).';

-- Picker: the cash they counted from the rider on their cash task.
create function public.floor_cash_collect(p_task uuid, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  t floor_tasks;
  held bigint;
  rider text;
begin
  select * into t from floor_tasks where id = p_task and kind = 'cash' for update;
  if t.id is null or t.status <> 'active' or t.assigned_to is distinct from uid then
    perform _fail('TASK_GONE', 'This cash task isn''t yours any more.');
  end if;
  held := _cash_held(t.ref_id);
  rider := coalesce((select full_name from profiles where id = t.ref_id), 'The rider');
  if p_amount is null or p_amount <= 0 then
    perform _fail('BAD_AMOUNT', 'Enter the cash you counted.');
  end if;
  if p_amount > held then
    perform _fail('TOO_MUCH', format('That''s more than %s should hand in. Count again and give back any of their own money.', rider));
  end if;
  insert into rider_cash (rider_id, kind, amount, store_id, recorded_by) values (t.ref_id, 'deposit_store', p_amount, t.store_id, uid);
  update floor_tasks set status = 'done', done_at = now(), done_by = uid where id = t.id;
  perform _cash_settled(t.ref_id, p_amount);
  if p_amount < held then
    perform _notify(p.id, 'cash_short', 'Rider cash short',
                    format('%s handed in %s of %s at the floor. %s is still with them.', rider, _rs(p_amount), _rs(held),
                           _rs(held - p_amount)), jsonb_build_object('rider_id', t.ref_id))
    from profiles p where p.store_id = t.store_id and p.role in ('store_manager', 'assistant_store_manager');
    perform _notify(t.ref_id, 'cash_short', 'Cash short',
                    format('The store counted %s; you were to hand in %s. Settle the %s left.', _rs(p_amount), _rs(held),
                           _rs(held - p_amount)), '{}');
  end if;
  return jsonb_build_object('collected', p_amount, 'short', held - p_amount, 'me', floor_me());
end $$;

-- Same as 20261021000066 apart from closing cash tasks once the rider holds nothing.
create or replace function public._floor_tasks_sync(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare recv uuid := _sys_loc(p_store, 'receiving');
begin
  perform _make_count_list(p_store);  -- today's shelves to count, as Store Console's Cycle counts page makes them
  update floor_tasks t set status = 'done', done_at = now(), done_by = coalesce(t.assigned_to, auth.uid())
  where t.store_id = p_store and t.status <> 'done' and case t.kind
    when 'cash' then _cash_held(t.ref_id) <= 0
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

-- Same as 20261021000066 apart from describing cash tasks.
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
      else (select case c.status when 'recount' then 'Recount: someone else counted it first' else 'Today''s count' end
            from count_tasks c where c.id = t.ref_id) end)
  from floor_tasks t where t.id = p_task
$$;

-- Same as 20261021000066 apart from offering cash tasks first.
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

-- Same as 20261017000031 apart from opening a cash task for a rider back with cash.
create or replace function public.rider_back_at_store(p_lat float8, p_lng float8) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  dist int;
  max_m int := coalesce(_cfg('back_at_store_m')::int, 200);
begin
  select * into rp from rider_profiles where user_id = uid;
  if rp.returning_since is null and _cash_held(uid) <= 0 then
    return rider_jobs();
  end if;
  select st_distance(_point(p_lat, p_lng), location)::int into dist from stores where id = rp.home_store_id;
  if dist is null or dist > max_m then
    perform _fail('NOT_AT_STORE', format('You''re %s m from the store. Get within %s m first.', coalesce(dist, 0), max_m));
  end if;
  if rp.returning_since is not null then
    update rider_profiles set returning_since = null, last_location = _point(p_lat, p_lng), last_seen_at = now()
    where user_id = uid;
    if rp.is_online then
      perform _redispatch(rp.home_store_id);
    end if;
  end if;
  if _cash_held(uid) > 0 then
    insert into floor_tasks (store_id, kind, ref_id) values (rp.home_store_id, 'cash', uid) on conflict do nothing;
  end if;
  return rider_jobs();
end $$;

-- Same as 20261017000032 apart from saying whether the store has been told the rider is back.
create or replace function public.rider_cash_summary() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  done int := (select count(*) from deliveries where rider_id = uid and status = 'delivered');
  new_upto int := coalesce(_cfg('cash_new_rider_deliveries')::int, 50);
begin
  return jsonb_build_object(
    'rider_id', uid, 'held', _cash_held(uid),
    'at_store', exists (select 1 from floor_tasks where kind = 'cash' and ref_id = uid and status <> 'done'), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid),
    'deliveries', done, 'new_rider', done < new_upto, 'new_rider_deliveries', new_upto,
    'limit_new', coalesce(_cfg('cash_limit_new')::bigint, 50000), 'limit_regular', coalesce(_cfg('cash_limit')::bigint, 100000),
    'store', (select jsonb_build_object('name', s.name, 'address', s.address) from rider_profiles rp
              join stores s on s.id = rp.home_store_id where rp.user_id = uid),
    'recent', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'amount', c.amount, 'status', c.status,
                                                            'order_no', o.order_no, 'at', c.created_at)
                                         order by c.created_at desc), '[]')
               from (select * from rider_cash where rider_id = uid order by created_at desc limit 30) c
               left join orders o on o.id = c.order_id));
end $$;

select public._apply_grants();
