-- Rider load factor: orders waiting for a rider per free rider, for each store. When it stays high (or no rider is
-- online at all) the store pauses itself, so customers can't place orders it can't deliver on time. It reopens on its
-- own once the load drops back. Ops can switch this off per store to keep it open whatever the load.

alter table public.stores
  add column auto_pause boolean not null default true,
  add column paused_at timestamptz,
  add column pause_reason text check (pause_reason in ('load', 'no_riders')),
  add column load_high_since timestamptz,
  add column load_low_since timestamptz;

create table public.store_load_events (
  id bigint generated always as identity primary key,
  store_id uuid not null references public.stores (id) on delete cascade,
  kind text not null check (kind in ('paused', 'reopened')),
  reason text,
  load_factor numeric(6, 2),
  waiting int not null,
  free_riders int not null,
  online_riders int not null,
  created_at timestamptz not null default now()
);
create index store_load_events_store_idx on public.store_load_events (store_id, created_at desc);
alter table public.store_load_events enable row level security;

insert into app_config (key, value) values
  ('load_pause_above', '1.5'),     -- pause when orders waiting per free rider reaches this
  ('load_resume_below', '1.2'),    -- reopen when it falls to this or below
  ('load_hold_seconds', '120'),    -- how long the load must stay high (or low) before the store pauses (or reopens)
  ('load_pause_no_riders', 'true') -- also pause when no rider is online at the store
on conflict (key) do nothing;

-- Open by the clock, ignoring any pause.
create function public._store_hours_open(p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select (now() at time zone 'Asia/Kolkata')::time between opens_at and closes_at
  from stores where id = p_store and is_active
$$;

-- Open for orders: within hours and not paused for rider load.
create or replace function public._store_open(p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select (now() at time zone 'Asia/Kolkata')::time between opens_at and closes_at and paused_at is null
  from stores where id = p_store and is_active
$$;

-- The store's rider load right now. Free riders are approved riders of the store (own or 3PL) who are online with a
-- recent location, aren't on a delivery and have no open SOS. The factor divides by at least one rider, so a single
-- order waiting while everyone is out doesn't pause the store by itself.
create function public._store_load(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with r as (
    select rp.user_id,
           exists (select 1 from deliveries d where d.rider_id = rp.user_id
                   and d.status in ('assigned', 'picked_up', 'arrived')) as busy,
           exists (select 1 from rider_incidents i where i.rider_id = rp.user_id and i.status <> 'resolved') as sos
    from rider_profiles rp
    where rp.home_store_id = p_store and rp.kyc_status = 'approved'
      and rp.is_online and rp.last_seen_at > now() - interval '2 minutes'
  ), n as (
    select (select count(*) from deliveries d join orders o on o.id = d.order_id
            where o.store_id = p_store and d.mode = 'rider' and d.status in ('pending', 'offered')
              and o.status in ('confirmed', 'picking', 'packed'))::int as waiting,
           (select count(*) from r where not busy and not sos)::int as free,
           (select count(*) from r where not sos)::int as online
  )
  select jsonb_build_object('waiting', waiting, 'free_riders', free, 'online_riders', online,
                            'load_factor', round(waiting::numeric / greatest(free, 1), 2))
  from n
$$;

create function public._notify_store_leads(p_store uuid, p_kind text, p_title text, p_body text, p_data jsonb)
returns void language sql security definer set search_path = public, extensions as $$
  select _notify(p.id, p_kind, p_title, p_body, p_data)
  from profiles p
  where p.role in ('ops', 'admin') or (p.role = 'store_manager' and p.store_id = p_store)
$$;

-- Runs every minute: pauses stores whose load stayed high and reopens those whose load came back down.
create function public.store_load_check() returns jsonb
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

-- Ops: each store's load, pause state and recent pauses, for the fleet map.
create function public.ops_store_load(p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(_store_load(s.id) || jsonb_build_object(
    'store_id', s.id, 'code', s.code, 'name', s.name, 'auto_pause', s.auto_pause,
    'hours_open', coalesce(_store_hours_open(s.id), false),
    'paused_at', s.paused_at, 'pause_reason', s.pause_reason,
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

-- Ops: switch auto pause on or off for a store. Switching it off reopens the store straight away.
create function public.ops_set_auto_pause(p_store uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  update stores set auto_pause = p_on,
                    paused_at = case when p_on then paused_at end,
                    pause_reason = case when p_on then pause_reason end,
                    load_high_since = null, load_low_since = null
  where id = p_store;
  if not found then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_auto_pause', 'stores', p_store::text, jsonb_build_object('auto_pause', p_on));
  return (select x from jsonb_array_elements(ops_store_load(p_store)) x);
end $$;

-- Ops: tune the thresholds (all stores).
create function public.ops_set_load_rules(p_pause_above numeric, p_resume_below numeric, p_hold_seconds int)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  if p_pause_above is null or p_resume_below is null or p_pause_above < 1 or p_pause_above > 5
     or p_resume_below < 0.5 or p_resume_below >= p_pause_above then
    perform _fail('BAD_LOAD_RULES', 'Reopen below must be lower than pause at, and pause at between 1 and 5.');
  end if;
  if p_hold_seconds is null or p_hold_seconds not between 0 and 1800 then
    perform _fail('BAD_LOAD_RULES', 'Wait between 0 and 30 minutes.');
  end if;
  insert into app_config (key, value) values
    ('load_pause_above', to_jsonb(p_pause_above)), ('load_resume_below', to_jsonb(p_resume_below)),
    ('load_hold_seconds', to_jsonb(p_hold_seconds))
  on conflict (key) do update set value = excluded.value, updated_at = now();
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_load_rules', 'app_config', 'load', jsonb_build_object('pause_above', p_pause_above,
          'resume_below', p_resume_below, 'hold_seconds', p_hold_seconds));
  return jsonb_build_object('pause_above', p_pause_above, 'resume_below', p_resume_below, 'hold_seconds', p_hold_seconds);
end $$;

create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check'];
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
