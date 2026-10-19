-- Store Console phase 5: store settings, team and reports.
--
-- Store settings: the store manager sets opening hours, pauses and resumes the store by hand (a manual pause stays
-- until they resume; the rider-load auto-pause leaves it alone) and turns auto-pause on or off. Assistant managers see
-- the settings. Team: the store manager adds and removes pickers, assistant managers and fleet coordinators within the
-- seats Vestra gives the store; only Vestra changes the store manager or the seats. Reports: orders, sales, SLA by
-- step, late orders, picker speed, stock accuracy, and rider times and cash, for any range up to three months; fleet
-- coordinators get the rider part. The console's functions for these now answer the store's own people for their
-- own store only.

alter table public.stores drop constraint if exists stores_pause_reason_check;
alter table public.stores add constraint stores_pause_reason_check check (pause_reason in ('load', 'no_riders', 'manual'));
alter table public.stores add column pause_note text;

-- Ops, or the store manager of this store.
create function public._store_lead_of(p_store uuid) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if is_ops() then
    return _uid();
  end if;
  perform _require(array['store_manager']::user_role[]);
  if p_store is distinct from my_store_id() then
    perform _fail('STORE_NOT_FOUND', 'You can only change your own store.');
  end if;
  return _uid();
end $$;

-- Same as 20261016000020 apart from leaving a manager's manual pause alone.
create or replace function public.store_load_check() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  s stores;
  l jsonb;
  f numeric;
  high boolean;
  low boolean;
  reason text;
  above numeric := coalesce(_cfg('load_pause_above')::numeric, 1.5);
  below numeric := coalesce(_cfg('load_resume_below')::numeric, 1.2);
  hold interval := make_interval(secs => coalesce(_cfg('load_hold_seconds')::int, 120));
  no_riders boolean := coalesce(_cfg('load_pause_no_riders')::boolean, true);
  paused int := 0;
  reopened int := 0;
