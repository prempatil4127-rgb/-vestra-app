-- Payment safety switch (circuit breaker). Online payment outcomes are logged in pay_outcomes: 'paid' (a payments
-- row turns captured), 'failed' (Razorpay's payment.failed webhook, via payment_failed; not when the shopper caused
-- it, nor for an order already paid) and 'expired' (an unpaid online order with a Razorpay order, cancelled by
-- expire_unpaid_orders; shown to ops only, it never trips the switch).
-- It trips when, in the last 5 minutes (counted from the end of the last trip, so an old storm can't re-trip it):
-- at least 10 attempts (captured payments plus Razorpay orders with a failure), at least half of them failed, and
-- the failures come from at least pay_breaker_min_shoppers (5) shoppers. It then stays tripped for pay_breaker_s
-- seconds (120) and ops get one 'pay_breaker' notification. While tripped, checkout says online payment is down
-- (migration 170: _quote's online_pay_down, place_order's ONLINE_PAY_DOWN).
-- Payments already started and webhooks are never blocked: a captured payment only logs a row (no check, no lock),
-- a failure counts without a lock and only takes one (pg_try_advisory_xact_lock, never waiting) to trip, and logging
-- errors are swallowed.
-- Ops can force it with ops_pay_breaker('pay_off' | 'pay_on' | 'auto'): 'pay_off' turns online payment off for
-- shoppers, 'pay_on' keeps it on whatever happens; both hold until set back to 'auto'.

create table if not exists public.pay_outcomes (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  outcome text not null check (outcome in ('paid', 'failed', 'expired')),
  ref text unique  -- Razorpay payment id, payments row id or order id: a repeated webhook counts once
);
alter table public.pay_outcomes add column if not exists provider_order text;  -- failures count once per Razorpay order
alter table public.pay_outcomes add column if not exists customer_id uuid;     -- a trip needs several shoppers
alter table public.pay_outcomes add column if not exists reason text;          -- Razorpay's error_reason, for ops
create index if not exists pay_outcomes_at_idx on public.pay_outcomes (at);
alter table public.pay_outcomes enable row level security;

-- pay_breaker is the switch's state (written only by the functions below): {mode: auto|pay_off|pay_on, until,
-- tripped_at, attempts, failed, shoppers}.
insert into app_config (key, value, is_public) values
  ('pay_breaker_s', '120', false),
  ('pay_breaker_min_shoppers', '5', false),
  ('pay_breaker', '{"mode": "auto"}', false)
on conflict (key) do nothing;

