-- Security baseline: close direct-write bypasses and harden privileged function name resolution.
-- The app already writes these records through rider_save_kyc_doc/create_ticket.
revoke insert on public.kyc_documents, public.support_tickets from anon, authenticated;
revoke create on schema public from public, anon, authenticated;

-- One bounded counter per account/action, shared across all Edge Function instances.
create table public.provider_action_limits (
  user_id uuid not null references public.profiles(id) on delete cascade,
  action text not null,
  window_started timestamptz not null,
  attempts int not null,
  primary key (user_id, action)
);
alter table public.provider_action_limits enable row level security;
revoke all on public.provider_action_limits from public, anon, authenticated;
grant all on public.provider_action_limits to service_role;

create function public.claim_provider_action(p_action text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  max_attempts int;
  claimed int;
begin
  max_attempts := case p_action when 'call' then 3 when 'payment' then 10
                              when 'door_qr' then 5 when 'deposit_qr' then 5 end;
  if max_attempts is null then
    perform _fail('BAD_ACTION', 'Unknown action.');
  end if;
  insert into provider_action_limits as limits (user_id, action, window_started, attempts)
  values (uid, p_action, clock_timestamp(), 1)
  on conflict (user_id, action) do update set
    attempts = case when limits.window_started <= clock_timestamp() - interval '1 minute'
                    then 1 else limits.attempts + 1 end,
    window_started = case when limits.window_started <= clock_timestamp() - interval '1 minute'
                          then clock_timestamp() else limits.window_started end
  where limits.window_started <= clock_timestamp() - interval '1 minute' or limits.attempts < max_attempts
  returning attempts into claimed;
  if claimed is null then
    perform _fail('RATE_LIMITED', 'Too many tries. Wait a minute and try again.');
  end if;
end $$;

create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge',
                               'release_scheduled_orders'];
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
