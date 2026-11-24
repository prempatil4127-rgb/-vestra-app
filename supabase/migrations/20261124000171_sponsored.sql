-- Sponsored products (Myntra-style ads, no billing). Ops mark a product or a brand as sponsored for a range of days
-- (IST, both included), optionally only at some stores, with a weight (1 to 100: how often it wins a slot).
-- On page one of search results and of browse lists (home grid, category pages, occasion rails; not brand pages,
-- sorted lists or lists of given ids), at most one sponsored card in every six: the first card, then every sixth. A
-- sponsored card must be relevant (it passes the same query and filters as the page) and in stock at the shopper's
-- store. It is moved up when it is already on the page and added when it isn't, so no organic card is ever dropped
-- (the page can be a few cards longer). Sponsored cards say "sponsored": true, for an "Ad" label.
-- Cost: one small query on sponsored (nothing more when no sponsorship is running) and, when there is one, one card
-- lookup for at most 100 candidate ids. Impressions and clicks are not recorded.

create table if not exists public.sponsored (
  id uuid primary key default gen_random_uuid(),
  product_id uuid references public.products (id) on delete cascade,
  brand_id uuid references public.brands (id) on delete cascade,
  from_day date not null,
  to_day date not null,
  store_ids uuid[],  -- null: every store
  weight int not null default 1 check (weight between 1 and 100),
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  check (num_nonnulls(product_id, brand_id) = 1),
  check (to_day >= from_day)
);
create index if not exists sponsored_days_idx on public.sponsored (to_day, from_day);
alter table public.sponsored enable row level security;

-- Live products sponsored today at this store (directly or through their brand), in a weighted random order (a higher
-- weight comes first more often), at most 100; null when there are none.
create or replace function public._sponsor_ids(p_store uuid) returns uuid[]
language sql stable security definer set search_path = public, extensions as $$
  with live as (
    select s.product_id, s.brand_id, s.weight from sponsored s
    where _ist_day() between s.from_day and s.to_day and (s.store_ids is null or p_store = any (s.store_ids))
  ),
  picks as (
    select x.id, -ln(1 - random()) / max(x.weight) as k
    from (select l.product_id as id, l.weight from live l where l.product_id is not null
          union all
          select p.id, l.weight from live l join products p on p.brand_id = l.brand_id
          where l.brand_id is not null and p.status = 'live') x
    group by x.id
    order by k limit 100
  )
  select array_agg(id order by k) from picks
$$;

-- Puts sponsored cards into one page of cards: p_ads are relevant candidate cards, best first. Ad k goes at position
-- 6k (0-based), with five organic cards between ads; at most ceil(cards / 6) ads, only in-stock ones, and never one
-- that would sit closer than six to the last. An ad already on the page leaves its organic spot (moved up).
create or replace function public._sponsor_mix(p_cards jsonb, p_ads jsonb) returns jsonb
language plpgsql immutable as $$
declare
  n int := coalesce(jsonb_array_length(p_cards), 0);
  ads jsonb := '[]';
  organic jsonb;
  res jsonb := '[]';
  a jsonb;
  k int := 0;
  moved int := 0;
  here int;
begin
  if n = 0 or coalesce(jsonb_array_length(p_ads), 0) = 0 then
    return p_cards;
  end if;
  for a in select e from jsonb_array_elements(p_ads) e where coalesce((e ->> 'in_stock')::boolean, false) loop
    exit when k >= ceil(n / 6.0);
    here := case when exists (select 1 from jsonb_array_elements(p_cards) c where c ->> 'id' = a ->> 'id') then 1 else 0 end;
    exit when 5 * k > n - moved - here;  -- ad k needs 5k organic cards before it
    ads := ads || jsonb_build_array(a || '{"sponsored": true}'::jsonb);
    k := k + 1;
    moved := moved + here;
  end loop;
  if k = 0 then
    return p_cards;
  end if;
  organic := (select coalesce(jsonb_agg(c order by o), '[]') from jsonb_array_elements(p_cards) with ordinality x(c, o)
              where not exists (select 1 from jsonb_array_elements(ads) s where s ->> 'id' = c ->> 'id'));
  for i in 0 .. k - 1 loop
    res := res || jsonb_build_array(ads -> i)
               || coalesce((select jsonb_agg(c order by o) from jsonb_array_elements(organic) with ordinality x(c, o)
                            where o > 5 * i and o <= 5 * i + 5), '[]');
  end loop;
  return res || coalesce((select jsonb_agg(c order by o) from jsonb_array_elements(organic) with ordinality x(c, o)
                          where o > 5 * k), '[]');
