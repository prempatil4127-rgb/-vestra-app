-- Order timeline and SLA alerts (Phase 1).
-- One row per thing that happened to an order, written by triggers so no business function has to remember.
-- Live SLA checks compare each active order's current step against the budgets in app_config.sla_budgets,
-- and sla_check() (every 10 seconds on Supabase) records each breach once and tells the store and ops.

create table public.order_events (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders (id) on delete cascade,
  at timestamptz not null default now(),
  -- 'placed', an order status ('confirmed', 'picking', ...), 'rider_offered', 'rider_passed', 'rider_assigned',
  -- 'mode_changed', 'drone_<status>', 'sla_breach'
  kind text not null check (kind ~ '^[a-z_]+$'),
  actor_id uuid,
  data jsonb not null default '{}'
);
create index order_events_order_idx on public.order_events (order_id, at, id);
create index order_events_at_idx on public.order_events (at);
-- A step can breach its budget only once per order, however often sla_check() runs.
create unique index order_events_breach_once on public.order_events (order_id, (data ->> 'step'))
  where kind = 'sla_breach';

alter table public.order_events enable row level security;
grant select on public.order_events to authenticated;
create policy "ops and the order's store read events" on public.order_events for select to authenticated
  using (is_ops() or order_id in (select id from orders where store_id = my_store_id()));

insert into app_config (key, value, is_public) values
  -- Seconds an order may sit in each step before ops and the store are alerted (system design §6).
  ('sla_budgets', '{"payment": 600, "rider_accept": 120, "start_picking": 60, "pack": 240, "pickup": 180,
                    "handover": 180}', false)
on conflict (key) do nothing;

-- Writers --------------------------------------------------------------------

create function public._order_event(p_order uuid, p_kind text, p_data jsonb default '{}')
returns void language sql security definer set search_path = public, extensions as $$
  insert into order_events (order_id, kind, actor_id, data) values (p_order, p_kind, auth.uid(), p_data)
$$;

create function public._order_events_from_orders() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if tg_op = 'INSERT' then
    perform _order_event(new.id, 'placed', jsonb_build_object(
      'mode', new.delivery_mode, 'payment', new.payment_method, 'try_at_door', new.try_at_door,
      'eta_at', new.eta_at));
    if new.status <> 'placed' then
      perform _order_event(new.id, new.status::text, jsonb_build_object('from', 'placed'));
    end if;
  elsif new.status is distinct from old.status then
    perform _order_event(new.id, new.status::text, jsonb_build_object('from', old.status));
  end if;
  if tg_op = 'UPDATE' and new.delivery_mode is distinct from old.delivery_mode then
    perform _order_event(new.id, 'mode_changed', jsonb_build_object('from', old.delivery_mode, 'to', new.delivery_mode));
  end if;
  return null;
end $$;

create trigger order_events after insert or update of status, delivery_mode on public.orders
for each row execute function public._order_events_from_orders();

create function public._order_events_from_deliveries() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.offered_to is not null and new.offered_to is distinct from old.offered_to then
    perform _order_event(new.order_id, 'rider_offered',
                         jsonb_build_object('rider_id', new.offered_to, 'expires_at', new.offer_expires_at));
  end if;
  if old.status = 'offered' and new.status = 'pending'
     and cardinality(new.declined_by) > cardinality(old.declined_by) then
    perform _order_event(new.order_id, 'rider_passed', jsonb_build_object(
      'rider_id', old.offered_to,
      'reason', case when old.offer_expires_at < now() then 'expired' else 'declined' end));
  end if;
  if new.rider_id is not null and new.rider_id is distinct from old.rider_id then
    perform _order_event(new.order_id, 'rider_assigned', jsonb_build_object('rider_id', new.rider_id));
  end if;
  return null;
end $$;

create trigger order_events after update on public.deliveries
for each row execute function public._order_events_from_deliveries();

create function public._order_events_from_drone_jobs() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    perform _order_event(new.order_id, 'drone_' || new.status::text, jsonb_build_object('pad_id', new.pad_id));
  end if;
  return null;
end $$;

create trigger order_events after insert or update of status on public.drone_jobs
for each row execute function public._order_events_from_drone_jobs();

-- Orders placed before this migration: rebuild their timeline from placed_at and the status audit log.
insert into order_events (order_id, at, kind, actor_id, data)
select id, placed_at, 'placed', customer_id,
       jsonb_build_object('mode', delivery_mode, 'payment', payment_method, 'try_at_door', try_at_door, 'eta_at', eta_at)
from orders;
insert into order_events (order_id, at, kind, actor_id, data)
select row_id::uuid, created_at, after ->> 'status', actor_id, jsonb_build_object('from', before ->> 'status')
from audit_logs l
where table_name = 'orders' and action = 'status' and exists (select 1 from orders o where o.id = l.row_id::uuid);
insert into order_events (order_id, at, kind, data)
select order_id, assigned_at, 'rider_assigned', jsonb_build_object('rider_id', rider_id)
from deliveries where rider_id is not null and assigned_at is not null;

