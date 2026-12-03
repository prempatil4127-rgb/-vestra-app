-- Vestra Pass: a paid membership (pass_price, ₹149, for pass_days, 30). While active: free delivery on rider orders
-- (no delivery fee whatever the bag's value, no high-demand surge fee, no rain fee; the ride-time ring fee stays),
-- a free try-at-door fee, and joining sale drops pass_early_min (30) minutes early, which puts Pass holders ahead in
-- the queue when the drop starts (migration 190 waives the fees at checkout).
-- Buying works like a gift card: pass_buy makes a pending purchase ({pass_purchase_id, amount, days, paid}); the app
-- pays it through the razorpay-order Edge Function with {pass_purchase_id} (begin_pass_payment, register_pass_payment)
-- and the capture webhook (confirm_payment) activates it. With p_use_wallet and enough wallet money it is paid at once.
-- Each paid purchase adds pass_days from the later of now and the current end (renewing early stacks).
-- v1: no auto-renew and no refunds or cancellation; a pending purchase that is never paid just stays pending.

insert into app_config (key, value, is_public) values
  ('pass_price', '14900', false),
  ('pass_days', '30', false),
  ('pass_early_min', '30', false),
  ('pass_enabled', 'true', false)
on conflict (key) do nothing;

create table if not exists public.pass_purchases (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  amount bigint not null check (amount > 0),
  days int not null check (days > 0),
  status text not null default 'pending' check (status in ('pending', 'paid')),
  method text check (method in ('wallet', 'online')),
  provider_order_id text unique,
  provider_payment_id text unique,
  paid_at timestamptz,
  starts_at timestamptz,
  ends_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists pass_purchases_user_idx on public.pass_purchases (user_id, created_at desc);
create index if not exists pass_purchases_paid_idx on public.pass_purchases (paid_at desc) where status = 'paid';
alter table public.pass_purchases enable row level security;

-- Who holds a Pass, until when (one row a shopper; read on every quote).
create table if not exists public.pass_members (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  ends_at timestamptz not null
);
alter table public.pass_members enable row level security;

-- 20261030000122_creator_follows_pay_video.sql's kinds (creator included), plus 'pass'.
alter table public.wallet_entries drop constraint if exists wallet_entries_kind_check;
alter table public.wallet_entries add constraint wallet_entries_kind_check
  check (kind in ('gift_card', 'referral', 'order', 'refund', 'ops', 'creator', 'pass'));

-- The shopper's Pass is active now.
create or replace function public._pass_active(p_user uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from pass_members where user_id = p_user and ends_at > now())
$$;

-- A purchase is paid: it adds its days from the later of now and the current end, and the shopper is told.
create or replace function public._pass_paid(p_purchase uuid, p_method text, p_provider_payment text default null)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare
  p pass_purchases;
  starts timestamptz;
begin
  select * into p from pass_purchases where id = p_purchase for update;
  if p.id is null or p.status = 'paid' then
    return;
  end if;
  perform 1 from profiles where id = p.user_id for update;  -- one renewal at a time per shopper
  starts := greatest(now(), coalesce((select ends_at from pass_members where user_id = p.user_id), now()));
  update pass_purchases set status = 'paid', method = p_method, provider_payment_id = p_provider_payment, paid_at = now(),
                            starts_at = starts, ends_at = starts + make_interval(days => p.days)
  where id = p.id;
  insert into pass_members (user_id, ends_at) values (p.user_id, starts + make_interval(days => p.days))
  on conflict (user_id) do update set ends_at = excluded.ends_at;
  perform _notify(p.user_id, 'pass_active', 'Your Vestra Pass is on',
                  format('Free delivery and more until %s.', to_char(_ist(starts + make_interval(days => p.days)), 'FMDD Mon')),
                  jsonb_build_object('pass_purchase_id', p.id));
end $$;

-- The shopper's Pass: {active, ends_at, price, days, enabled, benefits: [text], saved_total (paise its benefits saved
-- on orders)}.
create or replace function public.my_pass() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  ends timestamptz := (select ends_at from pass_members where user_id = uid);
  early int := coalesce((_cfg('pass_early_min') #>> '{}')::int, 30);
begin
  return jsonb_build_object(
    'active', coalesce(ends > now(), false), 'ends_at', case when ends > now() then ends end,
    'price', coalesce((_cfg('pass_price') #>> '{}')::bigint, 14900),
    'days', coalesce((_cfg('pass_days') #>> '{}')::int, 30),
    'enabled', coalesce((_cfg('pass_enabled') #>> '{}')::boolean, true),
    'benefits', jsonb_build_array('Free delivery on every order', 'No high-demand or rain fee', 'Free try at the door')
                || case when early > 0 then jsonb_build_array(format('Join sale drops %s minutes early', early)) else '[]' end,
    'saved_total', (select coalesce(sum(pass_saved), 0) from orders where customer_id = uid and status <> 'cancelled'));
end $$;

-- Starts buying a Pass: {pass_purchase_id, amount, days, paid}. paid is true when p_use_wallet and the wallet covered
-- it (the Pass is on at once; the answer then also has pass, as my_pass gives it); otherwise pay online through the
-- razorpay-order Edge Function with {pass_purchase_id}.
create or replace function public.pass_buy(p_use_wallet boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['customer']::user_role[]);
  p pass_purchases;
begin
  if not coalesce((_cfg('pass_enabled') #>> '{}')::boolean, true) then
    perform _fail('PASS_OFF', 'Vestra Pass isn''t on sale right now.');
  end if;
  perform _checkout_limit(uid, 'pass');  -- 30 a minute (no pass_rate_per_min setting)
  -- Paying online reuses the shopper's own pending purchase from the last 30 minutes at today's price, so taps don't
  -- pile up rows. Paying from the wallet always makes a fresh one: a pending purchase may already have a Razorpay
  -- order that could still be paid.
  if not coalesce(p_use_wallet, false) then
    select * into p from pass_purchases
    where user_id = uid and status = 'pending' and created_at > now() - interval '30 minutes'
      and amount = coalesce((_cfg('pass_price') #>> '{}')::bigint, 14900)
      and days = coalesce((_cfg('pass_days') #>> '{}')::int, 30)
    order by created_at desc limit 1;
  end if;
  if p.id is null then
    insert into pass_purchases (user_id, amount, days)
    values (uid, coalesce((_cfg('pass_price') #>> '{}')::bigint, 14900), coalesce((_cfg('pass_days') #>> '{}')::int, 30))
    returning * into p;
  end if;
  if coalesce(p_use_wallet, false) then
    if _wallet_balance(uid) < p.amount then
      perform _fail('WALLET_LOW', 'Not enough money in your Vestra wallet. Pay online instead.');
    end if;
    perform _wallet_add(uid, -p.amount, 'pass', 'Vestra Pass');
    perform _pass_paid(p.id, 'wallet');
    return jsonb_build_object('pass_purchase_id', p.id, 'amount', p.amount, 'days', p.days, 'paid', true,
                              'pass', my_pass());
  end if;
  return jsonb_build_object('pass_purchase_id', p.id, 'amount', p.amount, 'days', p.days, 'paid', false);
end $$;

-- For the razorpay-order Edge Function: what to charge for this unpaid Pass purchase of the signed-in shopper, and the
-- Razorpay order it already has (provider_order_id; the Edge Function then reuses it instead of making a second one).
-- Starting a payment needs the Pass on sale (PASS_OFF) and a purchase under 30 minutes old at today's price and days
-- (PASS_STALE: buy again). A payment Razorpay has already taken is still honoured by confirm_payment.
create or replace function public.begin_pass_payment(p_purchase uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare p pass_purchases;
begin
  select * into p from pass_purchases where id = p_purchase and user_id = _uid();
  if p.id is null or p.status <> 'pending' then
    perform _fail('NOTHING_TO_PAY', 'This Pass doesn''t need a payment.');
  end if;
  if not coalesce((_cfg('pass_enabled') #>> '{}')::boolean, true) then
    perform _fail('PASS_OFF', 'Vestra Pass isn''t on sale right now.');
  end if;
  if p.created_at <= now() - interval '30 minutes'
     or p.amount <> coalesce((_cfg('pass_price') #>> '{}')::bigint, 14900)
     or p.days <> coalesce((_cfg('pass_days') #>> '{}')::int, 30) then
    perform _fail('PASS_STALE', 'This Pass offer has changed or timed out. Tap Buy again.');
  end if;
  return jsonb_build_object('pass_purchase_id', p.id, 'amount', p.amount, 'currency', 'INR',
                            'phone', (select phone from profiles where id = p.user_id),
                            'provider_order_id', p.provider_order_id);
end $$;

-- Service only (Edge Function): remembers the Razorpay order made for a Pass purchase. One per purchase: a purchase
-- that already has a different one is refused (NOTHING_TO_PAY), so a payment on the first can't be lost.
create or replace function public.register_pass_payment(p_purchase uuid, p_provider_order text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  update pass_purchases set provider_order_id = p_provider_order
  where id = p_purchase and status = 'pending' and (provider_order_id is null or provider_order_id = p_provider_order);
  if not found then
    perform _fail('NOTHING_TO_PAY', 'This Pass already has a payment started.');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Ops: {active (Passes on now), revenue_30d (paise paid in the last 30 days), purchases: the latest 50 paid ones
-- [{id, user_id, name, amount, days, status, method, paid_at, starts_at, ends_at, created_at}]} (no phone numbers).
create or replace function public.ops_passes() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return jsonb_build_object(
    'active', (select count(*) from pass_members where ends_at > now()),
    'revenue_30d', (select coalesce(sum(amount), 0) from pass_purchases
                    where status = 'paid' and paid_at > now() - interval '30 days'),
    'purchases', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', p.id, 'user_id', p.user_id, 'name', pr.full_name, 'amount', p.amount, 'days', p.days,
                    'status', p.status, 'method', p.method, 'paid_at', p.paid_at, 'starts_at', p.starts_at,
                    'ends_at', p.ends_at, 'created_at', p.created_at) order by p.paid_at desc), '[]')
                  from (select * from pass_purchases where status = 'paid' order by paid_at desc limit 50) p
                  join profiles pr on pr.id = p.user_id));
end $$;

-- 20261024000096_try_at_door_fee.sql, plus a Vestra Pass purchase (paid: the Pass is on, or extended).
-- 20261024000089_wallet_gift_referral.sql: a paid try-at-door fee confirms the order.
create or replace function public.confirm_payment(p_provider_order text, p_provider_payment text, p_method text, p_amount bigint)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p payments; o orders; c rider_cash; g gift_cards; pp pass_purchases;
begin
  -- A Vestra Pass.
  select * into pp from pass_purchases where provider_order_id = p_provider_order for update;
  if pp.id is not null then
    if pp.status <> 'pending' then
      return jsonb_build_object('ok', true, 'duplicate', true);
    end if;
    if p_amount <> pp.amount then
      perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', pp.amount, p_amount));
    end if;
    perform _pass_paid(pp.id, 'online', p_provider_payment);
    return jsonb_build_object('ok', true);
  end if;

  -- A gift card.
  select * into g from gift_cards where provider_order_id = p_provider_order for update;
  if g.id is not null then
    if g.status <> 'pending' then
      return jsonb_build_object('ok', true, 'duplicate', true);
    end if;
    if p_amount <> g.amount then
      perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', g.amount, p_amount));
    end if;
    perform _gift_card_paid(g.id, p_provider_payment);
    return jsonb_build_object('ok', true);
  end if;

  -- A rider's online cash deposit (a UPI QR code from rider-deposit-qr).
  select * into c from rider_cash where provider_order_id = p_provider_order for update;
  if c.id is not null then
    if c.status = 'done' then
      return jsonb_build_object('ok', true, 'duplicate', true);
    end if;
    if p_amount <> c.amount then
      perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', c.amount, p_amount));
    end if;
    update rider_cash set status = 'done', provider_payment_id = p_provider_payment where id = c.id;
    perform _cash_settled(c.rider_id, c.amount);
    return jsonb_build_object('ok', true);
  end if;

  select * into p from payments where provider_order_id = p_provider_order for update;
  if p.id is null then
    perform _fail('PAYMENT_NOT_FOUND', 'Unknown payment.');
  end if;
  if p.status = 'captured' then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;
  if p_amount <> p.amount then
    perform _fail('AMOUNT_MISMATCH', format('Expected %s, got %s.', p.amount, p_amount));
  end if;
  update payments set status = 'captured', provider_payment_id = p_provider_payment, method = p_method, paid_at = now()
  where id = p.id;
  select * into o from orders where id = p.order_id;
  if p.purpose = 'order' then
    update orders set payment_status = 'paid' where id = o.id;
    if o.status = 'placed' then
      perform _confirm(o.id);
    elsif o.status = 'cancelled' then
      perform _refund(o.id, p.amount, 'Paid after the order was cancelled');
    end if;
  elsif p.purpose = 'try_fee' then
    if o.status = 'placed' then
      perform _confirm(o.id);
    elsif o.status = 'cancelled' then
      perform _refund(o.id, p.amount, 'Paid after the order was cancelled');
    end if;
  end if;
  -- The customer paid cash and then the UPI QR as well: give the UPI payment back.
  if p.purpose = 'at_door' and exists (select 1 from payments where order_id = p.order_id and purpose = 'at_door'
                                       and status = 'captured' and id <> p.id) then
    perform _refund(o.id, p.amount, 'Paid at the door twice (cash and UPI)');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 20261124000157_sale_drops.sql, plus: a Vestra Pass holder may join pass_early_min minutes before the start. The
-- queue lets shoppers in by when they joined, so early joiners are first in when the sale starts.
-- Joins the queue (again at the back after a window ran out). Joining twice keeps your place.
create or replace function public.drop_join(p_drop uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['customer']::user_role[]);
  d drops;
  store uuid := _home_store(uid);
  early int := case when _pass_active(uid) then coalesce((_cfg('pass_early_min') #>> '{}')::int, 30) else 0 end;
begin
  select * into d from drops where id = p_drop;
  if d.id is null then
    perform _fail('DROP_NOT_FOUND', 'We couldn''t find that sale.');
  end if;
  if now() < d.starts_at - make_interval(mins => early) then
    perform _fail('DROP_NOT_STARTED', case when early > 0 then format('Pass holders can join %s minutes before the start.', early)
                                           else 'This sale hasn''t started yet.' end);
  end if;
  if now() >= d.ends_at then
    perform _fail('DROP_OVER', 'This sale has ended.');
  end if;
  if store is null then
    perform _fail('NOT_SERVICEABLE', 'Add an address we deliver to first.');
  end if;
  if d.store_ids is not null and not (store = any (d.store_ids)) then
    perform _fail('DROP_NOT_HERE', 'This sale isn''t on at your store.');
  end if;
  if (select count(*) from drop_tokens where drop_id = d.id and user_id = uid and order_id is not null)
     >= d.per_customer_limit then
    perform _fail('DROP_LIMIT', format('You''ve bought the most this sale allows (%s).', d.per_customer_limit));
  end if;
  if not exists (select 1 from drop_tokens where drop_id = d.id and store_id = store and order_id is null) then
    perform _fail('DROP_SOLD_OUT', 'This sale has sold out.');
  end if;
  insert into drop_queue (drop_id, user_id) values (d.id, uid)
  on conflict (drop_id, user_id) do update
    set seq = nextval('public.drop_queue_seq'), status = 'waiting', joined_at = now(), admitted_at = null,
        window_ends_at = null
    where drop_queue.status = 'expired' or (drop_queue.status = 'admitted' and drop_queue.window_ends_at <= now());
  return drop_status(d.id);
end $$;

-- 20261124000169_pay_breaker.sql plus register_pass_payment.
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
                               'otp_send_allowed', 'live_events_purge', 'payment_failed', 'register_pass_payment'];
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

-- 20261127000187_geo_search.sql (every key kept), plus the Vestra Pass settings: pass_price (paise, 100 to 1000000),
-- pass_days (1 to 366), pass_early_min (0 to 1440; 0 turns early drop access off) and pass_enabled (true or false);
-- and env can't be changed here (it switches the dev-only functions on).
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  other date;
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key = 'env' then
    perform _fail('NOT_ALLOWED', 'This setting can''t be changed here.');
  end if;
  if p_key = 'pay_breaker' then
    perform _fail('NOT_ALLOWED', 'Use the online payment switch.');
  end if;
  if p_key in ('pay_breaker_s', 'pay_breaker_min_shoppers', 'order_rate_per_min', 'order_rate_per_hour',
               'quote_rate_per_min', 'drop_rate_per_min')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pay_breaker_s' then 30 else 1 end
                                           and case p_key when 'pay_breaker_s' then 1800 when 'order_rate_per_hour' then 500
                                                          when 'pay_breaker_min_shoppers' then 100 else 300 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: switch-off time 30 to 1800 seconds, shoppers 1 to 100, orders 1 '
                                 'to 300 a minute (1 to 500 an hour), quotes and sale checks 1 to 300 a minute.');
  end if;
  if p_key in ('search_hints', 'popular_searches') and not (
       jsonb_typeof(p_value) = 'array'
       and jsonb_array_length(p_value) between 1 and 20
       and not exists (select 1 from jsonb_array_elements(p_value) w
                       where jsonb_typeof(w) <> 'string' or length(btrim(w #>> '{}')) not between 1 and 30)) then
    perform _fail('BAD_WORDS', 'Use 1 to 20 words or short phrases, each up to 30 letters.');
  end if;
  if p_key = 'surge_enabled' and jsonb_typeof(p_value) <> 'boolean' then
    perform _fail('BAD_SETTING', 'Use true or false.');
  end if;
  if p_key = 'surge_fee' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SURGE_FEE', 'The surge fee is in paise: a whole number from 0 to 10000 (₹0 to ₹100).');
  end if;
  if p_key in ('cash_limit', 'cash_limit_new', 'cash_new_rider_deliveries') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number (limits are in paise: 50000 = ₹500).');
  end if;
  if p_key = 'rider_cycle_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 5 and 120
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 5 to 120.');
  end if;
  if p_key in ('batch_max_orders', 'restock_cover_days', 'substitute_wait_s') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'substitute_wait_s' then 30 else 1 end
                                           and case p_key when 'batch_max_orders' then 5 when 'restock_cover_days' then 60
                                                          else 900 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: orders per trip 1 to 5 (1 turns batching off), cover days 1 to 60, '
                                 'substitute wait 30 to 900 seconds.');
  end if;
  if p_key in ('batch_max_drop_km', 'batch_kmph') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between case p_key when 'batch_kmph' then 5 else 0.1 end
                                           and case p_key when 'batch_kmph' then 60 else 10 end) then
    perform _fail('BAD_SETTING', 'Use a number: drop distance 0.1 to 10 km, speed 5 to 60 km/h.');
  end if;
  if p_key in ('rider_silent_s', 'near_push_m') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rider_silent_s' then 120 else 100 end
                                           and case p_key when 'rider_silent_s' then 900 else 3000 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: silent rider 120 to 900 seconds, near distance 100 to 3000 metres.');
  end if;
  if p_key = 'bag_hold_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 30
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 0 (off) to 30.');
  end if;
  if p_key in ('arrive_drop_m', 'rider_min_battery', 'pick_item_s', 'low_stock_alert_at') and not (
       jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pick_item_s' then 10 else 0 end
                                           and case p_key when 'arrive_drop_m' then 300 when 'pick_item_s' then 600
                                                          else 50 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: arrive distance 0 (off) to 300 metres, battery 0 (off) to 50%, '
                                 'pick time 10 to 600 seconds a piece, low stock 0 to 50 pieces.');
  end if;
  if p_key in ('rider_offline_battery', 'rider_online_battery') then
    if not (jsonb_typeof(p_value) = 'number'
            and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
            and (p_value #>> '{}')::numeric between 0 and case p_key when 'rider_offline_battery' then 50 else 100 end) then
      perform _fail('BAD_SETTING', 'Use a whole number: offline at 0 (off) to 50%, back online at 0 to 100%.');
    end if;
    if (case p_key when 'rider_offline_battery' then (p_value #>> '{}')::int > coalesce(_cfg('rider_online_battery')::int, 20)
                   else (p_value #>> '{}')::int < coalesce(_cfg('rider_offline_battery')::int, 12) end) then
      perform _fail('BAD_SETTING', 'The battery to go back online must be at least the one that takes a rider offline.');
    end if;
  end if;
  if p_key in ('rejection_limit', 'rejection_fee') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and case p_key when 'rejection_limit' then 50 else 100000 end
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number: skips 0 to 50, fee in paise 0 to 100000 (1000 = ₹10).');
  end if;
  if p_key = 'store_theme' and p_value not in ('"diwali"'::jsonb, '"default"'::jsonb) then
    perform _fail('BAD_SETTING', 'Use "diwali" or "default".');
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') then
    p_value := coalesce(p_value, 'null'); -- clearing a date arrives as SQL null: store it as "no date"
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') and jsonb_typeof(p_value) <> 'null' then
    if jsonb_typeof(p_value) <> 'string' or (p_value #>> '{}') !~ '^\d{4}-\d{2}-\d{2}$' then
      perform _fail('BAD_DATE', 'Use a date like "2026-10-20", or null for no date.');
    end if;
    begin
      perform (p_value #>> '{}')::date;
    exception when others then
      perform _fail('BAD_DATE', 'That date doesn''t exist.');
    end;
    select (value #>> '{}')::date into other from app_config
    where key = case p_key when 'store_theme_from' then 'store_theme_to' else 'store_theme_from' end;
    if other is not null and (case p_key when 'store_theme_from' then (p_value #>> '{}')::date > other
                                          else (p_value #>> '{}')::date < other end) then
      perform _fail('BAD_DATE', 'The end date can''t be before the start date.');
    end if;
  end if;
  -- Geofence (migration 174).
  if p_key in ('rain_ring_min', 'night_ring_min', 'peak_ring_min', 'rain_eta_add', 'rain_fee', 'peak_shrink_pressure')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rain_eta_add' then 0 when 'rain_fee' then 0
                                                          when 'peak_shrink_pressure' then 1 else 5 end
                                           and case p_key when 'rain_eta_add' then 60 when 'rain_fee' then 20000
                                                          when 'peak_shrink_pressure' then 50 else 30 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: rings 5 to 30 minutes, rain time 0 to 60 minutes, rain fee 0 to '
                                 '20000 paise (₹200), busy level 1 to 50.');
  end if;
  if p_key in ('night_from', 'night_to') and not (jsonb_typeof(p_value) = 'string'
       and (p_value #>> '{}') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') then
    perform _fail('BAD_SETTING', 'Use a time like "23:00".');
  end if;
  if p_key in ('mapbox_daily_directions', 'mapbox_daily_isochrone', 'mapbox_user_daily_directions',
               'mapbox_daily_geocode', 'mapbox_user_daily_geocode') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between 0 and 1000000) then
    perform _fail('BAD_SETTING', 'Use a whole number of calls a day, from 0 (none) to 1000000.');
  end if;
  -- Vestra Pass (189).
  if p_key in ('pass_price', 'pass_days', 'pass_early_min') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'pass_price' then 100 when 'pass_days' then 1 else 0 end
                                           and case p_key when 'pass_price' then 1000000 when 'pass_days' then 366
                                                          else 1440 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: price 100 to 1000000 paise (₹1 to ₹10,000), 1 to 366 days, '
                                 'early drop access 0 to 1440 minutes.');
  end if;
  if p_key = 'pass_enabled' and jsonb_typeof(p_value) <> 'boolean' then
    perform _fail('BAD_SETTING', 'Use true or false.');
  end if;
  -- Rider fences (migrations 180 to 182) and society suggestions (177).
  if p_key in ('arrive_store_m', 'gate_m', 'wrong_spot_m', 'left_zone_m', 'society_suggest_min')
     and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'arrive_store_m' then 20 when 'gate_m' then 10
                                                          when 'wrong_spot_m' then 50 when 'left_zone_m' then 200 else 2 end
                                           and case p_key when 'arrive_store_m' then 300 when 'gate_m' then 200
                                                          when 'wrong_spot_m' then 1000 when 'left_zone_m' then 10000
                                                          else 50 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: at the store 20 to 300 m, at the gate 10 to 200 m, wrong spot 50 '
                                 'to 1000 m, left the zone 200 to 10000 m, society suggestion 2 to 50 addresses.');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