-- Seconds the switch stays tripped from now; 0 when online payment is open. Forced off: pay_breaker_s.
create or replace function public._pay_down_s() returns int
language sql stable security definer set search_path = public, extensions as $$
  select case coalesce(b ->> 'mode', 'auto')
           when 'pay_off' then coalesce((_cfg('pay_breaker_s') #>> '{}')::int, 120)
           when 'pay_on' then 0
           else greatest(coalesce(ceil(extract(epoch from (b ->> 'until')::timestamptz - now()))::int, 0), 0) end
  from (select _cfg('pay_breaker') as b) x
$$;

-- What checkout tells the shopper while the switch is tripped (null when it isn't). p_kind: 'door' (pay at the door is
-- allowed for this bag), 'retry' (it isn't: drone, or above the pay-at-door limit) or 'try_fee' (the try-at-door fee
-- is paid online).
create or replace function public._pay_down_hint(p_kind text) returns text
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  s int := _pay_down_s();
  wait text := case when s <= 60 then 'in a minute' else format('in %s minutes', ceil(s / 60.0)::int) end;
begin
  if s <= 0 then
    return null;
  end if;
  return case p_kind
    when 'door' then format('Online payment is having trouble. Pay at the door, or try again %s.', wait)
    when 'try_fee' then format('Online payment is having trouble, and the try-at-door fee is paid online. '
                               'Turn off try at door, or try again %s.', wait)
    else format('Online payment is having trouble. Try again %s.', wait) end;
end $$;

-- What counts towards a trip since p_since: attempts (captured payments plus Razorpay orders with a failure and no
-- capture), failed (those orders) and shoppers (whose orders failed). Expired orders don't count.
create or replace function public._pay_counts(p_since timestamptz) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'attempts', count(*) filter (where x.outcome = 'paid') + count(distinct x.provider_order) filter (where x.bad),
    'failed', count(distinct x.provider_order) filter (where x.bad),
    'shoppers', count(distinct x.customer_id) filter (where x.bad))
  from (select o.outcome, o.provider_order, o.customer_id,
               o.outcome = 'failed' and not exists (select 1 from payments p where p.provider_order_id = o.provider_order
                                                                              and p.status = 'captured') as bad
        from pay_outcomes o where o.at > p_since and o.outcome in ('paid', 'failed')) x
$$;

-- Trips the switch when the recent outcomes say so. Counts without a lock and returns when under the threshold; only
-- a trip takes a lock (without waiting: whoever has it is tripping already), so two webhooks can't notify twice.
create or replace function public._pay_breaker_check() returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  b jsonb := _cfg('pay_breaker');
  c jsonb;
  n int;
  bad int;
  secs int := coalesce((_cfg('pay_breaker_s') #>> '{}')::int, 120);
  p record;
begin
  if coalesce(b ->> 'mode', 'auto') <> 'auto' or (b ->> 'until')::timestamptz > now() then
    return;
  end if;
  c := _pay_counts(greatest(now() - interval '5 minutes', coalesce((b ->> 'until')::timestamptz, '-infinity')));
  n := (c ->> 'attempts')::int;
  bad := (c ->> 'failed')::int;
  if n < 10 or bad * 2 < n or (c ->> 'shoppers')::int < coalesce((_cfg('pay_breaker_min_shoppers') #>> '{}')::int, 5) then
    return;
  end if;
  if not pg_try_advisory_xact_lock(hashtext('vestra_pay_breaker')) then
    return;
  end if;
  b := (select value from app_config where key = 'pay_breaker');  -- again: another webhook may have tripped it
  if coalesce(b ->> 'mode', 'auto') <> 'auto' or (b ->> 'until')::timestamptz > now() then
    return;
  end if;
  update app_config set value = coalesce(b, '{}') || c || jsonb_build_object('mode', 'auto', 'tripped_at', now(),
                                                                           'until', now() + make_interval(secs => secs))
  where key = 'pay_breaker';
  for p in select id from profiles where role in ('ops', 'admin') loop
    perform _notify(p.id, 'pay_breaker', 'Online payment switched off',
                    format('%s of the last %s online payments failed, for %s shoppers. Checkout asks shoppers to pay '
                           'at the door for %s minutes, then tries online again.', bad, n, c ->> 'shoppers',
                           ceil(secs / 60.0)::int),
                    c || jsonb_build_object('seconds', secs));
  end loop;
end $$;

-- A payment (not wallet money) turned captured: one row, nothing else, so a confirmation never waits on the switch.
create or replace function public._pay_captured() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into pay_outcomes (outcome, ref, provider_order, customer_id)
  values ('paid', new.id::text, new.provider_order_id, (select customer_id from orders where id = new.order_id))
  on conflict (ref) do nothing;
  return null;
exception when others then
  raise warning 'pay outcome not logged: %', sqlerrm;
  return null;
end $$;

drop trigger if exists payments_outcome on public.payments;
create trigger payments_outcome after update of status on public.payments
for each row when (new.status = 'captured' and old.status is distinct from 'captured' and new.purpose <> 'wallet')
execute function public._pay_captured();

-- Razorpay's payment.failed webhook (service only). Counts only for a payment we created that isn't captured, and not
-- when the shopper caused it (error_source 'customer': cancelled, wrong OTP and so on). A repeat counts once.
drop function if exists public.payment_failed(text, text);
create or replace function public.payment_failed(p_provider_order text, p_provider_payment text,
                                                 p_error_source text default null, p_error_reason text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  p payments;
begin
  select * into p from payments where provider_order_id = p_provider_order;
  if p_provider_payment is null or p.id is null or p.status = 'captured' or p_error_source = 'customer' then
    return jsonb_build_object('ok', true, 'counted', false);
  end if;
  begin
    insert into pay_outcomes (outcome, ref, provider_order, customer_id, reason)
    values ('failed', p_provider_payment, p_provider_order, (select customer_id from orders where id = p.order_id),
            left(p_error_reason, 100))
    on conflict (ref) do nothing;
    if found then
      perform _pay_breaker_check();
    end if;
  exception when others then
    raise warning 'pay outcome not logged: %', sqlerrm;
  end;
  return jsonb_build_object('ok', true, 'counted', true);
end $$;

-- 20261024000104_invoice_preorder.sql, plus: after the loop, each expired order that had a Razorpay order is logged as
-- 'expired' (for ops; it doesn't count towards a trip).
create or replace function public.expire_unpaid_orders() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0; gone uuid[] := '{}';
begin
  for r in select id from orders where status = 'placed' and (payment_method = 'online' or try_fee > 0) and _pay_now(id) > 0
           and placed_at < now() - make_interval(mins => coalesce(_cfg('payment_timeout_min')::int, 15)) loop
    perform _cancel(r.id, array['placed']::order_status[], 'Payment not completed');
    gone := gone || r.id;
    n := n + 1;
  end loop;
  begin
    insert into pay_outcomes (outcome, ref, provider_order, customer_id)
    select 'expired', o.id::text,
           (select max(p.provider_order_id) from payments p where p.order_id = o.id and p.provider_order_id is not null),
           o.customer_id
    from orders o
    where o.id = any (gone)
      and exists (select 1 from payments p where p.order_id = o.id and p.provider_order_id is not null)
    on conflict (ref) do nothing;
  exception when others then
    raise warning 'expired payments not logged: %', sqlerrm;
  end;
  return n;
end $$;

-- Ops: the switch's state, after forcing it when p_mode is given. 'pay_off' = online payment off for shoppers until
-- set back; 'pay_on' = online payment stays on (never trips) until set back; 'auto' = trips by itself. Every change
-- closes it now, and outcomes from before the change don't count towards the next trip.
create or replace function public.ops_pay_breaker(p_mode text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  b jsonb;
begin
  if p_mode is not null then
    if p_mode not in ('auto', 'pay_off', 'pay_on') then
      perform _fail('BAD_MODE', 'Use auto, pay_off or pay_on.');
    end if;
    update app_config set value = jsonb_build_object('mode', p_mode, 'set_by', uid, 'set_at', now(), 'until', now())
    where key = 'pay_breaker';
  end if;
  select value into b from app_config where key = 'pay_breaker';
  return jsonb_build_object(
    'mode', coalesce(b ->> 'mode', 'auto'), 'down', _pay_down_s() > 0, 'down_for_s', _pay_down_s(),
    'tripped_at', b -> 'tripped_at', 'until', b -> 'until', 'seconds', coalesce((_cfg('pay_breaker_s') #>> '{}')::int, 120),
    'min_shoppers', coalesce((_cfg('pay_breaker_min_shoppers') #>> '{}')::int, 5),
    'last_5_min', _pay_counts(now() - interval '5 minutes')
                  || jsonb_build_object('expired', (select count(*) from pay_outcomes
                                                    where outcome = 'expired' and at > now() - interval '5 minutes')));
end $$;

-- 20261124000144_live_events.sql plus payment_failed.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge',
                               'release_scheduled_orders',
                               'search_claim_tag_jobs', 'search_save_tags', 'search_fail_tag_job', 'search_purge',
                               'search_embed_work', 'search_save_embeddings', 'search_refresh_centroids',
                               'search_embed_failed',
                               'otp_send_allowed', 'live_events_purge', 'payment_failed'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  -- Future migrations must opt in to exposing routines; CREATE FUNCTION otherwise grants PUBLIC execute.
  execute 'alter default privileges revoke execute on functions from public, anon, authenticated';
  execute 'alter default privileges in schema public revoke execute on functions from public, anon, authenticated';
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname, p.prosecdef
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f'
             and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass
                             and d.objid = p.oid and d.deptype = 'e') loop
    if f.prosecdef then
      -- pg_temp must be explicit and last: otherwise temporary relations are searched first.
      execute format('alter function %s set search_path = pg_catalog, public, extensions, pg_temp', f.sig);
    end if;
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

select public._apply_grants();