-- Live SLA ---------------------------------------------------------------------

-- Every active order's current step, how long it has been there and its budget. An order can be in two
-- steps at once: finding a rider runs alongside picking and packing. 'travel' is measured against the ETA
-- promised to the customer, so its budget is the time from leaving the store to that ETA.
create function public._sla_live(p_store uuid) returns table (
  order_id uuid, order_no text, store_id uuid, status public.order_status, step text,
  since timestamptz, budget_s int, elapsed_s int)
language sql stable security definer set search_path = public, extensions as $$
  with budgets as (select coalesce(_cfg('sla_budgets'), '{}') as b),
  active as (
    select o.*, d.status as d_status, d.rider_id,
           (select max(e.at) from order_events e where e.order_id = o.id and e.kind = o.status::text) as status_at
    from orders o left join deliveries d on d.order_id = o.id
    where (p_store is null or o.store_id = p_store)
      and o.status in ('placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')
  ),
  steps as (
    select a.id, a.order_no, a.store_id, a.status,
           case a.status when 'placed' then 'payment' when 'confirmed' then 'start_picking' when 'picking' then 'pack'
                         when 'packed' then 'pickup' when 'out_for_delivery' then 'travel' when 'arrived' then 'handover'
           end as step,
           coalesce(a.status_at, a.updated_at) as since,
           case when a.status = 'out_for_delivery'
                then greatest(extract(epoch from a.eta_at - coalesce(a.status_at, a.updated_at)), 0)::int
                else ((select b from budgets) ->> (case a.status when 'placed' then 'payment'
                        when 'confirmed' then 'start_picking' when 'picking' then 'pack' when 'packed' then 'pickup'
                        else 'handover' end))::int end as budget_s
    from active a
    where not (a.status = 'placed' and a.payment_method = 'pay_at_door')
    union all
    select a.id, a.order_no, a.store_id, a.status, 'rider_accept', coalesce(a.confirmed_at, a.placed_at),
           ((select b from budgets) ->> 'rider_accept')::int
    from active a
    where a.status in ('confirmed', 'picking', 'packed') and a.rider_id is null and a.delivery_mode = 'rider'
  )
  select id, order_no, store_id, status, step, since, budget_s,
         greatest(extract(epoch from now() - since), 0)::int
  from steps where budget_s is not null
$$;

-- Records each new breach once, and alerts the store's managers and ops. Run by pg_cron every 10 seconds.
create function public.sla_check() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0; msg text;
begin
  for r in select l.*, s.code as store_code from _sla_live(null) l join stores s on s.id = l.store_id
           where l.elapsed_s > l.budget_s loop
    insert into order_events (order_id, kind, data)
    values (r.order_id, 'sla_breach', jsonb_build_object('step', r.step, 'budget_s', r.budget_s,
                                                         'elapsed_s', r.elapsed_s, 'since', r.since))
    on conflict do nothing;
    if found then
      n := n + 1;
      msg := case r.step
        when 'payment' then 'Payment still pending.'
        when 'rider_accept' then 'No rider has accepted yet.'
        when 'start_picking' then 'Nobody has started picking.'
        when 'pack' then 'Picking is taking too long.'
        when 'pickup' then 'Packed bag is waiting for its rider.'
        when 'travel' then 'Past the time promised to the customer.'
        when 'handover' then 'Rider has been at the door too long.'
        else r.step end;
      perform _notify(p.id, 'sla_breach', format('%s late at %s', r.order_no, r.store_code), msg,
                      jsonb_build_object('order_id', r.order_id, 'step', r.step))
      from profiles p
      where p.role in ('ops', 'admin')
         or (p.role = 'store_manager' and p.store_id = r.store_id and r.step <> 'payment');
    end if;
  end loop;
  return n;
end $$;

-- Readers ----------------------------------------------------------------------

create function public._sla_live_json(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'breached', count(*) filter (where elapsed_s > budget_s),
    'at_risk', count(*) filter (where elapsed_s <= budget_s and elapsed_s * 4 >= budget_s * 3),
    'steps', coalesce(jsonb_agg(jsonb_build_object(
               'order_id', l.order_id, 'order_no', l.order_no, 'store', s.code, 'status', l.status, 'step', l.step,
               'since', l.since, 'budget_s', l.budget_s, 'elapsed_s', l.elapsed_s,
               'state', case when l.elapsed_s > l.budget_s then 'breached'
                             when l.elapsed_s * 4 >= l.budget_s * 3 then 'at_risk' else 'ok' end)
             order by l.elapsed_s - l.budget_s desc), '[]'))
  from _sla_live(p_store) l join stores s on s.id = l.store_id