end $$;

-- 20261030000127_ratings_product_looks.sql's browse, unchanged, under a new name: the organic list. browse (below)
-- adds sponsored cards to it.
create or replace function public._browse(p_store uuid, p_category text default null, p_query text default null,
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

-- Every product list goes through browse. Page one of a list that isn't a brand page, sorted, or a list of given ids
-- also gets sponsored cards (see the top), unless p_ads is false (the stylist, the Express shelf); everything else is
-- _browse unchanged.
drop function if exists public.browse(uuid, text, text, text, int, int, boolean, uuid[], uuid, text, bigint, bigint,
                                      text[], uuid[], text[], text[]);
create or replace function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0,
                              p_express boolean default null, p_ids uuid[] default null, p_brand uuid default null,
                              p_sort text default null, p_min_price bigint default null, p_max_price bigint default null,
                              p_sizes text[] default null, p_brands uuid[] default null,
                              p_colours text[] default null, p_occasions text[] default null,
                              p_ads boolean default true)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v jsonb := _browse(p_store, p_category, p_query, p_occasion, p_limit, p_offset, p_express, p_ids, p_brand, p_sort,
                     p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions);
  ids uuid[];
begin
  if not coalesce(p_ads, true) or p_ids is not null or p_brand is not null or p_sort is not null
     or coalesce(p_offset, 0) > 0 or p_store is null then
    return v;
  end if;
  ids := _sponsor_ids(p_store);
  if ids is null then
    return v;
  end if;
  return _sponsor_mix(v, (select jsonb_agg(e order by array_position(ids, (e ->> 'id')::uuid))
                          from jsonb_array_elements(_browse(p_store, p_category, p_query, p_occasion, 100, 0, p_express, ids,
                                                            null, null, p_min_price, p_max_price, p_sizes, p_brands,
                                                            p_colours, p_occasions)) e));
end $$;

