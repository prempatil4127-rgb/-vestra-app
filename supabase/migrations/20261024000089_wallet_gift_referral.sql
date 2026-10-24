-- Wallet, gift cards and refer and earn.
--
-- Wallet money spent on an order is recorded as a captured payment with purpose 'wallet'. Everything that already
-- caps refunds by what was paid (_refundable) counts it without changes; _refund sends real money back first and
-- the wallet share back to the wallet. What's left to pay online or at the door is the total minus the wallet part.

create table public.wallet_entries (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  amount bigint not null check (amount <> 0),
  kind text not null check (kind in ('gift_card', 'referral', 'order', 'refund', 'ops')),
  note text not null,
  order_id uuid references public.orders (id),
  created_at timestamptz not null default now()
);
create index wallet_entries_user_idx on public.wallet_entries (user_id, created_at desc);
alter table public.wallet_entries enable row level security;
create policy wallet_entries_own on public.wallet_entries for select using (user_id = _uid());

alter table public.payments drop constraint payments_purpose_check;
alter table public.payments add constraint payments_purpose_check check (purpose in ('order', 'at_door', 'wallet'));

create function public._wallet_balance(p_user uuid) returns bigint language sql stable as $$
  select coalesce(sum(amount), 0)::bigint from wallet_entries where user_id = p_user
$$;

-- Adds to (or, with a negative amount, takes from) a wallet. Locks the person so two spends can't overdraw it.
create function public._wallet_add(p_user uuid, p_amount bigint, p_kind text, p_note text, p_order uuid default null)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform 1 from profiles where id = p_user for update;
  if p_amount < 0 and _wallet_balance(p_user) + p_amount < 0 then
    perform _fail('WALLET_LOW', 'Not enough money in your Vestra wallet.');
  end if;
  insert into wallet_entries (user_id, amount, kind, note, order_id) values (p_user, p_amount, p_kind, p_note, p_order);
end $$;

-- Wallet money spent on this order (0 when none).
create function public._wallet_paid(p_order uuid) returns bigint language sql stable as $$
  select coalesce(sum(amount), 0)::bigint from payments where order_id = p_order and purpose = 'wallet' and status = 'captured'
$$;

create function public.my_wallet() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'balance', _wallet_balance(_uid()),
    'entries', (select coalesce(jsonb_agg(jsonb_build_object('amount', amount, 'kind', kind, 'note', note,
                                                              'created_at', created_at) order by created_at desc), '[]')
                from (select * from wallet_entries where user_id = _uid() order by created_at desc limit 50) e))
$$;

-- Gift cards. A card is bought online; once paid it gets a code the recipient (or the buyer) redeems into a wallet.
create table public.gift_cards (
  id uuid primary key default gen_random_uuid(),
  code text unique,
  amount bigint not null check (amount between 10000 and 1000000),
  buyer_id uuid not null references public.profiles (id),
  recipient_phone text not null check (recipient_phone ~ '^91[6-9][0-9]{9}$'),
  recipient_name text check (char_length(recipient_name) <= 60),
  message text check (char_length(message) <= 200),
  status text not null default 'pending' check (status in ('pending', 'active', 'redeemed')),
  provider_order_id text unique,
  provider_payment_id text unique,
  paid_at timestamptz,
  redeemed_by uuid references public.profiles (id),
  redeemed_at timestamptz,
  created_at timestamptz not null default now()
);
create index gift_cards_buyer_idx on public.gift_cards (buyer_id, created_at desc);
alter table public.gift_cards enable row level security;
create policy gift_cards_buyer on public.gift_cards for select using (buyer_id = _uid());

create function public._gift_code() returns text language sql volatile as $$
  select 'VG-' || upper(substr(md5(gen_random_uuid()::text), 1, 4)) || '-' || upper(substr(md5(gen_random_uuid()::text), 1, 4))
$$;

