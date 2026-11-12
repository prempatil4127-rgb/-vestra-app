-- Search: the price, size and colour filters narrow a search before its 500 best are picked, like category and brand
-- (20261112000138). They used to apply after, so a narrow filter could show fewer matches than exist. Plus fixes from
-- reading 134-138 for a real Supabase database:
--   - kept meaning matches are cleared when a product's express flag or occasions change (a search can be narrowed
--     by both), and, for searches narrowed by price, size or colour, when a SKU changes
--   - one SKU update statement refreshes search text once per product, not once per SKU row
--   - products that existed before 20261106000134 get their dictionary tags now (on Supabase they had none; in the
--     tests every product is added after the migrations, so they always did)

-- What browse filters on, kept per product: the lowest price of its live SKUs, and their sizes and colours (colours
-- lower case and trimmed, as browse compares them). price is null when no SKU is live, so a price filter drops it. ----

alter table public.search_docs add column price bigint, add column sizes text[] not null default '{}',
  add column colours text[] not null default '{}';

-- 20261112000138, plus price, sizes and colours.
drop function public._search_doc_rows(uuid[]);
create function public._search_doc_rows(p_products uuid[])
returns table (product_id uuid, title text, brand text, cat text, tagtext text, live boolean, created_at timestamptz,
               category_id uuid, brand_id uuid, is_express boolean, occasions text[], price bigint, sizes text[],
               colours text[])
language sql stable security definer set search_path = public, extensions as $$
  select p.id,
    ' ' || coalesce(_search_norm(p.title), '') || ' ',
    ' ' || coalesce(_search_norm(b.name), '') || ' ',
    ' ' || coalesce(_search_norm(concat_ws(' ', c.name, pc.name, gc.name, array_to_string(c.keywords, ' '),
             array_to_string(pc.keywords, ' '), array_to_string(gc.keywords, ' '), array_to_string(p.occasions, ' '), p.gender,
             (select string_agg(distinct s.colour, ' ') from skus s where s.product_id = p.id and s.is_active))), '') || ' ',
    ' ' || coalesce(t.search_text, '') || ' ',
    p.status = 'live' and b.status = 'approved',
    p.created_at, p.category_id, p.brand_id, p.is_express, p.occasions,
    k.price, coalesce(k.sizes, '{}'), coalesce(k.colours, '{}')
  from products p
  join brands b on b.id = p.brand_id
  join categories c on c.id = p.category_id
  left join categories pc on pc.id = c.parent_id
  left join categories gc on gc.id = pc.parent_id
  left join product_search_tags t on t.product_id = p.id
  left join lateral (select min(s.price) as price, array_agg(distinct s.size) as sizes,
                            array_agg(distinct lower(trim(s.colour))) as colours
                     from skus s where s.product_id = p.id and s.is_active) k on true
  where p.id = any (p_products)
$$;

-- 20261112000138, plus price, sizes and colours.
create or replace function public._search_docs_refresh(p_products uuid[]) returns void
language sql security definer set search_path = public, extensions as $$
  insert into search_docs (product_id, title, brand, cat, tagtext, all_text, live, created_at, category_id, brand_id,
                           is_express, occasions, price, sizes, colours)
  select r.product_id, r.title, r.brand, r.cat, r.tagtext, r.title || r.brand || r.cat || r.tagtext, r.live, r.created_at,
         r.category_id, r.brand_id, r.is_express, r.occasions, r.price, r.sizes, r.colours
  from _search_doc_rows(p_products) r
  on conflict (product_id) do update set title = excluded.title, brand = excluded.brand, cat = excluded.cat,
    tagtext = excluded.tagtext, all_text = excluded.all_text, live = excluded.live, created_at = excluded.created_at,
    category_id = excluded.category_id, brand_id = excluded.brand_id, is_express = excluded.is_express,
    occasions = excluded.occasions, price = excluded.price, sizes = excluded.sizes, colours = excluded.colours;
$$;

-- SKUs: added, changed (price, size, colour, live or product) and deleted ones refresh their products' search text, and
-- clear the kept meaning matches of searches narrowed by price, size or colour. Statement triggers: a bulk change
-- refreshes each product once.

-- 20261107000137, plus the kept matches.
create or replace function public._search_doc_skus() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(select distinct product_id from changed));
  delete from search_vector_hits where scope::jsonb ?| array['min_price', 'max_price', 'sizes', 'colours'];
  return null;
end $$;

-- 20261107000137, plus the kept matches.
create or replace function public._search_doc_skus_gone() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(select distinct product_id from gone));
  delete from search_vector_hits where scope::jsonb ?| array['min_price', 'max_price', 'sizes', 'colours'];
  return null;
end $$;

