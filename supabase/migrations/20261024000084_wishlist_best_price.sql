-- Customer app, Phase 1: a wishlist, and each product card's best price with a coupon the shopper can use.
-- browse() gains p_ids (the wishlist reuses the shop's own card query), p_brand (brand rails) and a "best" field: the lowest price after one
-- public coupon this shopper can still use on that item alone, or null when no coupon applies.

create table public.wishlists (
  user_id uuid not null references public.profiles (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);
create index wishlists_product_idx on public.wishlists (product_id);
alter table public.wishlists enable row level security;

-- Heart or un-heart a product. Returns whether it's now saved.
create function public.wishlist_toggle(p_product uuid) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from products where id = p_product and status = 'live') then
    perform _fail('PRODUCT_NOT_FOUND', 'This product isn''t on Vestra any more.');
  end if;
  delete from wishlists where user_id = uid and product_id = p_product;
  if found then
    return false;
  end if;
  insert into wishlists (user_id, product_id) values (uid, p_product);
  return true;
end $$;

-- The shopper's saved product IDs, newest first, so every screen can show its hearts.
create function public.my_wishlist_ids() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(product_id order by created_at desc), '[]') from wishlists where user_id = _uid()
$$;

-- The best price for one item with one coupon: public, live, uses left, minimum met, not used up by this shopper.
create function public._best_price(p_uid uuid, p_price bigint) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('price', p_price - d, 'code', code) from (
    select c.code, least(case when c.kind = 'flat' then c.value else p_price * c.value / 100 end,
                         coalesce(c.max_discount, p_price), p_price) as d
    from coupons c
    where p_price is not null and c.is_public and c.is_active and now() between c.valid_from and c.valid_to
      and (c.uses_left is null or c.uses_left > 0) and p_price >= c.min_order
      and (p_uid is null or (select count(*) from orders o where o.customer_id = p_uid and o.coupon_code = c.code
                             and o.status <> 'cancelled') < c.per_user_limit)
    order by d desc, c.code limit 1) x
  where d > 0
$$;

drop function public.browse(uuid, text, text, text, int, int, boolean);
create function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0,
                              p_express boolean default null, p_ids uuid[] default null, p_brand uuid default null)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  with q as (select nullif(lower(trim(p_query)), '') as term),
  cat as (
    select c.id, lower(concat_ws(' ', c.name, p.name, g.name)) as names,
           array_cat(array_cat(c.keywords, coalesce(p.keywords, '{}')), coalesce(g.keywords, '{}')) as words
    from categories c left join categories p on p.id = c.parent_id left join categories g on g.id = p.parent_id
    where c.is_active and coalesce(p.is_active, true) and coalesce(g.is_active, true)
      and (p_category is null or c.id in (select _category_ids(p_category)))
  ),
  cards as (
    select p.id, p.title, b.name as brand, c.slug as category, p.occasions, p.is_express,
      (select min(s.price) from skus s where s.product_id = p.id and s.is_active) as price,
      (select s.mrp from skus s where s.product_id = p.id and s.is_active order by s.price, s.mrp limit 1) as mrp,
      (select s.colour_hex from skus s where s.product_id = p.id and s.is_active
       order by s.price, _size_rank(s.size) limit 1) as colour_hex,
      (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1) as image,
      p.created_at > now() - interval '14 days' as is_new,
      exists (select 1 from skus s join inventory v on v.sku_id = s.id and v.store_id = p_store
              where s.product_id = p.id and s.is_active and v.on_hand - v.reserved > 0) as in_stock,
      case when (select term from q) is null then 0
           else greatest(word_similarity((select term from q), lower(p.title)),
                         word_similarity((select term from q), lower(b.name)),
                         word_similarity((select term from q), lower(c.name)),
                         case when (select term from q) = any (k.words) then 0.6 else 0 end) end as rank,
      p.created_at
    from products p
    join brands b on b.id = p.brand_id and b.status = 'approved'
    join categories c on c.id = p.category_id
    join cat k on k.id = p.category_id
    where p.status = 'live'
      and (p_occasion is null or p_occasion = any (p.occasions))
      and (p_express is null or p.is_express = p_express)
      and (p_ids is null or p.id = any (p_ids))
      and (p_brand is null or p.brand_id = p_brand)
      and exists (select 1 from skus s where s.product_id = p.id and s.is_active)
      and ((select term from q) is null
           or strpos(lower(p.title), (select term from q)) > 0
           or strpos(lower(b.name), (select term from q)) > 0
           or strpos(k.names, (select term from q)) > 0
           or (select term from q) = any (k.words)
           or (select term from q) = any (p.occasions)
           or word_similarity((select term from q), lower(p.title)) > 0.4
           or word_similarity((select term from q), k.names) > 0.5)
  ),
  page as (
    select * from cards
    order by in_stock desc, rank desc, created_at desc, id
    limit least(greatest(p_limit, 1), 100) offset greatest(p_offset, 0)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'title', title, 'brand', brand, 'category', category, 'occasions', occasions, 'price', price,
    'mrp', mrp, 'colour_hex', colour_hex, 'image', image, 'is_new', is_new, 'in_stock', in_stock,
    'is_express', is_express, 'best', _best_price(auth.uid(), price))
    order by in_stock desc, rank desc, created_at desc, id), '[]')
  from page
$$;

select public._apply_grants();
