-- Store Console phase 3: cycle counts.
--
-- Each day a store gets a list of shelves to count: shelves a picker found an item missing from (the same day), then
-- shelves not counted for a while (a week for shelves holding items that sold in the last week, a month otherwise),
-- up to count_daily_shelves a day. Counts are blind: the counter scans what is on the shelf without seeing the
-- expected numbers. A mismatch needs a recount by someone else; if the recount still differs, the difference waits
-- for approval: the assistant manager for small ones (count_small_pieces and count_small_paise), the store manager
-- for any. Stock changes only on approval, and every change is logged.

insert into app_config (key, value, is_public) values
  ('count_daily_shelves', '10', false), ('count_small_pieces', '5', false), ('count_small_paise', '200000', false)
on conflict (key) do nothing;

create table public.count_tasks (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  location_id uuid not null references public.store_locations (id),
  reason text not null check (reason in ('scheduled', 'not_on_shelf')),
  status text not null default 'open' check (status in ('open', 'recount', 'review', 'done')),
  due_on date not null default current_date,
  counting_by uuid references public.profiles (id),
  counting_since timestamptz,
  first_by uuid references public.profiles (id),
  first_at timestamptz,
  recount_by uuid references public.profiles (id),
  recount_at timestamptz,
  outcome text check (outcome in ('matched', 'recount_matched', 'approved')),
  decided_by uuid references public.profiles (id),
  done_at timestamptz,
  created_at timestamptz not null default now()
);
create unique index count_tasks_one_open on public.count_tasks (location_id) where status <> 'done';
create index count_tasks_store_idx on public.count_tasks (store_id, status, due_on);
alter table public.count_tasks enable row level security;

create table public.count_lines (
  task_id uuid not null references public.count_tasks (id),
  sku_id uuid not null references public.skus (id),
  expected int not null,  -- on the shelf when the first count was handed in
  first_qty int not null,
  recount_expected int,   -- on the shelf when the recount was handed in
  recount_qty int,
  primary key (task_id, sku_id)
);
alter table public.count_lines enable row level security;

-- Same as 20261019000041 apart from leaving locations alone for approved counts, which set the shelf themselves.
create or replace function public._inventory_locations() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  delta int := new.on_hand - case when tg_op = 'INSERT' then 0 else old.on_hand end;
  dispatch boolean := current_setting('vestra.stock_from', true) = 'packed';
begin
  if current_setting('vestra.stock_from', true) = 'count' then
    return null;
  end if;
  if delta > 0 then
    perform _loc_move(new.store_id, new.sku_id, null, _sys_loc(new.store_id, 'receiving'), delta, 'stock_in');
  elsif delta < 0 then
    perform _loc_take(new.store_id, new.sku_id, -delta,
                      array[_sys_loc(new.store_id, case when dispatch then 'packed' else 'receiving' end)],
                      null, case when dispatch then 'dispatch' else 'stock_out' end);
  end if;
  return null;
end $$;