-- 20261113000139_search_sku_filters.sql, plus sponsored cards on page one of a best-match list: candidates must be
-- among this search's matches and pass its filters (empty queries and sorted lists get them, or not, from browse).
create or replace function public.search_products(p_store uuid, p_query text, p_category text default null, p_occasion text default null,
                                       p_limit int default 40, p_offset int default 0, p_express boolean default null,
                                       p_brand uuid default null, p_sort text default null, p_min_price bigint default null,
                                       p_max_price bigint default null, p_sizes text[] default null, p_brands uuid[] default null,
                                       p_colours text[] default null, p_occasions text[] default null,
                                       p_from_suggestion boolean default false, p_log boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_started timestamptz := clock_timestamp();
  v_norm text := _search_norm(left(p_query, 120));
  v_uid uuid := (select id from profiles where id = auth.uid());
  v_ids uuid[];
  v_cards jsonb;
  v_event uuid;
  v_ads uuid[];
  v_qvec real[];
  v_calls int;
  v_store jsonb := _search_store(p_store);
  v_sid uuid := (v_store ->> 'id')::uuid;
  v_used boolean := false;
  v_strong int;
  v_near_ids uuid[];
  v_near_sims real[];
  v_scope jsonb := jsonb_strip_nulls(jsonb_build_object(
    'categories', case when p_category is not null then coalesce((select jsonb_agg(c) from _category_ids(p_category) c), '[]') end,
    'brand', p_brand,
    'brands', case when cardinality(p_brands) > 0 then to_jsonb(p_brands) end,
    'express', p_express,
    'occasion', p_occasion,
    'occasions', case when cardinality(p_occasions) > 0 then to_jsonb(p_occasions) end,
    'min_price', p_min_price,
    'max_price', p_max_price,
    'sizes', case when cardinality(p_sizes) > 0 then to_jsonb(p_sizes) end,
    'colours', case when cardinality(p_colours) > 0 then (select jsonb_agg(lower(trim(x))) from unnest(p_colours) x) end));
begin
  -- Rate limit on calls, logged or not: search_rate_per_minute per person a minute, then RATE_LIMITED.
  insert into search_rate (user_key, minute, calls)
  values (coalesce(v_uid, '00000000-0000-0000-0000-000000000000'), date_trunc('minute', now()), 1)
  on conflict (user_key, minute) do update set calls = search_rate.calls + 1
  returning calls into v_calls;
  if v_calls > coalesce((_cfg('search_rate_per_minute') #>> '{}')::int, 120) then
    perform _fail('RATE_LIMITED', 'Too many searches. Try again in a minute.');
  end if;
  if v_norm is null then
    return jsonb_build_object('event_id', null, 'store', v_store, 'results',
      browse(v_sid, p_category, null, p_occasion, p_limit, p_offset, p_express, null, p_brand, p_sort,
             p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions));
  end if;
  v_qvec := _search_qvec(v_norm);
  select coalesce(array_agg(r.product_id order by r.n), '{}'), coalesce(bool_or(r.similarity is not null), false),
         count(*) filter (where r.score / greatest(r.matched, 1) >= 2.0),
         array_agg(r.product_id order by r.similarity desc) filter (where r.similarity is not null),
         array_agg(r.similarity order by r.similarity desc) filter (where r.similarity is not null)
  into v_ids, v_used, v_strong, v_near_ids, v_near_sims
  from _search_hybrid(v_sid, v_norm, v_qvec, v_scope) with ordinality r(product_id, matched, score, reasons, in_stock, similarity, n);
  -- The meaning part ran (keywords were weak) and wasn't kept: keep it for the next search of this phrase. A full
  -- list of 500 may have cut some meaning matches off its end: then they are worked out again, whole.
  if v_qvec is not null and v_strong < 10
     and not exists (select 1 from search_vector_hits where normalized_query = v_norm and scope = v_scope::text
                                                         and created_at > now() - interval '1 hour') then
    if cardinality(v_ids) >= 500 then
      select array_agg(n.product_id order by n.sim desc), array_agg(n.sim order by n.sim desc)
      into v_near_ids, v_near_sims from _search_near(v_norm, v_qvec, v_scope) n;
    end if;
    insert into search_vector_hits (normalized_query, scope, product_ids, sims)
    select v_norm, v_scope::text, coalesce(v_near_ids, '{}'), coalesce(v_near_sims, '{}')
    where exists (select 1 from query_embeddings where normalized_query = v_norm)
    on conflict (normalized_query, scope) do update set product_ids = excluded.product_ids, sims = excluded.sims, created_at = now();
  end if;
  v_cards := case when p_sort is not null
                  then browse(v_sid, p_category, null, p_occasion, p_limit, p_offset, p_express, v_ids, p_brand, p_sort,
                              p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions)
                  else _search_cards(v_ids, v_sid, p_category, p_occasion, p_limit, p_offset, p_express, p_brand,
                                     p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions) end;
  -- Results are what the shopper saw after filters. Logging stops at 30 searches a minute per person (rate limit).
  if coalesce(p_offset, 0) <= 0 and coalesce(p_log, true)
     and (select count(*) from search_events where user_id is not distinct from v_uid
                                                and created_at > now() - interval '1 minute') < 30 then
    insert into search_events (user_id, store_id, query, normalized, results, out_of_stock_only, from_suggestion, latency_ms,
                               used_vector)
    values (v_uid, (select id from stores where id = v_sid), left(trim(p_query), 120), v_norm, jsonb_array_length(v_cards),
            jsonb_array_length(v_cards) > 0
              and not exists (select 1 from jsonb_array_elements(v_cards) c where (c ->> 'in_stock')::boolean),
            coalesce(p_from_suggestion, false),
            greatest(0, round(extract(epoch from clock_timestamp() - v_started) * 1000))::int, v_used)
    returning id into v_event;
    -- Learn from searches: a phrase is queued for the worker once two or more people searched it (zero-result and
    -- frequent ones are embedded first), at most search_phrase_queue_max waiting; known phrases just count up.
    if exists (select 1 from query_embeddings where normalized_query = v_norm) then
      update query_embeddings set hits = hits + 1, last_searched_at = now(),
        zero_hits = zero_hits + case when jsonb_array_length(v_cards) = 0 then 1 else 0 end
      where normalized_query = v_norm;
    elsif (select count(distinct user_id) from search_events where normalized = v_norm and user_id is not null) >= 2
          and (select count(*) from query_embeddings where embedding is null)
              < coalesce((_cfg('search_phrase_queue_max') #>> '{}')::int, 5000) then
      insert into query_embeddings (normalized_query, hits, zero_hits)
      select v_norm, count(*), count(*) filter (where results = 0) from search_events where normalized = v_norm
      on conflict (normalized_query) do nothing;
    end if;
  end if;
  -- After logging, so results counts stay organic.
  if p_sort is null and coalesce(p_offset, 0) <= 0 and v_sid is not null then
    v_ads := _sponsor_ids(v_sid);
    v_ads := array(select x from unnest(v_ads) with ordinality u(x, n) where x = any (v_ids) order by n);
    if cardinality(v_ads) > 0 then
      v_cards := _sponsor_mix(v_cards, _search_cards(v_ads, v_sid, p_category, p_occasion, 100, 0, p_express, p_brand,
                                                     p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions));
    end if;
  end if;
  return jsonb_build_object('event_id', v_event, 'store', v_store, 'results', v_cards);
end $$;

-- Ops: every sponsorship, newest first, with what it promotes and whether it runs today.
create or replace function public.ops_sponsored() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', s.id, 'product_id', s.product_id, 'product_title', p.title, 'brand_id', coalesce(s.brand_id, p.brand_id),
      'brand_name', b.name, 'from', s.from_day, 'to', s.to_day, 'store_ids', s.store_ids, 'weight', s.weight,
      'running', _ist_day() between s.from_day and s.to_day) order by s.created_at desc), '[]')
    from sponsored s
    left join products p on p.id = s.product_id
    left join brands b on b.id = coalesce(s.brand_id, p.brand_id));
end $$;

-- Ops: creates (p_id null) or changes a sponsorship. Exactly one of p_product and p_brand. Returns ops_sponsored().
create or replace function public.ops_sponsored_save(p_id uuid default null, p_product uuid default null,
                                                     p_brand uuid default null, p_from date default null,
                                                     p_to date default null, p_store_ids uuid[] default null,
                                                     p_weight int default 1) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  stores uuid[] := case when cardinality(p_store_ids) > 0 then p_store_ids end;
begin
  if num_nonnulls(p_product, p_brand) <> 1 then
    perform _fail('SPONSOR_TARGET', 'Pick one product or one brand.');
  end if;
  if p_product is not null and not exists (select 1 from products where id = p_product) then
    perform _fail('PRODUCT_NOT_FOUND', 'We couldn''t find that product.');
  end if;
  if p_brand is not null and not exists (select 1 from brands where id = p_brand) then
    perform _fail('BRAND_NOT_FOUND', 'We couldn''t find that brand.');
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    perform _fail('BAD_DATES', 'Pick a start and an end date. The end can''t be before the start.');
  end if;
  if p_weight is null or p_weight not between 1 and 100 then
    perform _fail('BAD_WEIGHT', 'Use a weight from 1 to 100.');
  end if;
  if exists (select 1 from unnest(stores) x where not exists (select 1 from stores s where s.id = x)) then
    perform _fail('STORE_NOT_FOUND', 'One of those stores doesn''t exist.');
  end if;
  if p_id is null then
    insert into sponsored (product_id, brand_id, from_day, to_day, store_ids, weight, created_by)
    values (p_product, p_brand, p_from, p_to, stores, p_weight, uid);
  else
    update sponsored set product_id = p_product, brand_id = p_brand, from_day = p_from, to_day = p_to,
                         store_ids = stores, weight = p_weight
    where id = p_id;
    if not found then
      perform _fail('NOT_FOUND', 'That sponsorship is gone.');
    end if;
  end if;
  return ops_sponsored();
end $$;

-- Ops: removes a sponsorship. Returns ops_sponsored().
create or replace function public.ops_sponsored_delete(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  delete from sponsored where id = p_id;
  if not found then
    perform _fail('NOT_FOUND', 'That sponsorship is gone.');
  end if;
  return ops_sponsored();
end $$;

select public._apply_grants();
