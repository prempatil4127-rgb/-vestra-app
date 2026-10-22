-- Refunds are claimed before they go to Razorpay, so none is ever sent twice.
--
-- Before, the refund job read every 'processing' refund without a Razorpay id, called Razorpay, and only then
-- recorded the id. If recording failed after Razorpay had accepted (a database hiccup, the job timing out), or two
-- runs overlapped, the next run sent the same refund again. Now each refund is stamped sent_at in the same
-- statement that hands it to the job, and a stamped refund is never handed out again. Only a refund Razorpay
-- clearly turned down (a 4xx answer) is released for the next run; one whose fate is unknown (no answer) stays
-- stamped so a person checks the Razorpay dashboard instead of paying it twice.

alter table public.refunds add column sent_at timestamptz;
comment on column public.refunds.sent_at is
  'When the refund job handed it to Razorpay. Set with no provider_refund_id for a while: check Razorpay before resending.';

-- Same result as 20261008000004, but claims what it returns.
create or replace function public.refunds_to_process() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare todo jsonb;
begin
  with claimed as (
    update refunds r set sent_at = now()
    where r.id in (select id from refunds
                   where status = 'processing' and provider_refund_id is null and sent_at is null
                   for update skip locked)
    returning r.*)
  select coalesce(jsonb_agg(jsonb_build_object('refund_id', c.id, 'amount', c.amount, 'order_no', o.order_no,
                                               'provider_payment_id', p.provider_payment_id)), '[]')
  into todo
  from claimed c join orders o on o.id = c.order_id left join payments p on p.id = c.payment_id;
  return todo;
end $$;

-- Razorpay turned the refund down: hand it out again on the next run.
create function public.refund_not_sent(p_refund uuid) returns void
language sql security definer set search_path = public, extensions as $$
  update refunds set sent_at = null where id = p_refund and status = 'processing' and provider_refund_id is null
$$;

-- Same as 20261019000039 apart from refund_not_sent joining the service-only list.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent'];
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
