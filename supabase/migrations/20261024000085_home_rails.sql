-- Customer app, Phase 1: brand rails on home (Knot-style "shop this brand" strips) and the shopper's last payment
-- method so the bag preselects it. Every approved brand with at least four live products gets a rail automatically;
-- home_rails holds only what ops change in Console (switch off, rename, move), so new brands appear on their own.

create table public.home_rails (
  brand_id uuid primary key references public.brands (id) on delete cascade,
  title text check (char_length(title) between 1 and 60),  -- null shows the brand name
  sort int,                                                 -- null keeps alphabetical order, after sorted rails
  is_active boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.home_rails enable row level security;

-- Every brand that can have a rail, with ops' changes applied.
create function public._rails() returns table (brand_id uuid, brand text, title text, sort int, is_active boolean,
                                               live_products bigint)
language sql stable security definer set search_path = public, extensions as $$
  select b.id, b.name, coalesce(r.title, b.name), r.sort, coalesce(r.is_active, true), x.n
  from brands b
  cross join lateral (select count(*) as n from products p where p.brand_id = b.id and p.status = 'live') x
  left join home_rails r on r.brand_id = b.id
  where b.status = 'approved' and x.n >= 4
$$;

-- Console: every rail, in home order.
create function public.ops_home_rails() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'brand_id', brand_id, 'brand', brand, 'title', title, 'sort', sort, 'is_active', is_active,
    'live_products', live_products) order by sort nulls last, brand), '[]') from _rails());
end $$;

-- Console: switch a brand's rail on or off, rename it (empty = brand name), or set its place (null = alphabetical).
create function public.ops_set_home_rail(p_brand uuid, p_active boolean default null, p_sort int default null,
                                         p_title text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from _rails() where brand_id = p_brand) then
    perform _fail('RAIL_NOT_FOUND', 'That brand has no rail: it needs approval and four live products.');
  end if;
  insert into home_rails (brand_id, is_active, sort, title)
  values (p_brand, coalesce(p_active, true), p_sort, nullif(btrim(p_title), ''))
  on conflict (brand_id) do update set
    is_active = coalesce(p_active, home_rails.is_active),
    sort = coalesce(p_sort, home_rails.sort),
    title = case when p_title is null then home_rails.title else nullif(btrim(p_title), '') end,
    updated_at = now();
  return ops_home_rails();
end $$;

create or replace function public.storefront() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  return jsonb_build_object(
    'offers', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', id, 'title', title, 'subtitle', subtitle, 'image', image, 'colour', colour, 'link', link,
                 'coupon_code', coupon_code) order by sort, created_at), '[]')
               from offers where is_active),
    'coupons', (select coalesce(jsonb_agg(jsonb_build_object(
                  'code', c.code, 'title', c.title, 'kind', c.kind, 'value', c.value, 'min_order', c.min_order,
                  'max_discount', c.max_discount, 'valid_to', c.valid_to) order by c.min_order, c.code), '[]')
                from coupons c
                where c.is_public and c.is_active and now() between c.valid_from and c.valid_to
                  and (c.uses_left is null or c.uses_left > 0)
                  and (select count(*) from orders o where o.customer_id = uid and o.coupon_code = c.code
                       and o.status <> 'cancelled') < c.per_user_limit),
    'categories', _shop_tree(),
    'rails', (select coalesce(jsonb_agg(jsonb_build_object('brand_id', brand_id, 'brand', brand, 'title', title)
              order by sort nulls last, brand), '[]') from _rails() where is_active));
end $$;

create or replace function public.me() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', p.id, 'role', p.role, 'full_name', p.full_name, 'phone', p.phone, 'language', p.language,
    'store', (select jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name) from stores s where s.id = p.store_id),
    'rider', (select jsonb_build_object('kyc_status', r.kyc_status, 'is_online', r.is_online,
                                        'home_store', (select name from stores where id = r.home_store_id))
              from rider_profiles r where r.user_id = p.id),
    'brands', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'name', b.name, 'status', b.status)), '[]')
               from brand_users bu join brands b on b.id = bu.brand_id where bu.user_id = p.id),
    'settings', app_settings(),
    -- How they paid last time, so the bag preselects it.
    'last_payment', (select o.payment_method from orders o where o.customer_id = p.id order by o.created_at desc limit 1))
  from profiles p where p.id = _uid()
$$;

select public._apply_grants();