-- Replaces the row trigger search_doc_sku (colour and is_active only, once per SKU row).
drop trigger search_doc_sku on public.skus;
drop function public._search_doc_sku();
create function public._search_doc_skus_changed() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare v_ids uuid[];
begin
  select array_agg(distinct x.id) into v_ids
  from now_rows n join was_rows o on o.id = n.id
  cross join lateral (values (n.product_id), (o.product_id)) x(id)
  where (n.product_id, n.is_active, n.price, n.size, n.colour) is distinct from (o.product_id, o.is_active, o.price, o.size, o.colour);
  if v_ids is not null then
    perform _search_docs_refresh(v_ids);
    delete from search_vector_hits where scope::jsonb ?| array['min_price', 'max_price', 'sizes', 'colours'];
  end if;
  return null;
end $$;
create trigger search_doc_skus_changed after update on public.skus referencing old table as was_rows new table as now_rows
  for each statement execute function public._search_doc_skus_changed();

-- A search can be narrowed by express and occasions too (20261112000138): changing them clears the kept matches.
drop trigger search_vector_hits_products on public.products;
create trigger search_vector_hits_products after update of status, category_id, brand_id, is_express, occasions on public.products
  for each statement execute function public._search_vector_hits_clear();

-- Products from before 20261106000134 have no search tags: their dictionary ones now (the nightly retag then queues
-- them for the AI tagger). Each new row refreshes its product's search text.
insert into public.product_search_tags (product_id, tags, source)
select p.id, public._search_dict_tags(p.id), 'dictionary' from public.products p
where not exists (select 1 from public.product_search_tags t where t.product_id = p.id);

-- Every product's price, sizes and colours.
select public._search_docs_refresh_all();

-- Narrowing ------------------------------------------------------------------------------------------------------------

-- A search's narrowing (from search_products: {categories: [ids, children included], brand, brands, express,
-- occasion, occasions, min_price, max_price, sizes, colours}, the same meaning as browse's arguments; colours lower
-- case and trimmed) as SQL conditions on search_docs s. Empty: none.
-- 20261112000138, plus price, sizes and colours.
create or replace function public._search_scope_sql(p_scope jsonb) returns text language sql immutable as $$
  select concat(
    case when p_scope ? 'categories' then format(' and s.category_id = any (%L::uuid[])', array(select jsonb_array_elements_text(p_scope -> 'categories'))) end,
    case when p_scope ? 'brand' then format(' and s.brand_id = %L::uuid', p_scope ->> 'brand') end,
    case when p_scope ? 'brands' then format(' and s.brand_id = any (%L::uuid[])', array(select jsonb_array_elements_text(p_scope -> 'brands'))) end,
    case when p_scope ? 'express' then format(' and s.is_express = %L::boolean', p_scope ->> 'express') end,
    case when p_scope ? 'occasion' then format(' and %L = any (s.occasions)', p_scope ->> 'occasion') end,
    case when p_scope ? 'occasions' then format(' and s.occasions && %L::text[]', array(select jsonb_array_elements_text(p_scope -> 'occasions'))) end,
    case when p_scope ? 'min_price' then format(' and s.price >= %L::bigint', p_scope ->> 'min_price') end,
    case when p_scope ? 'max_price' then format(' and s.price <= %L::bigint', p_scope ->> 'max_price') end,
    case when p_scope ? 'sizes' then format(' and s.sizes && %L::text[]', array(select jsonb_array_elements_text(p_scope -> 'sizes'))) end,
    case when p_scope ? 'colours' then format(' and s.colours && %L::text[]', array(select jsonb_array_elements_text(p_scope -> 'colours'))) end)
$$;

