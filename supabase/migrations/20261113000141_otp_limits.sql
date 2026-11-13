-- Login code (OTP) limits per phone number. Supabase's "Send SMS" hook (Edge Function send-sms) asks
-- otp_send_allowed before each text: at most otp_sends_per_hour codes in a rolling hour per number. Wrong tries
-- (otp_wrong_tries) are enforced only by the local dev API: hosted Supabase has no hook for phone code checks.
--   otp_sends_per_hour: codes a number may get in any 60 minutes (default 3).
--   otp_wrong_tries: wrong codes allowed before a new code must be requested (default 3, local dev API only).

create table public.otp_sends (
  id bigint generated always as identity primary key,
  phone text not null,
  sent_at timestamptz not null default now()
);
create index otp_sends_phone_at on public.otp_sends (phone, sent_at);
create index otp_sends_at on public.otp_sends (sent_at);
alter table public.otp_sends enable row level security; -- No policies: only the service function reads it.

insert into app_config (key, value, is_public) values
  ('otp_sends_per_hour', '3', false),
  ('otp_wrong_tries', '3', false)
on conflict (key) do nothing;

-- Records one code sent to p_phone, unless the number had otp_sends_per_hour already in the last hour.
-- Returns {allowed, retry_after_seconds} (0 when allowed). Phone is reduced to digits. Rows older than a day go.
create or replace function public.otp_send_allowed(p_phone text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_phone text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  v_limit int := greatest(1, coalesce((select (value #>> '{}')::int from app_config where key = 'otp_sends_per_hour'), 3));
  v_count int;
  v_free_at timestamptz;
begin
  if length(v_phone) < 8 or length(v_phone) > 15 then raise exception 'INVALID_PHONE'; end if;
  -- One send at a time per number, so two quick requests can't both take the last slot.
  perform pg_advisory_xact_lock(hashtext('otp_send:' || v_phone));
  delete from otp_sends where sent_at < now() - interval '1 day';
  select count(*) into v_count from otp_sends where phone = v_phone and sent_at > now() - interval '1 hour';
  if v_count >= v_limit then
    -- A slot frees when enough of the oldest sends leave the hour to bring the count under the limit.
    select sent_at + interval '1 hour' into v_free_at from otp_sends
     where phone = v_phone and sent_at > now() - interval '1 hour'
     order by sent_at offset v_count - v_limit limit 1;
    return jsonb_build_object('allowed', false,
                              'retry_after_seconds', greatest(1, ceil(extract(epoch from v_free_at - now()))::int));
  end if;
  insert into otp_sends (phone) values (v_phone);
  return jsonb_build_object('allowed', true, 'retry_after_seconds', 0);
end $$;

-- 20261107000137, plus otp_send_allowed as service-only.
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
                               'otp_send_allowed'];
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
