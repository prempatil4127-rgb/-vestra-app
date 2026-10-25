-- Security fix: register_gift_card_payment (migration 089) was callable by any signed-in shopper, who could overwrite
-- the Razorpay order recorded on someone else's unpaid gift card and break that payment. Only the razorpay-order
-- Edge Function (service key) may record it.
--
-- _apply_grants from 20261022000072_refund_claim.sql, plus register_gift_card_payment. The try-on worker functions
-- are listed too (paused work, not on main yet): naming a function that doesn't exist is harmless, and this way a
-- later migration that adds them can't end up callable by shoppers.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge'];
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
