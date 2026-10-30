-- Ask Vestra, the stylist: the words it may use in search filters, and a limit of 10 questions a minute per shopper
-- (each one can cost an AI call).

-- What the stylist can filter by: categories that hold live pieces (by slug), colours and occasions on live pieces.
create function public.stylist_vocab() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select shop_facets() - 'colours' || jsonb_build_object(
    'colours', (select coalesce(jsonb_agg(c ->> 'name'), '[]') from jsonb_array_elements(shop_facets() -> 'colours') c),
    'categories', (select coalesce(jsonb_agg(jsonb_build_object('slug', c.slug, 'name', c.name) order by c.slug), '[]')
                   from categories c
                   where c.is_active and exists (select 1 from products p join brands b on b.id = p.brand_id
                                                 where p.category_id = c.id and p.status = 'live' and b.status = 'approved')))
$$;

-- 20261029000109_security_baseline.sql, plus 'stylist'.
create or replace function public.claim_provider_action(p_action text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  max_attempts int;
  claimed int;
begin
  max_attempts := case p_action when 'call' then 3 when 'payment' then 10
                              when 'door_qr' then 5 when 'deposit_qr' then 5
                              when 'stylist' then 10 end;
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

select public._apply_grants();
