-- Store variance, phase 4: approve, decline or count again. A difference that survives the recount waits for the store
-- manager or assistant store manager, either of whom decides any size (the small-difference limit for assistant
-- managers goes). Approve changes stock to the recount. Decline keeps the system's stock and closes the count and its
-- variance as declined, with a reason. Count again sends the shelf back for another recount. Every decision, with its
-- note, lands in the variance's history.

alter table public.count_tasks drop constraint count_tasks_outcome_check;
alter table public.count_tasks add constraint count_tasks_outcome_check
  check (outcome in ('matched', 'recount_matched', 'approved', 'declined'));


-- Same as 20261020000054 apart from declined counts, and taking a VAR number only for a new variance.
create or replace function public._count_variance(p_task uuid, p_event text, p_at timestamptz default now()) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  t count_tasks;
  vid uuid;
begin
  select * into t from count_tasks where id = p_task;
  select id into vid from variances where count_task_id = t.id;
  if vid is null then
    insert into variances (code, store_id, source, count_task_id, location_id, raised_by, created_at)
    values (_store_number(t.store_id, 'VAR'), t.store_id, 'cycle_count', t.id, t.location_id, t.first_by, p_at)
    returning id into vid;
  end if;

  delete from variance_lines where variance_id = vid;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, c.sku_id, coalesce(c.recount_expected, c.expected), coalesce(c.recount_qty, c.first_qty), s.price,
         round(s.price * (1 - b.commission_pct / 100))
  from count_lines c join skus s on s.id = c.sku_id join products p on p.id = s.product_id join brands b on b.id = p.brand_id
  where c.task_id = t.id;

  update variances v set
    status = case t.outcome when 'approved' then 'approved' when 'declined' then 'declined' when 'matched' then 'auto_approved'
                            when 'recount_matched' then 'auto_approved' else 'pending' end,
    decided_by = case when t.status = 'done' then t.decided_by end,
    decided_at = case when t.status = 'done' then p_at end,
    loss_pieces = x.lp, loss_value = x.lv, loss_cost = x.lc, gain_pieces = x.gp, gain_value = x.gv, gain_cost = x.gc
  from (select coalesce(sum(-change) filter (where change < 0), 0) as lp,
               coalesce(sum(-change * unit_price) filter (where change < 0), 0) as lv,
               coalesce(sum(-change * unit_cost) filter (where change < 0), 0) as lc,
               coalesce(sum(change) filter (where change > 0), 0) as gp,
               coalesce(sum(change * unit_price) filter (where change > 0), 0) as gv,
               coalesce(sum(change * unit_cost) filter (where change > 0), 0) as gc
        from variance_lines where variance_id = vid) x
  where v.id = vid;

  insert into variance_events (variance_id, kind, by_user, created_at)
  values (vid, p_event, case p_event when 'approved' then t.decided_by when 'declined' then t.decided_by when 'raised' then t.recount_by
                                     when 'recounted' then t.recount_by when 'auto_approved' then null end, p_at);
end $$;

-- Same as 20261020000054 apart from declined counts.
create or replace function public._count_status_variance() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.status = 'review' then
    perform _count_variance(new.id, case when exists (select 1 from variances where count_task_id = new.id)
                                         then 'recounted' else 'raised' end);
  elsif new.status = 'done' and new.outcome is not null then
    perform _count_variance(new.id, case when new.outcome in ('approved', 'declined') then new.outcome else 'auto_approved' end);
  elsif old.status = 'review' and new.status = 'recount' then
    insert into variance_events (variance_id, kind, by_user)
    select id, 'count_again', auth.uid() from variances where count_task_id = new.id;
  end if;
  return null;
end $$;

-- Same as 20261020000055 apart from either manager deciding any difference.
create or replace function public.store_counts() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  boss boolean := (select role from profiles where id = uid) in ('assistant_store_manager', 'store_manager');
  manager boolean := (select role from profiles where id = uid) = 'store_manager';
