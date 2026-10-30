-- Filters by colour and occasion, like the bigger shops. browse() takes p_colours (any of these colour names) and
-- p_occasions (any of these occasions). shop_facets() lists the colours and occasions on live products, so the
-- filter sheet only offers choices that match something.

drop function public.browse(uuid, text, text, text, int, int, boolean, uuid[], uuid, text, bigint, bigint, text[], uuid[]);

-- 20261024000099_account_filters_bag.sql, plus p_colours and p_occasions.
create function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0,
                              p_express boolean default null, p_ids uuid[] default null, p_brand uuid default null,
                              p_sort text default null, p_min_price bigint default null, p_max_price bigint default null,
                              p_sizes text[] default null, p_brands uuid[] default null,
                              p_colours text[] default null, p_occasions text[] default null)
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
      and (p_colours is null or cardinality(p_colours) = 0
           or exists (select 1 from skus s where s.product_id = p.id and s.is_active
                      and lower(trim(s.colour)) = any (select lower(trim(x)) from unnest(p_colours) x)))
      and (p_occasions is null or cardinality(p_occasions) = 0 or p.occasions && p_occasions)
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

create function public.shop_facets() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with live as (
    select p.id, p.occasions from products p join brands b on b.id = p.brand_id and b.status = 'approved'
    where p.status = 'live'
  )
  select jsonb_build_object(
    'colours', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'hex', hex) order by n desc, name), '[]')
                from (select initcap(lower(trim(s.colour))) as name, min(s.colour_hex) as hex, count(distinct s.product_id) as n
                      from skus s join live l on l.id = s.product_id
                      -- Beauty sizes sit in the colour field (30 ml); a colour never starts with a number.
                      where s.is_active and trim(s.colour) <> '' and trim(s.colour) !~ '^[0-9]'
                      group by lower(trim(s.colour))
                      order by n desc, name limit 24) c),
    'occasions', (select coalesce(jsonb_agg(o order by o), '[]') from (select distinct unnest(occasions) as o from live) x))
$$;

select public._apply_grants();