$$;

-- Console: every active step across stores (or one store), worst first.
create function public.ops_sla_live(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return _sla_live_json(p_store);
end $$;

-- Store app and wall screen: the same, for the caller's own store.
create function public.store_sla_live() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _require(array['store_staff', 'store_manager']::user_role[]);
  return _sla_live_json(my_store_id());
end $$;

-- One order's full timeline, for ops and the order's store.
create function public.order_timeline(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from orders where id = p_order and (is_ops() or store_id = my_store_id())) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
            'at', e.at, 'kind', e.kind, 'data', e.data, 'actor', p.full_name, 'actor_role', p.role)
          order by e.at, e.id), '[]')
          from order_events e left join profiles p on p.id = e.actor_id
          where e.order_id = p_order);
end $$;

-- SLA report for a date range: how long each step took (median and 90th percentile), and the share of
-- orders inside budget. Dates are IST calendar days, inclusive.
create function public.ops_sla_report(p_from date, p_to date, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare b jsonb := coalesce(_cfg('sla_budgets'), '{}');
begin
  perform _ops();
  if p_to < p_from or p_to - p_from > 92 then
    perform _fail('BAD_RANGE', 'Pick up to three months, with the start before the end.');
  end if;
  return (
    with o as (
      select o.id, o.store_id, o.eta_at, o.status, o.delivery_mode, o.payment_method
      from orders o
      where (o.placed_at at time zone 'Asia/Kolkata')::date between p_from and p_to
        and (p_store is null or o.store_id = p_store)
    ),
    t as (
      select o.id, o.store_id, o.eta_at, o.status, o.payment_method,
             min(e.at) filter (where e.kind = 'placed') as placed,
             min(e.at) filter (where e.kind = 'confirmed') as confirmed,
             min(e.at) filter (where e.kind = 'rider_assigned') as assigned,
             min(e.at) filter (where e.kind = 'picking') as picking,
             min(e.at) filter (where e.kind = 'packed') as packed,
             min(e.at) filter (where e.kind = 'out_for_delivery') as left_store,
             min(e.at) filter (where e.kind = 'arrived') as arrived,
             min(e.at) filter (where e.kind = 'delivered') as delivered
      from o join order_events e on e.order_id = o.id group by o.id, o.store_id, o.eta_at, o.status, o.payment_method
    ),
    d as (
      -- Pay-at-door orders confirm the moment they're placed, so only online payments count here.
      select 'payment' as step, extract(epoch from confirmed - placed) as s, (b ->> 'payment')::int as budget
      from t where payment_method = 'online'
      union all select 'rider_accept', extract(epoch from assigned - confirmed), (b ->> 'rider_accept')::int from t
      union all select 'start_picking', extract(epoch from picking - confirmed), (b ->> 'start_picking')::int from t
      union all select 'pack', extract(epoch from packed - picking), (b ->> 'pack')::int from t
      union all select 'pickup', extract(epoch from left_store - packed), (b ->> 'pickup')::int from t
      union all select 'travel', extract(epoch from arrived - left_store), null from t
      union all select 'handover', extract(epoch from delivered - arrived), (b ->> 'handover')::int from t
      union all select 'total', extract(epoch from delivered - confirmed), null from t
    )
    select jsonb_build_object(
      'orders', (select count(*) from o),
      'delivered', (select count(*) from t where delivered is not null),
      'on_time_pct', (select round(100.0 * count(*) filter (where delivered <= eta_at)
                                   / nullif(count(*) filter (where delivered is not null), 0), 1) from t),
      'breaches', (select coalesce(jsonb_object_agg(step, n), '{}') from (
                     select e.data ->> 'step' as step, count(*) as n from order_events e join o on o.id = e.order_id
                     where e.kind = 'sla_breach' group by 1) x),
      'steps', (select coalesce(jsonb_agg(jsonb_build_object(
                  'step', step, 'count', n, 'p50_s', p50, 'p90_s', p90, 'budget_s', budget,
                  'within_budget_pct', within) order by ord), '[]')
                from (select step, min(array_position(array['payment', 'rider_accept', 'start_picking', 'pack', 'pickup',
                                                            'travel', 'handover', 'total'], step)) as ord,
                             count(*) as n,
                             round(percentile_cont(0.5) within group (order by s))::int as p50,
                             round(percentile_cont(0.9) within group (order by s))::int as p90,
                             max(budget) as budget,
                             round(100.0 * count(*) filter (where s <= budget) / nullif(count(*) filter (where budget is not null), 0), 1) as within
                      from d where s is not null group by step) x)));
end $$;

-- sla_check joins the service-only functions (scheduled job, not callable from the apps).
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check'];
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
