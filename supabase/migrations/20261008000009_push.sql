-- Phones that receive push notifications. One row per device token; a token moves to whoever signs in
-- on that phone. No policies: apps change it only through the functions below.

create table public.push_tokens (
  token text primary key check (char_length(token) between 20 and 4096),
  user_id uuid not null references public.profiles (id) on delete cascade,
  platform text not null check (platform in ('android', 'ios')),
  updated_at timestamptz not null default now()
);
create index push_tokens_user_idx on public.push_tokens (user_id);
alter table public.push_tokens enable row level security;
grant all on public.push_tokens to service_role;

create function public.register_push_token(p_token text, p_platform text) returns void
language sql security definer set search_path = public, extensions as $$
  insert into push_tokens (token, user_id, platform) values (p_token, _uid(), p_platform)
  on conflict (token) do update set user_id = excluded.user_id, platform = excluded.platform, updated_at = now()
$$;

create function public.unregister_push_token(p_token text) returns void
language sql security definer set search_path = public, extensions as $$
  delete from push_tokens where token = p_token and user_id = _uid()
$$;

-- Service only (the send-push Edge Function).
create function public.push_targets(p_user uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(token order by updated_at desc), '[]') from push_tokens where user_id = p_user
$$;

create function public.drop_push_token(p_token text) returns void
language sql security definer set search_path = public, extensions as $$
  delete from push_tokens where token = p_token
$$;

select public._apply_grants();
