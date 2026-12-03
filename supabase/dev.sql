-- dev-only: never run this on production. Lets the apps finish payments and drone flights
-- without Razorpay or a drone partner. Every function refuses to run unless app_config.env is "dev".

create function public._dev_only() returns void language plpgsql stable as $$
begin
  if coalesce(_cfg('env') #>> '{}', '') <> 'dev' then
    perform _fail('DEV_ONLY', 'This only works on the development backend.');
  end if;
end $$;

-- Pretends Razorpay captured the customer's online payment.
create function public.dev_pay(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders; due bigint;
begin
  perform _dev_only();
  select * into o from orders where id = p_order and (customer_id = _uid() or is_ops());
  due := _pay_now(o.id);
  if o.id is null or due = 0 then
    perform _fail('NOTHING_TO_PAY', 'This order doesn''t need a payment.');
  end if;
  perform register_payment_order(o.id, 'dev_order_' || o.id, 'order');
  perform confirm_payment('dev_order_' || o.id, 'dev_pay_' || gen_random_uuid(), 'upi', due);
  return order_detail(o.id);
end $$;

-- Pretends Razorpay captured the payment for a gift card the signed-in shopper is buying.
create function public.dev_pay_gift_card(p_card uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare g jsonb;
begin
  perform _dev_only();
  g := begin_gift_card_payment(p_card);
  perform register_gift_card_payment(p_card, 'dev_gift_' || p_card);
  perform confirm_payment('dev_gift_' || p_card, 'dev_pay_' || gen_random_uuid(), 'upi', (g ->> 'amount')::bigint);
  return my_gift_cards();
end $$;

-- Pretends Razorpay captured the payment for a Vestra Pass the signed-in shopper is buying (pass_buy first).
create function public.dev_pay_pass(p_purchase uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare p jsonb;
begin
  perform _dev_only();
  p := begin_pass_payment(p_purchase);
  perform register_pass_payment(p_purchase, 'dev_pass_' || p_purchase);
  perform confirm_payment('dev_pass_' || p_purchase, 'dev_pay_' || gen_random_uuid(), 'upi', (p ->> 'amount')::bigint);
  return my_pass();
end $$;

-- Pretends the customer paid the rider's UPI QR code.
create function public.dev_pay_door(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare due jsonb;
begin
  perform _dev_only();
  due := door_payment_due(p_order);
  perform register_payment_order(p_order, 'dev_door_' || (due ->> 'payment_id'), 'at_door');
  perform confirm_payment('dev_door_' || (due ->> 'payment_id'), 'dev_upi_' || gen_random_uuid(), 'upi',
                          (due ->> 'amount')::bigint);
  return rider_jobs();
end $$;

-- Pretends the drone partner reported a flight update.
create function public.dev_drone(p_order uuid, p_status public.drone_status) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _dev_only();
  if not (is_ops() or exists (select 1 from orders where id = p_order
                              and (customer_id = _uid() or store_id = my_store_id()))) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  return drone_event(p_order, p_status, null, jsonb_build_object('source', 'dev'));
end $$;

-- Pretends the rider paid all the cash they hold by UPI from the Cash screen.
create function public.dev_rider_deposit() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  held bigint := _cash_held(uid);
  ref text := 'dev_deposit_' || gen_random_uuid();
begin
  perform _dev_only();
  perform register_rider_deposit(uid, ref, held);
  perform confirm_payment(ref, 'dev_upi_' || gen_random_uuid(), 'upi', held);
  return rider_cash_summary();
end $$;

select public._apply_grants();
