-- Delete my account: a shopper removes their account and personal data. Orders, payments and refunds stay
--   (tax and accounting records) but no longer carry their name; the phone number is freed, so signing in again
--   starts a new, empty account.
-- Sort and filter: browse() sorts by price, newest or discount and filters by price, size and brand.
-- Search suggestions: products, brands and categories as the shopper types.
-- Bag saved to account: the bag follows the shopper across phones.

alter table public.profiles add column deleted_at timestamptz;

create table public.saved_bags (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  items jsonb not null default '[]',
  updated_at timestamptz not null default now()
);
alter table public.saved_bags enable row level security;

-- Returns the try-on photo paths to remove from storage, like tryon_forget().
create function public.delete_my_account() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); photos jsonb;
begin
  if (select role from profiles where id = uid) <> 'customer' or exists (select 1 from brand_users where user_id = uid) then
    perform _fail('STAFF_ACCOUNT', 'This number is on a Vestra team. Ask your Vestra lead to remove it.');
  end if;
  if exists (select 1 from orders where customer_id = uid and status not in ('delivered', 'completed', 'cancelled')) then
    perform _fail('ORDER_OPEN', 'You have an order on its way. You can delete your account once it''s delivered.');
  end if;
  if exists (select 1 from returns r join orders o on o.id = r.order_id where o.customer_id = uid and r.status = 'requested') then
    perform _fail('RETURN_OPEN', 'You have a return waiting. You can delete your account once it''s done.');
  end if;
  photos := tryon_forget();
  delete from addresses where user_id = uid;
  delete from wishlists where user_id = uid;
  delete from collections where user_id = uid;
  delete from product_reactions where user_id = uid;
  delete from push_tokens where user_id = uid;
  delete from stock_alerts where user_id = uid;
  delete from discover_swipes where user_id = uid;
  delete from notifications where user_id = uid;
  delete from saved_bags where user_id = uid;
  delete from referral_codes where user_id = uid;
  update profiles set full_name = null, phone = null, vibes = '{}', shop_for = null, deleted_at = now() where id = uid;
  update auth.users set phone = null where id = uid;
  return photos;
end $$;

-- Up to 8 things the shopper may be typing: categories, brands, then product names.
create function public.search_suggest(p_query text, p_store uuid default null) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with q as (select nullif(lower(trim(p_query)), '') as term),
  hits as (
    select 'category' as kind, c.name as label, c.slug as ref, 3 as weight,
           case when lower(c.name) like (select term from q) || '%' then 2 else 1 end as starts
    from categories c
    where (select term from q) is not null and _category_visible(c.id) and _category_has_live(c.id)
      and strpos(lower(c.name), (select term from q)) > 0
    union all
    select 'brand', b.name, b.id::text, 2, case when lower(b.name) like (select term from q) || '%' then 2 else 1 end
    from brands b
    where (select term from q) is not null and b.status = 'approved' and strpos(lower(b.name), (select term from q)) > 0
      and exists (select 1 from products p where p.brand_id = b.id and p.status = 'live')
    union all
    select 'product', p.title, p.id::text, 1, case when lower(p.title) like (select term from q) || '%' then 2 else 1 end
    from products p join brands b on b.id = p.brand_id and b.status = 'approved'
    where (select term from q) is not null and p.status = 'live'
      and (strpos(lower(p.title), (select term from q)) > 0 or word_similarity((select term from q), lower(p.title)) > 0.5)
  )
  select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'label', label, 'ref', ref)
                            order by starts desc, weight desc, label), '[]')
  from (select * from (select distinct on (kind, lower(label)) * from hits order by kind, lower(label), starts desc) d
        order by starts desc, weight desc, label limit 8) top
$$;

-- The bag as [{sku_id, qty}], kept per shopper. Up to 30 lines of 1 to 5 each.
create function public.save_bag(p_items jsonb) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 30 or exists (
       select 1 from jsonb_to_recordset(p_items) as x(sku_id uuid, qty int) where x.sku_id is null or x.qty not between 1 and 5) then
    perform _fail('BAD_BAG', 'Your bag couldn''t be saved.');
  end if;
  insert into saved_bags (user_id, items, updated_at) values (_uid(), p_items, now())
  on conflict (user_id) do update set items = excluded.items, updated_at = now();
end $$;

-- The saved bag with what the app needs to draw each line; pieces no longer sold are left out.
create function public.my_bag() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'qty', x.qty,
    'sku', jsonb_build_object('id', s.id, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                              'price', s.price, 'mrp', s.mrp),
    'product', jsonb_build_object('id', p.id, 'title', p.title, 'brand', b.name, 'category', c.name,
                                  'category_slug', c.slug, 'size_chart', _size_chart(c.id),
                                  'image', (select file_path from product_images where product_id = p.id order by sort limit 1)))
    order by x.n), '[]')
  from saved_bags g
  cross join lateral rows from (jsonb_to_recordset(g.items) as (sku_id uuid, qty int)) with ordinality as x(sku_id, qty, n)
  join skus s on s.id = x.sku_id and s.is_active
  join products p on p.id = s.product_id and p.status = 'live'
  join brands b on b.id = p.brand_id and b.status = 'approved'
  join categories c on c.id = p.category_id
  where g.user_id = _uid()
$$;

-- 20261024000084_wishlist_best_price.sql, plus sort (price_low, price_high, new, discount) and filters (price, sizes, brands).
drop function public.browse(uuid, text, text, text, int, int, boolean, uuid[], uuid);
create function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0,
                              p_express boolean default null, p_ids uuid[] default null, p_brand uuid default null,
                              p_sort text default null, p_min_price bigint default null, p_max_price bigint default null,
                              p_sizes text[] default null, p_brands uuid[] default null)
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
      and (p_brands is null or cardinality(p_brands) = 0 or p.brand_id = any (p_brands))
      and (p_sizes is null or cardinality(p_sizes) = 0
           or exists (select 1 from skus s where s.product_id = p.id and s.is_active and s.size = any (p_sizes)))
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
    where (p_min_price is null or price >= p_min_price) and (p_max_price is null or price <= p_max_price)
    order by in_stock desc,
      case when p_sort = 'price_low' then price end asc nulls last,
      case when p_sort = 'price_high' then price end desc nulls last,
      case when p_sort = 'discount' then (mrp - price)::numeric / nullif(mrp, 0) end desc nulls last,
      case when p_sort = 'new' then created_at end desc,
      rank desc, created_at desc, id
    limit least(greatest(p_limit, 1), 100) offset greatest(p_offset, 0)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'title', title, 'brand', brand, 'category', category, 'occasions', occasions, 'price', price,
    'mrp', mrp, 'colour_hex', colour_hex, 'image', image, 'is_new', is_new, 'in_stock', in_stock,
    'is_express', is_express, 'best', _best_price(auth.uid(), price))
    order by in_stock desc,
      case when p_sort = 'price_low' then price end asc nulls last,
      case when p_sort = 'price_high' then price end desc nulls last,
      case when p_sort = 'discount' then (mrp - price)::numeric / nullif(mrp, 0) end desc nulls last,
      case when p_sort = 'new' then created_at end desc,
      rank desc, created_at desc, id), '[]')
  from page
$$;

select public._apply_grants();