-- 20261112000138, plus price, sizes and colours in p_scope (the conditions of _search_scope_sql, written out here).
create or replace function public._search_near(p_query text, p_qvec real[], p_scope jsonb default '{}') returns table (product_id uuid, sim real)
language sql stable security definer set search_path = public, extensions as $$
  with kept as (select h.product_ids, h.sims from search_vector_hits h
                where p_qvec is not null and h.normalized_query = p_query and h.scope = coalesce(p_scope, '{}')::text
                  and h.created_at > now() - interval '1 hour'),
  sc as (select array(select jsonb_array_elements_text(p_scope -> 'categories'))::uuid[] as cats,
                array(select jsonb_array_elements_text(p_scope -> 'brands'))::uuid[] as brands,
                array(select jsonb_array_elements_text(p_scope -> 'occasions')) as occasions,
                array(select jsonb_array_elements_text(p_scope -> 'sizes')) as sizes,
                array(select jsonb_array_elements_text(p_scope -> 'colours')) as colours),
  scale as (select coalesce(sum(c.products), 0) > coalesce((_cfg('search_vector_scan_limit') #>> '{}')::int, 5000) as big
            from category_centroids c),
  near as (select array_agg(n.category_id) as ids
           from (select c.category_id from category_centroids c
                 where p_qvec is not null and (select big from scale) and not exists (select 1 from kept)
                   and (not coalesce(p_scope ? 'categories', false) or c.category_id = any (coalesce((select cats from sc), '{}')))
                 order by (select sum(a * b) from (select unnest(c.embedding) as a, unnest(p_qvec) as b) u) desc limit 4) n),
  -- shortcut: a brute-force dot product over live products' real[] (all of them up to a few thousand, then the nearest
  -- categories' ones); the long-term answer is a Supabase-only migration adding a pgvector column with an HNSW index.
  -- Only product vectors from the phrase's own model, and at most search_vector_scan_limit of them: on a big catalogue
  -- the newest of each nearest category (an equal share each), so the cost of one search has a ceiling.
  cap as (select coalesce((_cfg('search_vector_scan_limit') #>> '{}')::int, 5000) as n,
                 (select model from query_embeddings where normalized_query = p_query) as model),
  pool as (
    select x.product_id, x.embedding from (
      select e.product_id, e.embedding,
             row_number() over (partition by s.category_id order by e.updated_at desc, e.product_id) as k
      from product_embeddings e
      join search_docs s on s.product_id = e.product_id and s.live
      where p_qvec is not null and not exists (select 1 from kept) and e.model = (select model from cap)
        and ((select ids from near) is null or s.category_id = any (coalesce((select ids from near), '{}'::uuid[])))
        and (not coalesce(p_scope ? 'categories', false) or s.category_id = any (coalesce((select cats from sc), '{}')))
        and (p_scope ->> 'brand' is null or s.brand_id = (p_scope ->> 'brand')::uuid)
        and (not coalesce(p_scope ? 'brands', false) or s.brand_id = any (coalesce((select brands from sc), '{}')))
        and (p_scope ->> 'express' is null or s.is_express = (p_scope ->> 'express')::boolean)
        and (p_scope ->> 'occasion' is null or (p_scope ->> 'occasion') = any (s.occasions))
        and (not coalesce(p_scope ? 'occasions', false) or s.occasions && coalesce((select occasions from sc), '{}'))
        and (p_scope ->> 'min_price' is null or s.price >= (p_scope ->> 'min_price')::bigint)
        and (p_scope ->> 'max_price' is null or s.price <= (p_scope ->> 'max_price')::bigint)
        and (not coalesce(p_scope ? 'sizes', false) or s.sizes && coalesce((select sizes from sc), '{}'))
        and (not coalesce(p_scope ? 'colours', false) or s.colours && coalesce((select colours from sc), '{}'))
        and coalesce((_cfg('search_vector_enabled') #>> '{}')::boolean, true)) x
    where (select ids from near) is null or x.k <= ceil((select n from cap) / 4.0)
    limit (select n from cap)),
  v as (select pool.product_id, (select sum(a * b) from (select unnest(pool.embedding) as a, unnest(p_qvec) as b) u)::real as sim
        from pool)
  (select v.product_id, v.sim from v where v.sim >= coalesce((_cfg('search_vector_min_similarity') #>> '{}')::real, 0.5)
   order by v.sim desc limit 40)
  union all
  select u.product_id, u.sim from kept cross join lateral unnest(kept.product_ids, kept.sims) u(product_id, sim)
  where coalesce((_cfg('search_vector_enabled') #>> '{}')::boolean, true)
$$;

-- 20261112000138, plus: the price, size and colour filters narrow the search before its 500 best are picked too
-- (their kept meaning matches are kept per filter, like the other narrowings).
-- Search in any of the five languages. Same filter arguments (minus p_ids) as browse. Returns
-- {event_id, results}: results are browse cards; event_id names this search for track_search_action (null for later
-- pages, an empty query, p_log false, or past 30 logged searches a minute for one person; the app keeps page one's).
-- With p_sort the matches are sorted like browse; without it, best match first. p_from_suggestion: the shopper picked
-- a suggestion or an intent chip. p_log false: a reload for new filters, not a new search.
-- A phrase with a cached embedding also gets products close in meaning (_search_hybrid); a logged phrase without one
-- is queued for the worker. search_events.used_vector says which. The search runs against the store that delivers to
-- the shopper (_search_store), and the answer carries it as {store: {id, name, city, state, eta_min, express_eta_min,
-- serviceable, changed, open}}. NOT_SERVICEABLE when there is no store for this shopper at all.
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
  return jsonb_build_object('event_id', v_event, 'store', v_store, 'results', v_cards);
end $$;

select public._apply_grants();
