-- Store variance, phase 1: the database (docs/variance-plan.md).
--
-- A variance is any change between what the system holds and what is really there: a cycle count's difference, damage
-- (on the shelf, at receiving, on returns, by a picker or rider) or a piece missing at pick. Each has a store-wise ID
-- (VAR-BAN01-000123), its items, and a history of every step. Each cycle count gets one too (CC-BAN01-000045) and
-- exactly one variance, which a count with no difference closes as auto-approved. Picker and rider damage can charge
-- the person a deduction, which they may dispute once.
--
-- Counts feed variances from a trigger on their status, so the count functions stay as they are; the other sources
-- come with the screens that raise them (phase 5).

insert into app_config (key, value, is_public) values ('damage_deduction_pct', '50', false)
on conflict (key) do nothing;

-- Running numbers per store and kind (VAR, CC).
create table public.store_numbers (
  store_id uuid not null references public.stores (id),
  kind text not null,
  last int not null,
  primary key (store_id, kind)
);
alter table public.store_numbers enable row level security;

-- PNQ-BAN-01 -> VAR-BAN01-000001.
create function public._store_number(p_store uuid, p_kind text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  insert into store_numbers (store_id, kind, last) values (p_store, p_kind, 1)
  on conflict (store_id, kind) do update set last = store_numbers.last + 1
  returning last into n;
  return format('%s-%s-%s', p_kind,
                (select replace(regexp_replace(code, '^[^-]+-', ''), '-', '') from stores where id = p_store),
                lpad(n::text, 6, '0'));
end $$;

alter table public.count_tasks add column code text unique;

create function public._count_task_code() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  new.code := coalesce(new.code, _store_number(new.store_id, 'CC'));
  return new;
end $$;
create trigger count_task_code before insert on public.count_tasks
for each row execute function public._count_task_code();

do $$
declare t record;
begin
  for t in select id, store_id from count_tasks where code is null order by created_at, id loop
    update count_tasks set code = _store_number(t.store_id, 'CC') where id = t.id;
  end loop;
end $$;
alter table public.count_tasks alter column code set not null;

create table public.variances (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  store_id uuid not null references public.stores (id),
  source text not null check (source in ('cycle_count', 'shelf_damage', 'receiving_damage', 'return_write_off',
                                         'missing_at_pick', 'picker_damage', 'rider_damage')),
  status text not null default 'pending' check (status in ('pending', 'auto_approved', 'approved', 'declined', 'reversed')),
  count_task_id uuid unique references public.count_tasks (id),
  location_id uuid references public.store_locations (id),
  ref_id uuid,  -- the shipment, return or order behind it
  -- Pieces and value (paise, selling price) the system loses and gains if it's approved; cost is the brand's share.
  loss_pieces int not null default 0,
  loss_value bigint not null default 0,
  loss_cost bigint not null default 0,
  gain_pieces int not null default 0,
  gain_value bigint not null default 0,
  gain_cost bigint not null default 0,
  raised_by uuid references public.profiles (id),
  decided_by uuid references public.profiles (id),
  decided_at timestamptz,
  note text,
  created_at timestamptz not null default now(),
  check ((source = 'cycle_count') = (count_task_id is not null))
);
create index variances_store_idx on public.variances (store_id, status, created_at desc);
create index variances_created_idx on public.variances (created_at desc);
alter table public.variances enable row level security;

create table public.variance_lines (
  variance_id uuid not null references public.variances (id) on delete cascade,
  sku_id uuid not null references public.skus (id),
  expected int not null,
  counted int not null,
  change int generated always as (counted - expected) stored,
  unit_price bigint not null,
  unit_cost bigint not null,
  primary key (variance_id, sku_id)
);
alter table public.variance_lines enable row level security;

create table public.variance_events (
  id bigint generated always as identity primary key,
  variance_id uuid not null references public.variances (id) on delete cascade,
  kind text not null check (kind in ('raised', 'recounted', 'count_again', 'auto_approved', 'approved', 'declined',
                                     'reversed', 'charged', 'disputed', 'waived', 'kept')),
  by_user uuid references public.profiles (id),
  note text,
  created_at timestamptz not null default now()
);
create index variance_events_idx on public.variance_events (variance_id, created_at);
alter table public.variance_events enable row level security;

-- What a picker or rider is charged for damage. Riders' charges also go into their earnings as a penalty.
create table public.staff_deductions (
  id uuid primary key default gen_random_uuid(),
  variance_id uuid not null references public.variances (id),
  staff_id uuid not null references public.profiles (id),
  amount bigint not null check (amount >= 0),
  status text not null default 'charged' check (status in ('charged', 'disputed', 'waived', 'kept')),
  dispute_note text,
  disputed_at timestamptz,
  decided_by uuid references public.profiles (id),
  decided_at timestamptz,
  rider_earning_id uuid references public.rider_earnings (id),
  created_at timestamptz not null default now(),
  unique (variance_id, staff_id)
);
create index staff_deductions_staff_idx on public.staff_deductions (staff_id, created_at desc);
alter table public.staff_deductions enable row level security;

-- Brings a count's variance up to date with the count: its items, totals and status, and a history entry.
create function public._count_variance(p_task uuid, p_event text, p_at timestamptz default now()) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  t count_tasks;
  vid uuid;
begin
  select * into t from count_tasks where id = p_task;
  insert into variances (code, store_id, source, count_task_id, location_id, raised_by, created_at)
  values (_store_number(t.store_id, 'VAR'), t.store_id, 'cycle_count', t.id, t.location_id, t.first_by, p_at)
  on conflict (count_task_id) do nothing;
  select id into vid from variances where count_task_id = t.id;

  delete from variance_lines where variance_id = vid;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, c.sku_id, coalesce(c.recount_expected, c.expected), coalesce(c.recount_qty, c.first_qty), s.price,
         round(s.price * (1 - b.commission_pct / 100))
  from count_lines c join skus s on s.id = c.sku_id join products p on p.id = s.product_id join brands b on b.id = p.brand_id
  where c.task_id = t.id;

  update variances v set
    status = case t.outcome when 'approved' then 'approved' when 'matched' then 'auto_approved'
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
  values (vid, p_event, case p_event when 'approved' then t.decided_by when 'raised' then t.recount_by
                                     when 'recounted' then t.recount_by when 'auto_approved' then null end, p_at);
end $$;

-- A count gets its variance when it closes with no difference, or when a recount still differs (pending until
-- someone decides). Sending it to count again keeps the same variance.
create function public._count_status_variance() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.status = 'review' then
    perform _count_variance(new.id, case when exists (select 1 from variances where count_task_id = new.id)
                                         then 'recounted' else 'raised' end);
  elsif new.status = 'done' and new.outcome is not null then
    perform _count_variance(new.id, case when new.outcome = 'approved' then 'approved' else 'auto_approved' end);
  elsif old.status = 'review' and new.status = 'recount' then
    insert into variance_events (variance_id, kind, by_user)
    select id, 'count_again', auth.uid() from variances where count_task_id = new.id;
  end if;
  return null;
end $$;
create trigger count_status_variance after update of status on public.count_tasks
for each row when (old.status is distinct from new.status) execute function public._count_status_variance();

-- Counts already handed in get their variances, dated when they happened.
do $$
declare t record;
begin
  for t in select * from count_tasks where status = 'review' or (status = 'done' and outcome is not null) order by coalesce(done_at, recount_at), id loop
    if t.status = 'review' then
      perform _count_variance(t.id, 'raised', t.recount_at);
    else
      perform _count_variance(t.id, case when t.outcome = 'approved' then 'approved' else 'auto_approved' end, t.done_at);
      update variances set created_at = coalesce(t.recount_at, t.first_at, t.done_at) where count_task_id = t.id;
    end if;
  end loop;
end $$;

select public._apply_grants();
