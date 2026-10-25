-- Try at the door costs a fee (try_at_door_fee, Rs 50), on top of delivery.
--   Prepaid orders pay it with the order. Pay-at-door orders pay it online first: the order waits as 'placed' until
--   the fee is paid, then the rest is paid at the door.
--   Kept when the shopper cancels or hands everything back; refunded when Vestra cancels.
--   Exchanges add no new fee: a size at the same price is free, a pricier one costs only the difference, at the door.
--
-- _prepaid is what was paid before the door (wallet + the fee paid in advance); door bills subtract it.

alter table public.orders add column try_fee bigint not null default 0 check (try_fee >= 0);
insert into app_config (key, value, is_public) values ('try_at_door_fee', '5000', true) on conflict (key) do nothing;

alter table public.payments drop constraint payments_purpose_check;
alter table public.payments add constraint payments_purpose_check check (purpose in ('order', 'at_door', 'wallet', 'try_fee'));

create function public._prepaid(p_order uuid) returns bigint language sql stable as $$
  select coalesce(sum(amount), 0)::bigint from payments
  where order_id = p_order and purpose in ('wallet', 'try_fee') and status = 'captured'
$$;

-- What must be paid online before the order is confirmed: the whole bill for online orders, the try-at-door fee
-- for pay-at-door ones (less any wallet money), nothing once confirmed.
create function public._pay_now(p_order uuid) returns bigint language sql stable as $$
  select case when o.status <> 'placed' then 0
              when o.payment_method = 'online'
                then greatest(o.total - _wallet_paid(o.id)
                              - coalesce((select sum(amount) from payments where order_id = o.id and purpose = 'order'
                                           and status = 'captured'), 0), 0)
              else greatest(least(o.try_fee, o.total) - _prepaid(o.id), 0) end::bigint
  from orders o where o.id = p_order
$$;

-- 20261024000089_wallet_gift_referral.sql, plus the try-at-door fee.
create or replace function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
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
  fee bigint := case when p_try_at_door then coalesce(_cfg('try_at_door_fee')::bigint, 5000) else 0 end;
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
                      payment_method, subtotal, delivery_fee, surge_fee, discount, total, coupon_code, eta_at, is_express, try_fee)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'surge_fee')::bigint, (q ->> 'discount')::bigint,
          (q ->> 'total')::bigint + fee, q ->> 'coupon_code', now() + make_interval(mins => (q ->> 'eta_min')::int),
          coalesce((q ->> 'express')::boolean, false), fee)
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
    if _pay_now(o.id) = 0 then
      perform _confirm(o.id);  -- otherwise it waits for the try-at-door fee to be paid online
    end if;
  elsif used > 0 and used = o.total then
    update orders set payment_status = 'paid' where id = o.id;
    perform _confirm(o.id);
  end if;
  select * into o from orders where id = o.id;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total,
                            'payment_method', o.payment_method, 'wallet_used', used, 'to_pay', o.total - used,
                            'try_fee', o.try_fee, 'pay_now', _pay_now(o.id));
end $$;

-- 20261024000089_wallet_gift_referral.sql: pay-at-door orders pay the try-at-door fee here.
create or replace function public.begin_online_payment(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare o orders;
begin
  select * into o from orders where id = p_order and customer_id = _uid();
  if o.id is null or _pay_now(o.id) = 0 then
    perform _fail('NOTHING_TO_PAY', 'This order doesn''t need a payment.');
  end if;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'amount', _pay_now(o.id), 'currency', 'INR',
                            'name', o.address_snapshot ->> 'name', 'phone', o.address_snapshot ->> 'phone');
end $$;

-- 20261024000089_wallet_gift_referral.sql: a pay-at-door order's online payment is its try-at-door fee.
create or replace function public.register_payment_order(p_order uuid, p_provider_order text, p_purpose text default 'order')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare o orders; pid uuid;
begin
  select * into o from orders where id = p_order;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'Unknown order.');
  end if;
  if p_purpose = 'order' then
    insert into payments (order_id, purpose, provider_order_id, amount)
    values (o.id, case when o.payment_method = 'pay_at_door' then 'try_fee' else 'order' end, p_provider_order, _pay_now(o.id))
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

-- 20261024000089_wallet_gift_referral.sql: a paid try-at-door fee confirms the order.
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

