-- Audit fixes: the picker poll stops rebuilding the count list every few seconds, rider cash can't be taken twice
-- at the same moment, and the poll writes "last active" once a minute instead of every poll.
--
-- 1. Every picker phone polls about every 4 seconds, and each poll ran _make_count_list: a scan of every shelf and a
--    week of stock movements, for a list that changes about once a day. The poll now runs it at most once every
--    10 minutes per store (stores.count_list_at, claimed atomically so polls don't race). Store Console's Cycle
--    counts page still builds the list on demand, as before.
-- 2. Taking a rider's cash on the floor (floor_cash_collect) and at the counter (store_take_cash) both check "no
--    more than the rider holds" and then record the deposit. Two at the same moment could both pass and leave the
--    rider holding less than nothing. Both now lock the rider's row first, so the second waits and sees the first.
-- 3. floor_jobs refreshed profiles.last_active_at on every poll; once a minute is enough for the 3-minute
--    "app closed" check.

alter table public.stores add column count_list_at timestamptz;

-- Same as 20261021000067 apart from running _make_count_list at most every 10 minutes per store.
create or replace function public._floor_tasks_sync(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare recv uuid := _sys_loc(p_store, 'receiving');
begin
  -- Today's shelves to count, as Store Console's Cycle counts page makes them; at most every 10 minutes per store.
  update stores set count_list_at = now()
  where id = p_store and (count_list_at is null or count_list_at < now() - interval '10 minutes');
  if found then
    perform _make_count_list(p_store);
  end if;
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

-- Same as 20261021000067 apart from locking the rider while their cash is taken.
create or replace function public.floor_cash_collect(p_task uuid, p_amount bigint) returns jsonb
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
  perform 1 from rider_profiles where user_id = t.ref_id for update;  -- one cash take per rider at a time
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

-- Same as 20261019000043 apart from locking the rider while their cash is taken.
create or replace function public.store_take_cash(p_rider uuid, p_amount bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator', 'ops', 'admin']::user_role[]);
  home uuid := (select home_store_id from rider_profiles where user_id = p_rider);
begin
  if home is null or (not is_ops() and home is distinct from my_store_id()) then
    perform _fail('RIDER_NOT_FOUND', 'This rider isn''t at your store.');
  end if;
  perform 1 from rider_profiles where user_id = p_rider for update;  -- one cash take per rider at a time
  if p_amount is null or p_amount <= 0 or p_amount > _cash_held(p_rider) then
    perform _fail('BAD_AMOUNT', format('Take up to %s, the cash this rider holds.', _rs(_cash_held(p_rider))));
  end if;
  insert into rider_cash (rider_id, kind, amount, store_id, recorded_by) values (p_rider, 'deposit_store', p_amount, home, uid);
  perform _cash_settled(p_rider, p_amount);
  return jsonb_build_object('held', _cash_held(p_rider));
end $$;

-- Same as 20261020000064 apart from writing last_active_at at most once a minute.
create or replace function public.floor_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles());
begin
  update profiles set last_active_at = now()
  where id = uid and (last_active_at is null or last_active_at < now() - interval '1 minute');
  perform _assign_pickers(my_store_id());
  return floor_me();
end $$;

select public._apply_grants();