begin
  perform _make_count_list(sid);
  return jsonb_build_object(
    'to_count', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', t.id, 'code', t.code, 'shelf', l.code, 'reason', t.reason, 'status', t.status, 'due_on', t.due_on,
                   'counting', case when t.counting_since > now() - interval '20 minutes'
                                    then (select full_name from profiles where id = t.counting_by) end,
                   'can_count', t.status = 'open' or t.first_by is distinct from uid)
                 order by t.status = 'recount' desc, t.reason = 'not_on_shelf' desc, t.due_on, l.code), '[]')
                 from count_tasks t join store_locations l on l.id = t.location_id
                 where t.store_id = sid and t.status in ('open', 'recount')),
    'review', case when boss then (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', t.id, 'code', t.code, 'shelf', l.code, 'summary', _count_summary(t.id),
                   'variance', (select code from variances where count_task_id = t.id),
                   'first_by', (select full_name from profiles where id = t.first_by),
                   'recount_by', (select full_name from profiles where id = t.recount_by),
                   'diff', _count_diff(t.id),
                   'can_approve', true,
                   'lines', (select jsonb_agg(jsonb_build_object(
                               'title', p.title, 'size', s.size, 'colour', s.colour, 'sku_code', s.sku_code,
                               'expected', c.recount_expected, 'first', c.first_qty, 'recount', c.recount_qty,
                               'diff', c.recount_qty - c.recount_expected) order by p.title, s.size)
                             from count_lines c join skus s on s.id = c.sku_id join products p on p.id = s.product_id
                             where c.task_id = t.id and c.recount_qty <> c.recount_expected))
                 order by t.recount_at), '[]')
                 from count_tasks t join store_locations l on l.id = t.location_id
                 where t.store_id = sid and t.status = 'review') else '[]'::jsonb end,
    'done_today', (select count(*) from count_tasks where store_id = sid and status = 'done' and done_at::date = current_date),
    'accuracy', _count_accuracy(sid));
end $$;

drop function public.store_count_decide(uuid, boolean);

-- Decide a difference waiting for approval: 'approve' (stock and the shelf change to the recount), 'decline' (stock
-- stays, a note is required) or 'count_again' (the shelf is recounted). The note goes into the variance's history.
create function public.store_count_decide(p_task uuid, p_action text, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  t count_tasks := _count_task(p_task);
  why text := nullif(btrim(p_note), '');
  x record;
begin
  if t.status <> 'review' then
    perform _fail('COUNT_CLOSED', 'This count isn''t waiting for approval.');
  end if;
  if p_action is null or p_action not in ('approve', 'decline', 'count_again') then
    perform _fail('BAD_ACTION', 'Approve, decline or count again.');
  end if;
  if p_action = 'decline' and why is null then
    perform _fail('NOTE_NEEDED', 'Say why you''re declining it.');
  end if;

  if p_action = 'count_again' then
    update count_lines set recount_qty = null, recount_expected = null where task_id = t.id;
    update count_tasks set status = 'recount', recount_by = null, recount_at = null where id = t.id;
  elsif p_action = 'decline' then
    update count_tasks set decided_by = uid where id = t.id;
    perform _count_finish(t.id, 'declined');
  else
    perform set_config('vestra.stock_from', 'count', true);
    for x in select c.sku_id, c.recount_qty - c.recount_expected as d,
                    coalesce((select qty from shelf_stock where location_id = t.location_id and sku_id = c.sku_id), 0) as here,
                    v.on_hand, v.reserved
             from count_lines c left join inventory v on v.store_id = t.store_id and v.sku_id = c.sku_id
             where c.task_id = t.id and c.recount_qty <> c.recount_expected loop
      if x.here + x.d < 0 then
        perform _fail('SHELF_CHANGED', 'Stock on this shelf changed since the recount. Count it again.');
      end if;
      if coalesce(x.on_hand, 0) + x.d < coalesce(x.reserved, 0) then
        perform _fail('RESERVED_STOCK', 'Orders are waiting for some of these pieces. Pack or cancel them first, then approve.');
      end if;
      update inventory set on_hand = on_hand + x.d where store_id = t.store_id and sku_id = x.sku_id;
      if not found then
        insert into inventory (store_id, sku_id, on_hand) values (t.store_id, x.sku_id, x.d);
      end if;
      perform _loc_move(t.store_id, x.sku_id, case when x.d < 0 then t.location_id end,
                        case when x.d > 0 then t.location_id end, abs(x.d), 'count', t.id);
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (t.store_id, x.sku_id, x.d, 'adjust', t.id, uid);
    end loop;
    perform set_config('vestra.stock_from', '', true);
    update count_tasks set decided_by = uid where id = t.id;
    perform _count_finish(t.id, 'approved');
  end if;

  if why is not null then
    update variances set note = why where count_task_id = t.id and p_action <> 'count_again';
    update variance_events set note = why
    where id = (select max(e.id) from variance_events e join variances v on v.id = e.variance_id where v.count_task_id = t.id);
  end if;
  return store_counts();
end $$;

select public._apply_grants();