-- 20261024000089_wallet_gift_referral.sql: the fee is part of the bill; what was paid before the door is taken off.
create or replace function public.rider_finalize(p_order uuid, p_returned jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  x record;
  kept bigint;
  v_final bigint;
  rid uuid;
  wallet bigint := _prepaid(p_order);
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
  v_final := kept + o.delivery_fee + o.try_fee - least(o.discount, kept);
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

-- 20261024000089_wallet_gift_referral.sql: nothing to collect when the bill was paid before the door.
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
  if o.payment_method = 'pay_at_door' and o.final_total - _prepaid(o.id) > 0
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

-- 20261024000092_wallet_rider_referral_fixes.sql, plus the fee and what is due now.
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
                       then greatest(coalesce(o.final_total, o.total) - _prepaid(o.id), 0) else 0 end,
    'try_fee', o.try_fee, 'pay_now', _pay_now(o.id), 'prepaid', _prepaid(o.id),
    'wallet_used', _wallet_paid(o.id),
    'exchange_of', (select order_no from orders x where x.id = o.exchange_of),
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', rf.amount, 'status', rf.status, 'reason', rf.reason,
                                                             'created_at', rf.created_at,
                                                             'to_wallet', coalesce(pm.purpose = 'wallet', false))
                                          order by rf.created_at), '[]')
                from refunds rf left join payments pm on pm.id = rf.payment_id where rf.order_id = o.id),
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

-- 20261024000092_wallet_rider_referral_fixes.sql: the rider collects what was not paid before the door.
create or replace function public.rider_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'online', coalesce(rp.is_online, false), 'kyc_status', rp.kyc_status,
    'skips', jsonb_build_object('today', _skips_today(uid), 'limit', coalesce(_cfg('rejection_limit')::int, 3),
                                'fee', coalesce(_cfg('rejection_fee')::bigint, 1000), 'over', _over_skips(uid)),
    'cash', jsonb_build_object('held', _cash_held(uid), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid)),
    'returning', rp.returning_since is not null, 'back_at_store_m', coalesce(_cfg('back_at_store_m')::int, 200),
    'home', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
             from stores where id = rp.home_store_id),
    'offer', (select jsonb_build_object(
                'order_id', o.id, 'order_no', o.order_no, 'mode', o.delivery_mode,
                'expires_in', greatest(ceil(extract(epoch from d.offer_expires_at - now())), 0),
                'pickup', case when o.delivery_mode = 'drone'
                               then (select pd.society from drone_jobs j join drone_pads pd on pd.id = j.pad_id
                                     where j.order_id = o.id)
                               else (select name from stores where id = o.store_id) end,
                'drop', coalesce(o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark', 'Customer'),
                'items', (select sum(qty) from order_items where order_id = o.id),
                'try_at_door', o.try_at_door, 'pay', _rider_pay(o.id))
              from deliveries d join orders o on o.id = d.order_id
              where d.offered_to = uid and d.status = 'offered' and d.offer_expires_at > now()
              order by d.offer_expires_at limit 1),
    'active', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_status', d.status,
                 'mode', o.delivery_mode, 'try_at_door', o.try_at_door, 'payment_method', o.payment_method,
                 'eta_at', o.eta_at,
                 'payment_status', o.payment_status, 'total', o.total, 'final_total', o.final_total,
                 'amount_due', case when o.payment_method = 'pay_at_door' then greatest(o.final_total - _prepaid(o.id), 0) end,
                 'collect', (select string_agg(format('%s, size %s', p.title, k.size), ' + ')
                             from returns r join return_items ri on ri.return_id = r.id
                             join order_items i on i.id = ri.order_item_id join skus k on k.id = i.sku_id
                             join products p on p.id = k.product_id
                             where r.exchange_order_id = o.id and r.status = 'requested'),
                 'door_payment', (select status from payments where order_id = o.id and purpose = 'at_door'
                                  order by created_at desc limit 1),
                 'store', (select jsonb_build_object('name', name, 'address', address, 'lat', _lat(location),
                                                     'lng', _lng(location)) from stores where id = o.store_id),
                 'drop', o.address_snapshot - 'phone' - 'name',
                 'customer', jsonb_build_object('name', coalesce(o.address_snapshot ->> 'name', 'Customer'),
                                                'phone_last4', right(o.address_snapshot ->> 'phone', 4)),
                 'items', _order_items_json(o.id), 'pay', _rider_pay(o.id))
                 order by d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')),
    'today', (select jsonb_build_object('deliveries', count(distinct order_id), 'earnings', coalesce(sum(amount), 0))
              from rider_earnings where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today));
end $$;

-- 20261024000089_wallet_gift_referral.sql: a shopper who cancels keeps no claim to the try-at-door fee; Vestra cancelling refunds it.
drop function public._cancel(uuid, public.order_status[], text);
create function public._cancel(p_order uuid, p_from public.order_status[], p_reason text,
                               p_keep_try_fee boolean default false) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _set_status(p_order, p_from, 'cancelled');
  back bigint := greatest(_refundable(p_order) - case when p_keep_try_fee then o.try_fee else 0 end, 0);
