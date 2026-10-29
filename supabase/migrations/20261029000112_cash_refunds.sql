-- Refunds on cash paid at the door can't go back through Razorpay: the worker marked them failed and nobody heard.
-- Now the shopper picks: Vestra wallet straight away, or a UPI ID that ops pay by hand and mark paid in Console.
-- Ops can also mark a failed refund paid once they've sorted it out by hand.

alter table public.refunds
  add column payout_upi text check (payout_upi ~ '^[A-Za-z0-9._-]{2,64}@[A-Za-z]{2,64}$'),
  add column payout_ref text check (char_length(btrim(payout_ref)) between 4 and 40);

create function public._is_cash(p_payment uuid) returns boolean language sql stable as $$
  select exists (select 1 from payments where id = p_payment and method = 'cash')
$$;

-- Tell the shopper to pick, as soon as a cash refund is cleared to go out (on creation, or when ops approve it).
create function public._ask_cash_refund() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.status <> 'processing' or new.payout_upi is not null or not _is_cash(new.payment_id)
     or (tg_op = 'UPDATE' and old.status = 'processing') then
    return new;
  end if;
  perform _notify(o.customer_id, 'refund_choice', 'How do you want your refund?',
                  format('%s for %s is ready. Pick your Vestra wallet or a UPI ID in Account › Refunds.', _rs(new.amount), o.order_no),
                  jsonb_build_object('order_id', o.id, 'refund_id', new.id))
  from orders o where o.id = new.order_id;
  return new;
end $$;
create trigger ask_cash_refund after insert or update of status on public.refunds
  for each row execute function public._ask_cash_refund();

-- Copied from 20261022000072_refund_claim.sql; leaves cash refunds out, since Razorpay can't send them.
create or replace function public.refunds_to_process() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare todo jsonb;
begin
  with claimed as (
    update refunds r set sent_at = now()
    where r.id in (select id from refunds
                   where status = 'processing' and provider_refund_id is null and sent_at is null
                     and not _is_cash(payment_id)
                   for update skip locked)
    returning r.*)
  select coalesce(jsonb_agg(jsonb_build_object('refund_id', c.id, 'amount', c.amount, 'order_no', o.order_no,
                                               'provider_payment_id', p.provider_payment_id)), '[]')
  into todo
  from claimed c join orders o on o.id = c.order_id left join payments p on p.id = c.payment_id;
  return todo;
end $$;

-- The shopper's pick. No UPI ID means the wallet, which is instant.
create function public.choose_refund(p_refund uuid, p_upi text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  r refunds;
  v_upi text := nullif(btrim(p_upi), '');
begin
  select f.* into r from refunds f join orders o on o.id = f.order_id
  where f.id = p_refund and o.customer_id = _uid() and _is_cash(f.payment_id) for update of f;
  if r.id is null then
    perform _fail('REFUND_NOT_FOUND', 'We couldn''t find that refund.');
  elsif r.status = 'pending_approval' then
    perform _fail('REFUND_NOT_READY', 'We''re still checking this refund. We''ll tell you when you can pick.');
  elsif r.status <> 'processing' or r.payout_upi is not null then
    perform _fail('REFUND_CHOSEN', 'You''ve already picked how to get this refund.');
  end if;
  if v_upi is null then
    perform _wallet_add(_uid(), r.amount, 'refund', r.reason || ' · ' || (select order_no from orders where id = r.order_id),
                        r.order_id);
    perform mark_refund(r.id, 'processed');
  else
    update refunds set payout_upi = v_upi where id = r.id;
  end if;
  return my_refunds();
exception when check_violation then
  perform _fail('BAD_UPI', 'That doesn''t look like a UPI ID. It looks like name@bank.');
end $$;

-- Ops paid a UPI refund (or sorted out a failed one) by hand: record the payment reference and close it.
create function public.ops_mark_refund_paid(p_refund uuid, p_ref text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r refunds;
begin
  perform _ops();
  select * into r from refunds where id = p_refund for update;
  if r.id is null or not (r.status = 'failed' or (r.status = 'processing' and r.payout_upi is not null)) then
    perform _fail('REFUND_NOT_PAYABLE', 'Only failed refunds, or cash refunds with a UPI ID, can be marked paid.');
  end if;
  update refunds set payout_ref = btrim(p_ref) where id = r.id;
  perform mark_refund(r.id, 'processed');
  return jsonb_build_object('status', 'processed');
exception when check_violation or not_null_violation then
  perform _fail('BAD_REF', 'Add the payment reference (UTR), 4 to 40 characters.');
end $$;

-- Copied from 20261024000092_wallet_rider_referral_fixes.sql; adds whether the shopper still has to pick, and their UPI ID.
create or replace function public.my_refunds() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'order_id', o.id, 'order_no', o.order_no, 'amount', r.amount, 'status', r.status, 'reason', r.reason,
    'created_at', r.created_at, 'updated_at', r.updated_at, 'to_wallet', coalesce(pm.purpose = 'wallet', false),
    'cash', coalesce(pm.method = 'cash', false), 'upi', r.payout_upi,
    'needs_choice', r.status = 'processing' and coalesce(pm.method = 'cash', false) and r.payout_upi is null)
    order by r.created_at desc), '[]')
  from refunds r join orders o on o.id = r.order_id left join payments pm on pm.id = r.payment_id
  where o.customer_id = _uid()
$$;

-- Copied from 20261008000005_console.sql; adds the cash and UPI details ops need to pay by hand.
create or replace function public.ops_refunds(p_status public.refund_status default 'pending_approval') returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'order_id', o.id, 'order_no', o.order_no, 'amount', r.amount, 'reason', r.reason,
    'status', r.status, 'created_at', r.created_at, 'customer', o.address_snapshot ->> 'name',
    'cash', _is_cash(r.payment_id), 'upi', r.payout_upi, 'ref', r.payout_ref)
    order by r.created_at), '[]')
    from refunds r join orders o on o.id = r.order_id where r.status = p_status);
end $$;

-- Cash refunds the old worker marked failed go back to waiting for the shopper's pick (and they're told).
update public.refunds set status = 'processing', sent_at = null
where status = 'failed' and provider_refund_id is null and _is_cash(payment_id);

select public._apply_grants();
