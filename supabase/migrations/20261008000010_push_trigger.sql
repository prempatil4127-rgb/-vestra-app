-- supabase-only: every new notification also goes out as a push, through the send-push Edge Function.
-- Uses the project_url and service_role_key Vault secrets (see README, "Going live"). Until those exist,
-- notifications still appear in the apps; only the push is skipped.

create function public._push_notification() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  url text := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url');
  key text := (select decrypted_secret from vault.decrypted_secrets where name = 'service_role_key');
begin
  if url is not null and key is not null then
    perform net.http_post(
      url := url || '/functions/v1/send-push',
      body := jsonb_build_object('user_id', new.user_id, 'kind', new.kind, 'title', new.title, 'body', new.body,
                                 'data', new.data),
      headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || key));
  end if;
  return new;
end $$;

create trigger push after insert on public.notifications
for each row execute function public._push_notification();

select public._apply_grants();