-- Starts buying a gift card. Amounts are whole rupees from Rs 100 to Rs 10,000. Pay with begin_gift_card_payment.
create function public.buy_gift_card(p_amount bigint, p_phone text, p_name text default null, p_message text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  phone text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  g gift_cards;
begin
  if p_amount is null or p_amount % 100 <> 0 or p_amount not between 10000 and 1000000 then
    perform _fail('BAD_AMOUNT', 'Pick an amount from Rs 100 to Rs 10,000.');
  end if;
  if length(phone) = 10 then
    phone := '91' || phone;
  end if;
  if phone !~ '^91[6-9][0-9]{9}$' then
    perform _fail('BAD_PHONE', 'Enter a 10-digit mobile number.');
  end if;
  insert into gift_cards (amount, buyer_id, recipient_phone, recipient_name, message)
  values (p_amount, _uid(), phone, nullif(trim(p_name), ''), nullif(trim(p_message), ''))
  returning * into g;
  return jsonb_build_object('gift_card_id', g.id, 'amount', g.amount);
end $$;

-- For the razorpay-order Edge Function: what to charge for this unpaid card of the signed-in buyer.
create function public.begin_gift_card_payment(p_card uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare g gift_cards;
begin
  select * into g from gift_cards where id = p_card and buyer_id = _uid();
  if g.id is null or g.status <> 'pending' then
    perform _fail('NOTHING_TO_PAY', 'This gift card doesn''t need a payment.');
  end if;
  return jsonb_build_object('gift_card_id', g.id, 'amount', g.amount, 'currency', 'INR',
                            'phone', (select phone from profiles where id = g.buyer_id));
end $$;

-- Service only (Edge Function): remembers the Razorpay order made for a card.
create function public.register_gift_card_payment(p_card uuid, p_provider_order text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  update gift_cards set provider_order_id = p_provider_order where id = p_card and status = 'pending';
  if not found then
    perform _fail('NOTHING_TO_PAY', 'This gift card doesn''t need a payment.');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- A paid card gets its code; the buyer and, if they already use Vestra, the recipient are told.
create function public._gift_card_paid(p_card uuid, p_provider_payment text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  g gift_cards;
  buyer text;
  who uuid;
begin
  update gift_cards set status = 'active', code = _gift_code(), paid_at = now(), provider_payment_id = p_provider_payment
  where id = p_card and status = 'pending' returning * into g;
  if g.id is null then
    return;
  end if;
  select coalesce(full_name, 'A friend') into buyer from profiles where id = g.buyer_id;
  perform _notify(g.buyer_id, 'gift_card_ready', 'Gift card ready',
                  format('Your %s gift card is ready. Code %s. Share it, or redeem it yourself.', _rs(g.amount), g.code),
                  jsonb_build_object('gift_card_id', g.id));
  select id into who from profiles where phone = g.recipient_phone and id <> g.buyer_id;
  if who is not null then
    perform _notify(who, 'gift_card_received', format('%s sent you a gift card', buyer),
                    format('%s to spend on Vestra. Code %s. Redeem it in Account, Wallet.%s', _rs(g.amount), g.code,
                           coalesce(' "' || g.message || '"', '')),
                    jsonb_build_object('gift_card_id', g.id));
  end if;
end $$;

-- Puts a gift card's money into the signed-in shopper's wallet. Each code works once.
create function public.redeem_gift_card(p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare g gift_cards;
begin
  select * into g from gift_cards where code = upper(trim(p_code)) for update;
  if g.id is null or g.status = 'pending' then
    perform _fail('GIFT_CARD_NOT_FOUND', 'That gift card code doesn''t look right. Check it and try again.');
  end if;
  if g.status = 'redeemed' then
    perform _fail('GIFT_CARD_USED', 'This gift card was already redeemed.');
  end if;
  update gift_cards set status = 'redeemed', redeemed_by = _uid(), redeemed_at = now() where id = g.id;
  perform _wallet_add(_uid(), g.amount, 'gift_card', 'Gift card ' || g.code);
  return my_wallet();
end $$;

-- Gift cards this shopper bought, newest first.
create function public.my_gift_cards() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'amount', amount, 'code', code, 'status', status,
                                               'recipient_phone', recipient_phone, 'recipient_name', recipient_name,
                                               'created_at', created_at) order by created_at desc), '[]')
  from gift_cards where buyer_id = _uid() and status <> 'pending'
$$;

-- Refer and earn: share a code; when a friend's first order is delivered, both get wallet money.
create table public.referral_codes (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  code text not null unique
);
create table public.referrals (
  referee_id uuid primary key references public.profiles (id) on delete cascade,
  referrer_id uuid not null references public.profiles (id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'rewarded')),
  created_at timestamptz not null default now(),
  rewarded_at timestamptz,
  check (referee_id <> referrer_id)
);
create index referrals_referrer_idx on public.referrals (referrer_id);
alter table public.referral_codes enable row level security;
alter table public.referrals enable row level security;
create policy referral_codes_own on public.referral_codes for select using (user_id = _uid());
create policy referrals_own on public.referrals for select using (referrer_id = _uid() or referee_id = _uid());

create function public._referral_reward() returns bigint language sql stable as $$
  select coalesce(_cfg('referral_reward')::bigint, 10000)
$$;

-- The shopper's code (made on first ask), what they earned and how many friends joined.
create function public.my_referral() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  c text;
begin
  select code into c from referral_codes where user_id = uid;
  while c is null loop
    begin
      insert into referral_codes (user_id, code)
      values (uid, upper(substr(md5(gen_random_uuid()::text), 1, 6)))
      returning code into c;
    exception when unique_violation then
      c := null; -- a clashing random code: try another
    end;
  end loop;
  return jsonb_build_object(
    'code', c, 'reward', _referral_reward(),
    'joined', (select count(*) from referrals where referrer_id = uid),
    'rewarded', (select count(*) from referrals where referrer_id = uid and status = 'rewarded'),
    'earned', (select coalesce(sum(amount), 0) from wallet_entries where user_id = uid and kind = 'referral'),
    'used_code', exists (select 1 from referrals where referee_id = uid),
    'can_use_code', not exists (select 1 from referrals where referee_id = uid)
                    and not exists (select 1 from orders where customer_id = uid and status <> 'cancelled'));
end $$;

-- A new shopper enters a friend's code before their first order.
create function public.use_referral_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  friend uuid;
begin
  select user_id into friend from referral_codes where code = upper(trim(p_code));
  if friend is null then
    perform _fail('CODE_NOT_FOUND', 'That code doesn''t look right. Check it with your friend.');
  end if;
  if friend = uid then
    perform _fail('OWN_CODE', 'That''s your own code. Share it with friends instead.');
  end if;
  if exists (select 1 from orders where customer_id = uid and status <> 'cancelled') then
    perform _fail('NOT_NEW', 'Friend codes work before your first order.');
  end if;
  if exists (select 1 from referrals where referee_id = friend and referrer_id = uid) then
    perform _fail('OWN_CODE', 'You invited this friend, so their code doesn''t work for you.');
  end if;
  insert into referrals (referee_id, referrer_id) values (uid, friend) on conflict (referee_id) do nothing;
  if not found then
    perform _fail('ALREADY_USED', 'You already used a friend''s code.');
  end if;
  return my_referral();
end $$;

-- When a referred shopper's first order is delivered, both people get the reward, once.
create function public._referral_on_delivery() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare r referrals;
begin
  if new.status <> 'delivered' or old.status = 'delivered' then
    return new;
  end if;
  update referrals set status = 'rewarded', rewarded_at = now()
  where referee_id = new.customer_id and status = 'pending' returning * into r;
  if r.referee_id is null then
    return new;
  end if;
  perform _wallet_add(r.referrer_id, _referral_reward(), 'referral', 'A friend joined Vestra');
  perform _wallet_add(r.referee_id, _referral_reward(), 'referral', 'Welcome gift from a friend');
  perform _notify(r.referrer_id, 'referral_reward', 'You earned ' || _rs(_referral_reward()),
                  'A friend you invited got their first order. The money is in your Vestra wallet.', '{}');
  perform _notify(r.referee_id, 'referral_reward', 'You earned ' || _rs(_referral_reward()),
                  'Thanks for joining through a friend. The money is in your Vestra wallet.', '{}');
  return new;
end $$;

create trigger orders_referral_reward after update of status on public.orders
for each row execute function public._referral_on_delivery();

-- Refunds: real money first (to the card or UPI it came from), then the wallet share straight back to the wallet.
-- With no wallet money on the order this does exactly what it did before (20261008000003_customer.sql).
create or replace function public._refund(p_order uuid, p_amount bigint, p_reason text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare
  pay uuid;
  rid uuid;
  w payments;
  wallet_left bigint;
  cash bigint;
  back bigint;
  wid uuid;
begin
  if p_amount <= 0 then
    return null;
  end if;
  select * into w from payments where order_id = p_order and purpose = 'wallet' and status = 'captured' limit 1;
  if w.id is null then
    cash := p_amount;
  else
    wallet_left := w.amount - coalesce((select sum(amount) from refunds where payment_id = w.id and status <> 'failed'), 0);
    cash := least(p_amount, greatest(_refundable(p_order) - wallet_left, 0));
    back := least(p_amount - cash, wallet_left);
  end if;
  if cash > 0 then
    select id into pay from payments where order_id = p_order and status = 'captured' and purpose <> 'wallet'
    order by (purpose = 'order') desc, paid_at desc limit 1;
    insert into refunds (order_id, payment_id, amount, reason, status)
    values (p_order, pay, cash, p_reason,
            case when cash > coalesce(_cfg('refund_approval_above')::bigint, 300000) then 'pending_approval'::refund_status
                 else 'processing'::refund_status end)
    returning id into rid;
  end if;
  if back > 0 then
    insert into refunds (order_id, payment_id, amount, reason, status) values (p_order, w.id, back, p_reason, 'processed')
    returning id into wid;
    perform _wallet_add((select customer_id from orders where id = p_order), back, 'refund',
                        p_reason || ' · ' || (select order_no from orders where id = p_order), p_order);
  end if;
  return coalesce(rid, wid);
end $$;

-- 20261008000003_customer.sql, plus the wallet share back on cancel.
create or replace function public._cancel(p_order uuid, p_from public.order_status[], p_reason text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _set_status(p_order, p_from, 'cancelled');
begin
  update orders set cancel_reason = p_reason where id = o.id;
  update inventory v set reserved = v.reserved - i.qty
  from order_items i where i.order_id = o.id and v.store_id = o.store_id and v.sku_id = i.sku_id;
  update deliveries set status = 'cancelled', offered_to = null, offer_expires_at = null where order_id = o.id;
  update drone_jobs set status = 'cancelled' where order_id = o.id and status not in ('delivered', 'cancelled', 'failed');
  if o.coupon_code is not null then
    update coupons set uses_left = uses_left + 1 where code = o.coupon_code and uses_left is not null;
  end if;
  if o.payment_status = 'paid' or _wallet_paid(o.id) > 0 then
    perform _refund(o.id, o.total, 'Order cancelled');
  end if;
  perform _notify(o.customer_id, 'order_cancelled', 'Order cancelled', format('%s was cancelled. %s', o.order_no,
                  case when o.payment_status = 'paid' or _wallet_paid(o.id) > 0 then 'Your refund has started.' else '' end),
                  jsonb_build_object('order_id', o.id));
end $$;
-- 20261017000030_surge.sql, plus p_use_wallet.
drop function public.place_order(uuid, jsonb, public.delivery_mode, boolean, public.payment_method, text, bigint);
create function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                   p_try_at_door boolean, p_payment public.payment_method,
                                   p_coupon text default null, p_expected_total bigint default null,
                                   p_use_wallet boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  q jsonb := _quote(uid, p_address, p_items, p_mode, p_coupon);
  store uuid := (q ->> 'store_id')::uuid;
  l record;
  o orders;
  a addresses;
  d uuid;
  jid uuid;
  used bigint := 0;
begin
  if not (q ->> 'ok')::boolean then
    perform _fail('BAG_CHANGED', 'Some items just sold out or changed. Check your bag.');
  end if;
  if p_expected_total is not null and p_expected_total <> (q ->> 'total')::bigint then
    perform _fail('PRICE_CHANGED', 'Delivery charges just changed. Check the new total and place your order again.');
  end if;
  if not (q ->> 'store_open')::boolean then
    perform _fail('STORE_CLOSED', 'Our store near you is closed right now.');
  end if;
  if q ->> 'coupon_error' is not null then
    perform _fail('COUPON_INVALID', q ->> 'coupon_error');
  end if;
  if p_mode = 'drone' and not (q ->> 'drone_available')::boolean then
    perform _fail('DRONE_UNAVAILABLE', 'Drone delivery isn''t available for this order. Choose rider delivery.');
  end if;
  if p_mode = 'drone' and p_try_at_door then
    perform _fail('TRY_ON_RIDER_ONLY', 'Try at the door works with rider delivery only.');
  end if;
  if p_mode = 'drone' and p_payment = 'pay_at_door' then
    perform _fail('PAY_ONLINE_FOR_DRONE', 'Drone orders are paid online.');
  end if;
  if p_payment = 'pay_at_door' and (q ->> 'total')::bigint > (q ->> 'pay_at_door_max')::bigint then
    perform _fail('PAY_ONLINE_REQUIRED',
                  format('Orders above %s need online payment.', _rs((q ->> 'pay_at_door_max')::bigint)));
  end if;

  -- Reserve stock. The WHERE clause and the inventory check constraint make overselling impossible.
  for l in select * from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int) loop
    update inventory set reserved = reserved + l.qty
    where store_id = store and sku_id = l.sku_id and on_hand - reserved >= l.qty;
    if not found then
      perform _fail('OUT_OF_STOCK', 'Someone just bought the last one. Check your bag.');
    end if;
  end loop;

  if q ->> 'coupon_code' is not null then
    update coupons set uses_left = uses_left - 1
    where code = q ->> 'coupon_code' and uses_left is not null and uses_left > 0;
    if not found and exists (select 1 from coupons where code = q ->> 'coupon_code' and uses_left is not null) then
      perform _fail('COUPON_INVALID', 'This coupon has run out.');
    end if;
  end if;

  select * into a from addresses where id = p_address;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, subtotal, delivery_fee, surge_fee, discount, total, coupon_code, eta_at, is_express)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'surge_fee')::bigint, (q ->> 'discount')::bigint,
          (q ->> 'total')::bigint, q ->> 'coupon_code', now() + make_interval(mins => (q ->> 'eta_min')::int),
          coalesce((q ->> 'express')::boolean, false))
  returning * into o;

  insert into order_items (order_id, sku_id, qty, unit_price)
  select o.id, x.sku_id, x.qty, x.price from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int, price bigint);

  insert into deliveries (order_id, mode, otp) values (o.id, p_mode, _otp()) returning id into d;
  if p_mode = 'drone' then
    insert into drone_jobs (order_id, partner, pad_id, payload_g)
    values (o.id, coalesce(_cfg('drone_partner') #>> '{}', 'manual'), a.drone_pad_id, (q ->> 'weight_g')::int)
    returning id into jid;
    update deliveries set drone_job_id = jid where id = d;
  end if;

  -- Wallet money goes first; whatever is left is paid online or at the door.
  if p_use_wallet then
    used := least(_wallet_balance(uid), o.total);
    if used > 0 then
      perform _wallet_add(uid, -used, 'order', o.order_no, o.id);
      insert into payments (order_id, purpose, amount, status, method, paid_at)
      values (o.id, 'wallet', used, 'captured', 'wallet', now());
    end if;
  end if;
  if p_payment = 'pay_at_door' then
    perform _confirm(o.id);
  elsif used > 0 and used = o.total then
    update orders set payment_status = 'paid' where id = o.id;
    perform _confirm(o.id);
  end if;
  select * into o from orders where id = o.id;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total,
                            'payment_method', o.payment_method, 'wallet_used', used, 'to_pay', o.total - used);
end $$;
-- 20261008000004_fulfilment.sql, charging what the wallet didn't cover.
create or replace function public.begin_online_payment(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare o orders;
begin
  select * into o from orders where id = p_order and customer_id = _uid();
  if o.id is null or o.status <> 'placed' or o.payment_method <> 'online' then
    perform _fail('NOTHING_TO_PAY', 'This order doesn''t need a payment.');
  end if;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'amount', o.total - _wallet_paid(o.id), 'currency', 'INR',
                            'name', o.address_snapshot ->> 'name', 'phone', o.address_snapshot ->> 'phone');
end $$;
-- 20261008000004_fulfilment.sql, charging what the wallet didn't cover.
create or replace function public.register_payment_order(p_order uuid, p_provider_order text, p_purpose text default 'order')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare o orders; pid uuid;
begin
  select * into o from orders where id = p_order;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'Unknown order.');
  end if;
  if p_purpose = 'order' then
    insert into payments (order_id, purpose, provider_order_id, amount) values (o.id, 'order', p_provider_order, o.total - _wallet_paid(o.id))
    returning id into pid;
  else
    update payments set provider_order_id = p_provider_order
    where id = (select id from payments where order_id = o.id and purpose = 'at_door' and status = 'created'
                order by created_at desc limit 1)
    returning id into pid;
  end if;
  if pid is null then
    perform _fail('NOTHING_TO_PAY', 'No payment is waiting for this order.');
  end if;
  return jsonb_build_object('payment_id', pid);