begin
  for s in select * from stores where is_active for update loop
    continue when s.pause_reason = 'manual';  -- stays paused until the store manager resumes
    l := _store_load(s.id);
    f := (l ->> 'load_factor')::numeric;
    reason := case when (l ->> 'online_riders')::int = 0 then case when no_riders then 'no_riders' end
                   when f >= above then 'load' end;
    high := reason is not null;
    low := (l ->> 'online_riders')::int > 0 and f <= below;

    -- Outside opening hours, or with auto pause off, a store is never paused.
    if not coalesce(_store_hours_open(s.id), false) or not s.auto_pause then
      update stores set paused_at = null, pause_reason = null, load_high_since = null, load_low_since = null
      where id = s.id;
      continue;
    end if;

    update stores set load_high_since = case when high then coalesce(load_high_since, now()) end,
                      load_low_since = case when low then coalesce(load_low_since, now()) end
    where id = s.id returning * into s;

    if s.paused_at is null and high and s.load_high_since <= now() - hold then
      update stores set paused_at = now(), pause_reason = reason where id = s.id;
      insert into store_load_events (store_id, kind, reason, load_factor, waiting, free_riders, online_riders)
      values (s.id, 'paused', reason, f, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
      perform _notify_store_leads(s.id, 'store_paused', s.code || ' paused for new orders',
        case reason when 'no_riders' then 'No rider is online at the store.'
             else format('%s orders are waiting for %s free riders.', l ->> 'waiting', l ->> 'free_riders') end
        || ' It reopens by itself once riders free up.', jsonb_build_object('store_id', s.id));
      paused := paused + 1;
    elsif s.paused_at is not null and low and s.load_low_since <= now() - hold then
      update stores set paused_at = null, pause_reason = null where id = s.id;
      insert into store_load_events (store_id, kind, load_factor, waiting, free_riders, online_riders)
      values (s.id, 'reopened', f, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
      perform _notify_store_leads(s.id, 'store_reopened', s.code || ' is taking orders again',
        format('Rider load is back to %s.', f), jsonb_build_object('store_id', s.id));
      reopened := reopened + 1;
    end if;
  end loop;
  return jsonb_build_object('paused', paused, 'reopened', reopened);
end $$;

-- Same as 20261016000020 apart from store people seeing their own store, its hours and a manual pause's note.
create or replace function public.ops_store_load(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  p_store := _store_scope(p_store);
  return (select coalesce(jsonb_agg(_store_load(s.id) || jsonb_build_object(
    'store_id', s.id, 'code', s.code, 'name', s.name, 'auto_pause', s.auto_pause,
    'hours_open', coalesce(_store_hours_open(s.id), false),
    'paused_at', s.paused_at, 'pause_reason', s.pause_reason, 'pause_note', s.pause_note,
    'opens_at', to_char(s.opens_at, 'HH24:MI'), 'closes_at', to_char(s.closes_at, 'HH24:MI'),
    'paused_s', extract(epoch from now() - s.paused_at)::int,
    'high_s', extract(epoch from now() - s.load_high_since)::int,
    'pause_above', coalesce(_cfg('load_pause_above')::numeric, 1.5),
    'resume_below', coalesce(_cfg('load_resume_below')::numeric, 1.2),
    'hold_s', coalesce(_cfg('load_hold_seconds')::int, 120),
    'pause_no_riders', coalesce(_cfg('load_pause_no_riders')::boolean, true),
    'pauses_today', (select count(*) from store_load_events e where e.store_id = s.id and e.kind = 'paused'
                     and e.created_at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'),
    'recent', (select coalesce(jsonb_agg(jsonb_build_object('kind', e.kind, 'reason', e.reason, 'load_factor', e.load_factor,
                                                            'waiting', e.waiting, 'free_riders', e.free_riders,
                                                            'at', e.created_at) order by e.created_at desc), '[]')
               from (select * from store_load_events e where e.store_id = s.id order by created_at desc limit 5) e))
    order by s.code), '[]')
    from stores s where s.is_active and (p_store is null or s.id = p_store));
end $$;

-- Same as 20261016000020 apart from the store manager switching their own store, and keeping a manual pause.
create or replace function public.ops_set_auto_pause(p_store uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _store_lead_of(p_store);
begin
  update stores set auto_pause = p_on,
                    paused_at = case when p_on or pause_reason = 'manual' then paused_at end,
                    pause_reason = case when p_on or pause_reason = 'manual' then pause_reason end,
                    load_high_since = null, load_low_since = null
  where id = p_store;
  if not found then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_auto_pause', 'stores', p_store::text, jsonb_build_object('auto_pause', p_on));
  return (select x from jsonb_array_elements(ops_store_load(p_store)) x);
end $$;

-- Same as 20261019000038 apart from the store manager seeing their own store's team.
create or replace function public.ops_store_access(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare st stores;
begin
  perform _store_lead_of(p_store);
  select * into st from stores where id = p_store;
  if st.id is null then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  return jsonb_build_object(
    'store', jsonb_build_object('id', st.id, 'code', st.code, 'name', st.name),
    'seats', (select jsonb_agg(jsonb_build_object('role', r, 'seats', _seats(st.id, r), 'used', _seats_used(st.id, r))
                               order by array_position(_store_roles(), r))
              from unnest(_store_roles()) r),
    'people', (select coalesce(jsonb_agg(x order by array_position(_store_roles(), (x ->> 'role')::user_role), x ->> 'name'), '[]')
               from (select jsonb_build_object('phone', p.phone, 'name', p.full_name, 'role', p.role, 'status', 'active',
                                               'user_id', p.id, 'last_active_at', p.last_active_at) as x
                     from profiles p where p.store_id = st.id and p.role = any (_store_roles())
                     union all
                     select jsonb_build_object('phone', i.key, 'name', i.value ->> 'name', 'role', i.value ->> 'role',
                                               'status', 'invited')
                     from app_config c, jsonb_each(c.value) i
                     where c.key = 'staff_invites' and i.value ->> 'store' = st.code
                       and (i.value ->> 'role')::user_role = any (_store_roles())
                       and not exists (select 1 from profiles x where x.phone = i.key)) t),
    'log', (select coalesce(jsonb_agg(jsonb_build_object('at', l.created_at, 'action', l.action, 'phone', l.phone,
                                                         'name', l.name, 'role', l.role, 'detail', l.detail,
                                                         'by', a.full_name) order by l.created_at desc), '[]')
            from (select * from store_access_log where store_id = st.id order by created_at desc limit 50) l
            left join profiles a on a.id = l.actor_id));
end $$;

-- Same as 20261019000038 apart from the store manager adding pickers, assistant managers and fleet coordinators.
create or replace function public.ops_store_add_person(p_store uuid, p_phone text, p_role public.user_role, p_name text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r public.user_role;
begin
  perform _store_lead_of(p_store);
  if not is_ops() and p_role = 'store_manager' then
    perform _fail('NOT_ALLOWED', 'Only Vestra can add a store manager.');
  end if;
  select role into r from profiles where phone = _norm_phone(p_phone);
  if r is not null and r <> 'customer' and not (r = any (_store_roles())) then
    perform _fail('PERSON_HAS_ROLE', format('This number is a Vestra %s. Use a different number for store work.',
                                            replace(r::text, '_', ' ')));
  end if;
  perform _assign_store_role(p_phone, p_role, p_store, p_name);
  return ops_store_access(p_store);
end $$;

-- Same as 20261019000038 apart from the store manager removing anyone but a store manager.
create or replace function public.ops_store_remove_person(p_store uuid, p_phone text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text := _norm_phone(p_phone);
  pr profiles;
  inv jsonb;
begin
  perform _store_lead_of(p_store);
  select * into pr from profiles where phone = ph and store_id = p_store and role = any (_store_roles());
  if not is_ops() and (pr.role = 'store_manager'
                       or (select value -> ph ->> 'role' from app_config where key = 'staff_invites') = 'store_manager') then
    perform _fail('NOT_ALLOWED', 'Only Vestra can remove a store manager.');
  end if;
  if pr.id is not null then
    update profiles set role = 'customer', store_id = null where id = pr.id;
    perform _store_log(p_store, 'removed', ph, pr.full_name, pr.role);
    return ops_store_access(p_store);
  end if;
  inv := (select value -> ph from app_config where key = 'staff_invites');
  if inv ->> 'store' = (select code from stores where id = p_store) then
    update app_config set value = value - ph where key = 'staff_invites';
    perform _store_log(p_store, 'removed', ph, inv ->> 'name', (inv ->> 'role')::user_role, '{"invite": true}');
    return ops_store_access(p_store);
  end if;
  perform _fail('NOT_IN_STORE', 'This number isn''t on this store''s team.');
end $$;

-- Same as 20261016000014 apart from store people seeing their own store.
create or replace function public.ops_sla_report(p_from date, p_to date, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare b jsonb := coalesce(_cfg('sla_budgets'), '{}');
begin
  p_store := _store_scope(p_store);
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

-- Store manager: opening hours (Indian time).
create function public.store_set_hours(p_opens text, p_closes text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sid uuid := my_store_id();
  uid uuid := _store_lead_of(sid);
  o time;
  c time;
begin
  begin
    o := p_opens::time;
    c := p_closes::time;
  exception when others then
    perform _fail('BAD_HOURS', 'Use times like 08:00 and 23:30.');
  end;
  if o >= c then
    perform _fail('BAD_HOURS', 'The store has to open before it closes.');
  end if;
  update stores set opens_at = o, closes_at = c where id = sid;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_hours', 'stores', sid::text, jsonb_build_object('opens_at', o, 'closes_at', c));
  return ops_store_load(sid) -> 0;
end $$;

-- Store manager: stop new orders now (with a reason customers never see), or take them again.
create function public.store_pause(p_on boolean, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sid uuid := my_store_id();
  uid uuid := _store_lead_of(sid);
  l jsonb := _store_load(sid);
begin
  if p_on then
    if length(btrim(coalesce(p_note, ''))) < 3 then
      perform _fail('REASON_REQUIRED', 'Say why the store is pausing.');
    end if;
    update stores set paused_at = now(), pause_reason = 'manual', pause_note = btrim(p_note) where id = sid;
  else
    update stores set paused_at = null, pause_reason = null, pause_note = null, load_high_since = null, load_low_since = null
    where id = sid;
  end if;
  insert into store_load_events (store_id, kind, reason, load_factor, waiting, free_riders, online_riders)
  values (sid, case when p_on then 'paused' else 'reopened' end, case when p_on then 'manual' end,
          (l ->> 'load_factor')::numeric, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, case when p_on then 'pause' else 'resume' end, 'stores', sid::text, jsonb_build_object('note', btrim(p_note)));
  return ops_store_load(sid) -> 0;
end $$;

-- The store's report for a date range (Indian dates, up to three months). Fleet coordinators get the riders part.
create function public.store_report(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager', 'fleet_coordinator']::user_role[]);
  sid uuid := my_store_id();
  riders_only boolean := (select role from profiles where id = uid) = 'fleet_coordinator';
  t0 timestamptz := p_from::timestamp at time zone 'Asia/Kolkata';
  t1 timestamptz := (p_to + 1)::timestamp at time zone 'Asia/Kolkata';
  riders jsonb;
begin
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 92 then
    perform _fail('BAD_RANGE', 'Pick up to three months, with the start before the end.');
  end if;
  riders := (select coalesce(jsonb_agg(x order by (x ->> 'deliveries')::int desc, x ->> 'name'), '[]') from (
    select jsonb_build_object(
      'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone,
      'deliveries', (select count(*) from deliveries d where d.rider_id = rp.user_id and d.status = 'delivered'
                     and d.done_at >= t0 and d.done_at < t1),
      'avg_total_min', (select round(avg(extract(epoch from d.done_at - o.placed_at) / 60)::numeric, 1)
                        from deliveries d join orders o on o.id = d.order_id
                        where d.rider_id = rp.user_id and d.status = 'delivered' and d.done_at >= t0 and d.done_at < t1),
      'avg_ride_min', (select round(avg(extract(epoch from d.done_at - d.picked_at) / 60)::numeric, 1)
                       from deliveries d where d.rider_id = rp.user_id and d.status = 'delivered'
                         and d.done_at >= t0 and d.done_at < t1),
      'late', (select count(*) from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = rp.user_id and d.status = 'delivered' and d.done_at >= t0 and d.done_at < t1
                 and o.delivered_at > o.eta_at),
      'skips', (select count(*) from rider_rejections j where j.rider_id = rp.user_id and j.waived_at is null
                and j.created_at >= t0 and j.created_at < t1),
      'cash_collected', (select coalesce(sum(amount), 0) from rider_cash c where c.rider_id = rp.user_id
                         and c.kind = 'collected' and c.created_at >= t0 and c.created_at < t1),
      'cash_deposited', (select coalesce(sum(amount), 0) from rider_cash c where c.rider_id = rp.user_id
                         and c.kind <> 'collected' and c.status = 'done' and c.created_at >= t0 and c.created_at < t1)) as x
    from rider_profiles rp join profiles p on p.id = rp.user_id
    where rp.home_store_id = sid and rp.kyc_status = 'approved') r);
  if riders_only then
    return jsonb_build_object('from', p_from, 'to', p_to, 'riders', riders);
  end if;
  return (
    with o as (
      select * from orders where store_id = sid and placed_at >= t0 and placed_at < t1
    )
    select jsonb_build_object(
      'from', p_from, 'to', p_to,
      'summary', (select jsonb_build_object(
                    'orders', count(*),
                    'delivered', count(*) filter (where delivered_at is not null),
                    'cancelled', count(*) filter (where status = 'cancelled'),
                    'sales', coalesce(sum(coalesce(final_total, total)) filter (where delivered_at is not null), 0),
                    'avg_order', round(avg(coalesce(final_total, total)) filter (where delivered_at is not null)),
                    'late', count(*) filter (where delivered_at > eta_at),
                    'on_time_pct', round(100.0 * count(*) filter (where delivered_at <= eta_at)
                                         / nullif(count(*) filter (where delivered_at is not null), 0), 1))
                  from o),
      'days', (select coalesce(jsonb_agg(jsonb_build_object(
                 'day', d, 'orders', n, 'delivered', dl, 'cancelled', cx, 'sales', sales, 'late', lt) order by d), '[]')
               from (select (placed_at at time zone 'Asia/Kolkata')::date as d, count(*) as n,
                            count(*) filter (where delivered_at is not null) as dl,
                            count(*) filter (where status = 'cancelled') as cx,
                            coalesce(sum(coalesce(final_total, total)) filter (where delivered_at is not null), 0) as sales,
                            count(*) filter (where delivered_at > eta_at) as lt
                     from o group by 1) x),
      'sla', ops_sla_report(p_from, p_to, sid),
      'pickers', (select coalesce(jsonb_agg(jsonb_build_object('name', coalesce(p.full_name, 'Picker'), 'packed', n,
                                                               'avg_pick_s', s) order by n desc), '[]')
                  from (select o.packed_by, count(*) as n,
                               round(avg(extract(epoch from
                                 (select min(at) from order_events e where e.order_id = o.id and e.kind = 'packed')
                                 - (select min(at) from order_events e where e.order_id = o.id and e.kind = 'picking'))))::int as s
                        from o where o.packed_by is not null group by o.packed_by) x
                  join profiles p on p.id = x.packed_by),
      'stock', (select jsonb_build_object(
                  'shelves_counted', count(distinct t.id),
                  'lines', count(c.*),
                  'matched', count(c.*) filter (where c.expected = c.first_qty),
                  'pieces_adjusted', (select coalesce(sum(abs(m.change)), 0) from inventory_movements m
                                      where m.store_id = sid and m.reason = 'adjust' and m.created_at >= t0 and m.created_at < t1))
                from count_tasks t left join count_lines c on c.task_id = t.id
                where t.store_id = sid and t.status = 'done' and t.done_at >= t0 and t.done_at < t1),
      'riders', riders));
end $$;

select public._apply_grants();