-- Adds today's shelves to the count list. Called whenever someone opens it, so there's no job to schedule.
create function public._make_count_list(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into count_tasks (store_id, location_id, reason)
  select distinct l.store_id, l.id, 'not_on_shelf'
  from shelf_stock ss join store_locations l on l.id = ss.location_id
  where l.store_id = p_store and ss.flagged_at is not null
    and not exists (select 1 from count_tasks t where t.location_id = l.id and t.status <> 'done')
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

create function public._count_task(p_task uuid) returns public.count_tasks
language plpgsql security definer set search_path = public, extensions as $$
declare t count_tasks;
begin
  select * into t from count_tasks where id = p_task and store_id = my_store_id() for update;
  if t.id is null then
    perform _fail('COUNT_NOT_FOUND', 'This count isn''t on your store''s list.');
  end if;
  return t;
end $$;

-- Pieces and value a count is off by, and whether an assistant manager may approve it.
create function public._count_diff(p_task uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('pieces', p, 'value', v,
                            'small', p <= coalesce(_cfg('count_small_pieces')::int, 5)
                                     and v <= coalesce(_cfg('count_small_paise')::bigint, 200000))
  from (select coalesce(sum(abs(c.recount_qty - c.recount_expected)), 0)::int as p,
               coalesce(sum(abs(c.recount_qty - c.recount_expected) * s.price), 0)::bigint as v
        from count_lines c join skus s on s.id = c.sku_id where c.task_id = p_task) x
$$;

-- What share of first counts matched the shelf, over the last 30 days, and the shelves that miss most.
create function public._count_accuracy(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with lines as (
    select l.code, c.expected = c.first_qty as ok
    from count_lines c join count_tasks t on t.id = c.task_id join store_locations l on l.id = t.location_id
    where t.store_id = p_store and t.status = 'done' and t.done_at > now() - interval '30 days'
  )
  select jsonb_build_object(
    'lines', (select count(*) from lines),
    'matched', (select count(*) filter (where ok) from lines),
    'worst', (select coalesce(jsonb_agg(jsonb_build_object('shelf', code, 'lines', n, 'missed', missed)
                                        order by missed desc, code), '[]')
              from (select code, count(*) as n, count(*) filter (where not ok) as missed from lines
                    group by code having count(*) filter (where not ok) > 0 order by 3 desc, 1 limit 5) w))
$$;

create function public._count_finish(p_task uuid, p_outcome text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  update count_tasks set status = 'done', outcome = p_outcome, done_at = now(), counting_by = null, counting_since = null
  where id = p_task;
  update shelf_stock set flagged_at = null, flagged_by = null
  where location_id = (select location_id from count_tasks where id = p_task) and flagged_at is not null;
end $$;

-- The count list, the differences waiting for approval, and accuracy.
create function public.store_counts() returns jsonb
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
                   'id', t.id, 'shelf', l.code, 'reason', t.reason, 'status', t.status, 'due_on', t.due_on,
                   'counting', case when t.counting_since > now() - interval '20 minutes'
                                    then (select full_name from profiles where id = t.counting_by) end,
                   'can_count', t.status = 'open' or t.first_by is distinct from uid)
                 order by t.status = 'recount' desc, t.reason = 'not_on_shelf' desc, t.due_on, l.code), '[]')
                 from count_tasks t join store_locations l on l.id = t.location_id
                 where t.store_id = sid and t.status in ('open', 'recount')),
    'review', case when boss then (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', t.id, 'shelf', l.code,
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

-- Start (or restart) counting a shelf. The items listed are what should be there, without how many.
create function public.store_count_start(p_task uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  t count_tasks := _count_task(p_task);
begin
  if t.status not in ('open', 'recount') then
    perform _fail('COUNT_CLOSED', 'This shelf doesn''t need counting now.');
  end if;
  if t.status = 'recount' and t.first_by = uid then
    perform _fail('RECOUNT_BY_SOMEONE_ELSE', 'You did the first count. Someone else does the recount.');
  end if;
  if t.counting_by <> uid and t.counting_since > now() - interval '20 minutes' then
    perform _fail('BEING_COUNTED', format('%s is counting this shelf.', (select full_name from profiles where id = t.counting_by)));
  end if;
  update count_tasks set counting_by = uid, counting_since = now() where id = t.id;
  return jsonb_build_object(
    'id', t.id, 'status', t.status, 'shelf', (select code from store_locations where id = t.location_id),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                'sku_code', s.sku_code, 'barcode', s.barcode) order by p.title, s.size), '[]')
              from skus s join products p on p.id = s.product_id
              where s.id in (select sku_id from shelf_stock where location_id = t.location_id and (qty > 0 or flagged_at is not null)
                             union select sku_id from count_lines where task_id = t.id)));
end $$;

-- Hand in a count: [{sku_id, qty}] for everything found on the shelf; items not listed count as none.
-- shortcut: the expected number is the shelf's at hand-in time, so a pick from the shelf mid-count shows as a
-- difference and goes to a recount; lock shelves while counting if that happens often.
create function public.store_count_submit(p_task uuid, p_counts jsonb) returns jsonb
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
  return jsonb_build_object('status', (select status from count_tasks where id = t.id));
end $$;

-- Approve a difference (stock and the shelf change to the recount), or reject it (the shelf is counted again).
create function public.store_count_decide(p_task uuid, p_approve boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  t count_tasks := _count_task(p_task);
  x record;
begin
  if t.status <> 'review' then
    perform _fail('COUNT_CLOSED', 'This count isn''t waiting for approval.');
  end if;
  if (select role from profiles where id = uid) <> 'store_manager' and not (_count_diff(t.id) ->> 'small')::boolean then
    perform _fail('NEEDS_MANAGER', 'This difference is too big for an assistant manager. The store manager approves it.');
  end if;
  if not coalesce(p_approve, false) then
    update count_lines set recount_qty = null, recount_expected = null where task_id = t.id;
    update count_tasks set status = 'recount', recount_by = null, recount_at = null where id = t.id;
    return store_counts();
  end if;

  perform set_config('vestra.stock_from', 'count', true);
  for x in select c.sku_id, c.recount_qty - c.recount_expected as d,
                  coalesce((select qty from shelf_stock where location_id = t.location_id and sku_id = c.sku_id), 0) as here,
                  v.on_hand, v.reserved
           from count_lines c left join inventory v on v.store_id = t.store_id and v.sku_id = c.sku_id
           where c.task_id = t.id and c.recount_qty <> c.recount_expected loop
    if x.here + x.d < 0 then
      perform _fail('SHELF_CHANGED', 'Stock on this shelf changed since the recount. Reject it to count again.');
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
  return store_counts();
end $$;

select public._apply_grants();
