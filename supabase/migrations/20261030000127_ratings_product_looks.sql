-- From Myntra's product page: star ratings on every product card, creator posts that feature a product, and a look
-- to complete (the pieces styled with it) that the shopper can add to the bag together.

-- 20261030000117_filters_colour_occasion.sql, plus the rating (average and count, null when unreviewed). Every
-- product list goes through browse, so every card gets it.
create or replace function public.browse(p_store uuid, p_category text default null, p_query text default null,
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
    'is_express', is_express, 'best', _best_price(auth.uid(), price), 'rating', _rating(id))
    order by in_stock desc,
      case when p_sort = 'price_low' then price end asc nulls last,
      case when p_sort = 'price_high' then price end desc nulls last,
      case when p_sort = 'discount' then (mrp - price)::numeric / nullif(mrp, 0) end desc nulls last,
      case when p_sort = 'new' then created_at end desc,
      rank desc, created_at desc, id), '[]')
  from page
$$;

-- 20261030000126_creators_hub.sql, plus p_product: only posts that feature that product. Its callers pass fewer
-- arguments and keep working.
drop function public._creator_looks(uuid, text);
create function public._creator_looks(p_creator uuid default null, p_only text default null,
                                      p_product uuid default null) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id, 'title', l.title, 'line', l.line, 'creator_photo', l.image, 'video', l.video, 'image', cover.file_path,
           'product_ids', live.ids, 'piece_times', live.times,
           'likes', (select count(*) from look_likes k where k.look_id = l.id),
           'views', (select count(distinct coalesce(v.device, v.user_id::text)) from look_visits v where v.look_id = l.id),
           'saved', exists (select 1 from look_saves s where s.look_id = l.id and s.user_id = auth.uid()),
           'created_at', l.created_at,
           'liked', exists (select 1 from look_likes k where k.look_id = l.id and k.user_id = auth.uid()),
           'creator', jsonb_build_object('id', c.user_id, 'handle', c.handle, 'following', l.following,
                                         'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id)))
         order by l.following desc, l.created_at desc), '[]')
  from (select lk.*, exists (select 1 from creator_follows f where f.user_id = auth.uid() and f.creator_id = lk.creator_id) as following
        from looks lk join creators c on c.user_id = lk.creator_id and c.status = 'approved'
        where lk.is_active and (p_creator is null or lk.creator_id = p_creator)
          and (p_product is null or p_product = any (lk.product_ids))
          and (p_only is distinct from 'following'
               or exists (select 1 from creator_follows f where f.user_id = auth.uid() and f.creator_id = lk.creator_id))
          and (p_only is distinct from 'saved'
               or exists (select 1 from look_saves s where s.user_id = auth.uid() and s.look_id = lk.id))
        order by following desc, lk.created_at desc limit 30) l
  join creators c on c.user_id = l.creator_id
  cross join lateral (
    select array_agg(p.id order by x.n) as ids, array_agg(l.piece_times[x.n] order by x.n) as times
    from unnest(l.product_ids) with ordinality x(id, n)
    join products p on p.id = x.id and p.status = 'live'
    join brands b on b.id = p.brand_id and b.status = 'approved') live
  left join lateral (
    select i.file_path from product_images i where i.product_id = live.ids[1] order by i.sort limit 1) cover on true
  where cardinality(live.ids) >= 2
$$;

-- What a product page shows from looks: creators' posts that feature it, and one look to complete: an Ops-made look
-- first (Home's "Shop the look"), else an approved creator's. Its pieces are cards from browse on the app.
create function public.product_looks(p_product uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'creators', _creator_looks(null, null, p_product),
    'look', (select jsonb_build_object('id', l.id, 'title', l.title, 'product_ids', l.product_ids)
             from looks l left join creators c on c.user_id = l.creator_id
             where l.is_active and p_product = any (l.product_ids) and (l.creator_id is null or c.status = 'approved')
             order by l.creator_id is not null, l.sort, l.created_at desc limit 1))
$$;

select public._apply_grants();
