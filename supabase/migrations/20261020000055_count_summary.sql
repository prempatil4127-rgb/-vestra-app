-- Store variance, phase 3: loss and gain. Handing in a count shows the counter how many pieces and how much money the
-- shelf is short (loss) and over (gain) against the system, as totals only, so the count stays blind while scanning.
-- The approval list shows the same, with the count's CC ID and its variance's VAR ID.

create function public._count_summary(p_task uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'loss_pieces', coalesce(sum(-d) filter (where d < 0), 0), 'loss_value', coalesce(sum(-d * price) filter (where d < 0), 0),
    'gain_pieces', coalesce(sum(d) filter (where d > 0), 0), 'gain_value', coalesce(sum(d * price) filter (where d > 0), 0))
  from (select coalesce(c.recount_qty, c.first_qty) - coalesce(c.recount_expected, c.expected) as d, s.price
        from count_lines c join skus s on s.id = c.sku_id where c.task_id = p_task) x
$$;

-- Same as 20261019000042 apart from the IDs and loss and gain.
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
                   'can_approve', manager or (_count_diff(t.id) ->> 'small')::boolean,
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

-- Same as 20261019000042 apart from returning the ID and loss and gain.
create or replace function public.store_count_submit(p_task uuid, p_counts jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  t count_tasks := _count_task(p_task);
begin
  if t.counting_by is distinct from uid or t.status not in ('open', 'recount') then
    perform _fail('NOT_COUNTING', 'Start counting this shelf first.');
  end if;
  if jsonb_typeof(p_counts) <> 'array'
     or exists (select 1 from jsonb_to_recordset(p_counts) as x(sku_id uuid, qty int)
                where x.qty is null or x.qty < 0 or not exists (select 1 from skus where id = x.sku_id)) then
    perform _fail('BAD_COUNT', 'Every count needs an item and a number of 0 or more.');
  end if;

  create temp table counted on commit drop as
  select coalesce(f.sku_id, s.sku_id) as sku_id, coalesce(f.qty, 0) as qty, coalesce(s.qty, 0) as shelf
  from (select x.sku_id, sum(x.qty)::int as qty from jsonb_to_recordset(p_counts) as x(sku_id uuid, qty int) group by 1) f
  full join (select sku_id, qty from shelf_stock where location_id = t.location_id
             and (qty > 0 or flagged_at is not null or sku_id in (select sku_id from count_lines where task_id = t.id))) s
    on s.sku_id = f.sku_id;

  if t.status = 'open' then
    insert into count_lines (task_id, sku_id, expected, first_qty) select t.id, sku_id, shelf, qty from counted;
    update count_tasks set first_by = uid, first_at = now(), counting_by = null, counting_since = null,
                           status = case when exists (select 1 from counted where qty <> shelf) then 'recount' else status end
    where id = t.id;
    if not exists (select 1 from counted where qty <> shelf) then
      perform _count_finish(t.id, 'matched');
    end if;
  else
    insert into count_lines (task_id, sku_id, expected, first_qty, recount_expected, recount_qty)
    select t.id, sku_id, 0, 0, shelf, qty from counted
    on conflict (task_id, sku_id) do update set recount_expected = excluded.recount_expected, recount_qty = excluded.recount_qty;
    update count_lines set recount_expected = 0, recount_qty = 0
    where task_id = t.id and sku_id not in (select sku_id from counted);
    update count_tasks set recount_by = uid, recount_at = now(), counting_by = null, counting_since = null,
                           status = case when exists (select 1 from counted where qty <> shelf) then 'review' else status end
    where id = t.id;
    if not exists (select 1 from counted where qty <> shelf) then
      perform _count_finish(t.id, 'recount_matched');
    end if;
  end if;
  drop table counted;
  return jsonb_build_object('status', (select status from count_tasks where id = t.id), 'code', t.code,
                            'summary', _count_summary(t.id));
end $$;

select public._apply_grants();