end $$;
-- 20261017000032_rider_cash.sql, plus gift card payments.
create or replace function public.confirm_payment(p_provider_order text, p_provider_payment text, p_method text, p_amount bigint)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p payments; o orders; c rider_cash; g gift_cards;
begin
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
  end if;
  -- The customer paid cash and then the UPI QR as well: give the UPI payment back.
  if p.purpose = 'at_door' and exists (select 1 from payments where order_id = p.order_id and purpose = 'at_door'
                                       and status = 'captured' and id <> p.id) then
    perform _refund(o.id, p.amount, 'Paid at the door twice (cash and UPI)');
  end if;
  return jsonb_build_object('ok', true);
end $$;
-- 20261008000004_fulfilment.sql, minus the wallet share.
create or replace function public.rider_finalize(p_order uuid, p_returned jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  x record;
  kept bigint;
  v_final bigint;
  rid uuid;
  wallet bigint := _wallet_paid(p_order);
  due bigint;
begin
  select * into o from orders where id = d.order_id for update;
  if o.status not in ('arrived', 'trying_on') then
    perform _fail('BAD_STATUS', 'Mark yourself arrived first.');
  end if;
  if o.final_total is not null then
    perform _fail('ALREADY_FINALIZED', 'The bill for this order is already settled.');
  end if;
  if jsonb_array_length(coalesce(p_returned, '[]')) > 0 then
    if not o.try_at_door then
      perform _fail('NO_TRY_ON', 'This order doesn''t include try at the door.');
    end if;
    insert into returns (order_id, kind, reason, status) values (o.id, 'at_door', 'Returned at the door', 'requested')
    returning id into rid;
    for x in select * from jsonb_to_recordset(p_returned) as t(order_item_id uuid, qty int) loop
      update order_items set returned_qty = x.qty
      where id = x.order_item_id and order_id = o.id and x.qty between 1 and qty;
      if not found then
        perform _fail('BAD_RETURN_ITEM', 'Check the returned pieces and try again.');
      end if;
      insert into return_items (return_id, order_item_id, qty) values (rid, x.order_item_id, x.qty);
    end loop;
  end if;

  select coalesce(sum(unit_price * (qty - returned_qty)), 0) into kept from order_items where order_id = o.id;
  v_final := kept + o.delivery_fee - least(o.discount, kept);
  update orders set final_total = v_final where id = o.id;
  due := v_final - wallet;

  if o.payment_method = 'online' and o.payment_status = 'paid' and o.total > v_final then
    perform _refund(o.id, o.total - v_final, 'Returned at the door');
  elsif o.payment_method = 'pay_at_door' and due > 0 then
    insert into payments (order_id, purpose, amount) values (o.id, 'at_door', due);
  elsif o.payment_method = 'pay_at_door' and due < 0 then
    perform _refund(o.id, -due, 'Returned at the door');
  end if;
  return jsonb_build_object('final_total', v_final, 'kept_subtotal', kept,
                            'amount_due', case when o.payment_method = 'pay_at_door' then greatest(due, 0) else 0 end,
                            'refund', case when o.payment_method = 'online' then greatest(o.total - v_final, 0) else 0 end);
end $$;
-- 20261008000004_fulfilment.sql, with nothing to collect when the wallet covered the bill.
create or replace function public.rider_complete(p_order uuid, p_otp text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  pay jsonb;
  max_tries int := 5;
begin
  select * into o from orders where id = d.order_id;
  if o.status not in ('arrived', 'trying_on') then
    perform _fail('BAD_STATUS', 'Mark yourself arrived first.');
  end if;
  if o.final_total is null then
    perform rider_finalize(o.id, '[]');
    select * into o from orders where id = o.id;
  end if;
  if o.payment_method = 'pay_at_door' and o.final_total - _wallet_paid(o.id) > 0
     and not exists (select 1 from payments where order_id = o.id and purpose = 'at_door' and status = 'captured') then
    perform _fail('PAYMENT_PENDING', 'Waiting for the customer''s UPI payment.');
  end if;
  if d.otp_attempts >= max_tries then
    perform _fail('OTP_LOCKED', 'Too many wrong codes. Call Vestra support to finish this delivery.');
  end if;
  if coalesce(trim(p_otp), '') <> d.otp then
    update deliveries set otp_attempts = otp_attempts + 1 where id = d.id;
    return jsonb_build_object('ok', false, 'error', 'BAD_OTP', 'attempts_left', max_tries - d.otp_attempts - 1);
  end if;

  update deliveries set status = 'delivered', done_at = now() where id = d.id;
  perform _set_status(o.id, array['arrived', 'trying_on']::order_status[], 'delivered');
  if o.payment_method = 'pay_at_door' then
    update orders set payment_status = 'paid' where id = o.id;
  end if;
  update drone_jobs set status = 'delivered' where order_id = o.id;
  pay := _rider_pay(o.id);
  insert into rider_earnings (rider_id, order_id, kind, amount)
  values (d.rider_id, o.id, 'base', (pay ->> 'base')::bigint), (d.rider_id, o.id, 'distance', (pay ->> 'distance')::bigint)
  on conflict do nothing;
  perform _notify(o.customer_id, 'delivered', 'Delivered', format('%s is delivered. Enjoy!', o.order_no),
                  jsonb_build_object('order_id', o.id));
  return jsonb_build_object('ok', true);
end $$;
-- 20261017000030_surge.sql, plus the wallet share of the bill.
create or replace function public.order_detail(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  d deliveries;
  window_h int := coalesce(_cfg('return_window_hours')::int, 24);
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  select * into d from deliveries where order_id = o.id;
  return jsonb_build_object(
    'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
    'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee, 'surge_fee', o.surge_fee, 'discount', o.discount,
    'total', o.total, 'final_total', o.final_total, 'coupon_code', o.coupon_code, 'eta_at', o.eta_at,
    'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'delivered_at', o.delivered_at,
    'cancelled_at', o.cancelled_at, 'cancel_reason', o.cancel_reason, 'rating', o.rating,
    'address', o.address_snapshot,
    'store', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
              from stores where id = o.store_id),
    'items', _order_items_json(o.id),
    'delivery', jsonb_build_object(
      'status', d.status, 'otp', d.otp, 'assigned_at', d.assigned_at, 'picked_at', d.picked_at,
      'arrived_at', d.arrived_at,
      'rider_name', (select coalesce(full_name, 'Your rider') from profiles where id = d.rider_id),
      'rider_location', (select jsonb_build_object('lat', _lat(location), 'lng', _lng(location), 'at', recorded_at)
                         from rider_locations where order_id = o.id order by recorded_at desc limit 1)),
    'drone', (select jsonb_build_object('status', j.status, 'eta_at', j.eta_at, 'society', pd.society,
                                        'lat', _lat(pd.location), 'lng', _lng(pd.location))
              from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id),
    'amount_due', case when o.payment_method = 'pay_at_door' and o.status not in ('delivered', 'completed', 'cancelled',
                                                                                   'return_requested')
                       then greatest(coalesce(o.final_total, o.total) - _wallet_paid(o.id), 0) else 0 end,
    'wallet_used', _wallet_paid(o.id),
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', amount, 'status', status, 'reason', reason,
                                                             'created_at', created_at) order by created_at), '[]')
                from refunds where order_id = o.id),
    'returns', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'status', r.status,
                                                             'reason', r.reason) order by r.created_at), '[]')
                from returns r where r.order_id = o.id),
    'can_cancel', o.status in ('placed', 'confirmed'),
    'can_return', o.status = 'delivered' and o.delivered_at > now() - make_interval(hours => window_h)
                  and exists (select 1 from order_items where order_id = o.id and qty > returned_qty),
    'timeline', (select coalesce(jsonb_agg(jsonb_build_object('status', after ->> 'status', 'at', created_at)
                                           order by id), '[]')
                 from audit_logs where table_name = 'orders' and action = 'status' and row_id = o.id::text));
end $$;
select public._apply_grants();