begin
  update orders set cancel_reason = p_reason where id = o.id;
  update inventory v set reserved = v.reserved - i.qty
  from order_items i where i.order_id = o.id and v.store_id = o.store_id and v.sku_id = i.sku_id;
  update deliveries set status = 'cancelled', offered_to = null, offer_expires_at = null where order_id = o.id;
  update drone_jobs set status = 'cancelled' where order_id = o.id and status not in ('delivered', 'cancelled', 'failed');
  if o.coupon_code is not null then
    update coupons set uses_left = uses_left + 1 where code = o.coupon_code and uses_left is not null;
  end if;
  if back > 0 then
    perform _refund(o.id, back, 'Order cancelled');
  end if;
  perform _notify(o.customer_id, 'order_cancelled', 'Order cancelled', format('%s was cancelled. %s', o.order_no,
                  case when back > 0 then 'Your refund has started.' else '' end
                  || case when p_keep_try_fee and o.try_fee > 0 then ' The try-at-door fee isn''t refunded.' else '' end),
                  jsonb_build_object('order_id', o.id));
end $$;

-- 20261008000003_customer.sql: the shopper's own cancel keeps the try-at-door fee.
create or replace function public.cancel_order(p_order uuid, p_reason text default 'Cancelled by customer') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); o orders;
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if is_ops() then
    perform _cancel(o.id, array['placed', 'confirmed', 'picking', 'packed']::order_status[], p_reason);
  else
    perform _cancel(o.id, array['placed', 'confirmed']::order_status[], coalesce(p_reason, 'Cancelled by customer'), true);
  end if;
  return order_detail(o.id);
end $$;

-- 20261008000004_fulfilment.sql: also orders whose try-at-door fee was never paid.
create or replace function public.expire_unpaid_orders() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0;
begin
  for r in select id from orders where status = 'placed' and (payment_method = 'online' or try_fee > 0)
           and placed_at < now() - make_interval(mins => coalesce(_cfg('payment_timeout_min')::int, 15)) loop
    perform _cancel(r.id, array['placed']::order_status[], 'Payment not completed');
    n := n + 1;
  end loop;
  return n;
end $$;

-- 20261024000090_exchange_reviews_appearance.sql: a pricier size costs only the difference, paid at the door.
create or replace function public.request_exchange(p_order uuid, p_order_item uuid, p_sku uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  i order_items;
  was skus;
  s skus;
  n orders;
  rid uuid;
  mins int;
begin
  select * into o from orders where id = p_order and customer_id = uid for update;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status <> 'delivered'
     or o.delivered_at < now() - make_interval(hours => coalesce(_cfg('return_window_hours')::int, 24)) then
    perform _fail('RETURN_CLOSED', 'Exchanges are open for 24 hours after delivery.');
  end if;
  select * into i from order_items where id = p_order_item and order_id = o.id;
  if i.id is null or i.qty - i.returned_qty < 1 then
    perform _fail('BAD_RETURN_ITEM', 'This piece can''t be exchanged.');
  end if;
  select * into was from skus where id = i.sku_id;
  select * into s from skus where id = p_sku and product_id = was.product_id and is_active;
  if s.id is null or s.id = was.id then
    perform _fail('PICK_ANOTHER_SIZE', 'Pick a different size or colour of the same piece.');
  end if;
  if s.price < i.unit_price then
    perform _fail('SIZE_PRICE_DIFFERS', 'That size costs less. Return this one and order the size you want.');
  end if;
  update inventory set reserved = reserved + 1 where store_id = o.store_id and sku_id = s.id and on_hand - reserved >= 1;
  if not found then
    perform _fail('OUT_OF_STOCK', 'That size is sold out at your store right now.');
  end if;

  insert into returns (order_id, kind, reason) values (o.id, 'after_delivery', format('Exchange for %s %s', s.colour, s.size))
  returning id into rid;
  insert into return_items (return_id, order_item_id, qty) values (rid, i.id, 1);
  perform _set_status(o.id, array['delivered']::order_status[], 'return_requested');

  select rider_eta_min into mins from zones where id = o.zone_id;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, payment_status, subtotal, delivery_fee, discount, total, eta_at, exchange_of)
  values (o.customer_id, o.store_id, o.zone_id, o.address_id, o.address_snapshot, 'rider', false,
          'pay_at_door', case when s.price > i.unit_price then 'pending' else 'paid' end::payment_state,
          s.price, 0, i.unit_price, s.price - i.unit_price, now() + make_interval(mins => coalesce(mins, 30)), o.id)
  returning * into n;
  insert into order_items (order_id, sku_id, qty, unit_price) values (n.id, s.id, 1, s.price);
  insert into deliveries (order_id, mode, otp) values (n.id, 'rider', _otp());
  update returns set exchange_order_id = n.id where id = rid;
  perform _confirm(n.id);
  perform _notify(uid, 'exchange_booked', 'Exchange booked',
                  format('Size %s is on its way as %s.%s Keep the old piece ready: we''ll collect it within 24 hours.',
                         s.size, n.order_no,
                         case when s.price > i.unit_price then format(' Pay %s at the door.', _rs(s.price - i.unit_price)) else '' end),
                  jsonb_build_object('order_id', n.id));
  return jsonb_build_object('order_id', n.id, 'order_no', n.order_no);
end $$;

select public._apply_grants();
