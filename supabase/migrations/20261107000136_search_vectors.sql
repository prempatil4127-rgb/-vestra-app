-- Meaning search ("vectors"), learned from searches. The search worker embeds every product (title, brand, category,
-- approved tags in all languages, colours, occasions) and every new search phrase with a local model (Ollama bge-m3,
-- 1024 numbers). When someone searches a phrase that already has an embedding, products close in meaning join the
-- keyword results: strong keyword matches stay first, meaning fills in when keywords find little or nothing
-- ("sangeet ke liye" → lehengas). A phrase seen for the first time is keyword-only and queued for the worker; there
-- is never a model call while a shopper waits.
--
-- Vectors are real[] scaled to length 1 when saved, so similarity is a plain dot product in SQL. That works the same
-- in PGlite (which has no pgvector) and on Supabase.

insert into app_config (key, value, is_public) values
  ('search_vector_enabled', 'true', false),
  ('search_vector_min_similarity', '0.5', false)
on conflict (key) do nothing;

alter table public.search_events add column used_vector boolean not null default false;

create table public.product_embeddings (
  product_id uuid primary key references public.products (id) on delete cascade,
  embedding real[] not null,
  model text not null,
  text_hash text not null,                              -- md5 of the text embedded; a new text means a new embedding
  updated_at timestamptz not null default now()
);
alter table public.product_embeddings enable row level security;

-- Search phrases (normalised) and their embeddings. embedding null: waiting for the worker. Phrases that found
-- nothing, and frequent ones, are embedded first.
create table public.query_embeddings (
  normalized_query text primary key,
  embedding real[],
  model text,
  hits int not null default 0,
  zero_hits int not null default 0,
  last_searched_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  embedded_at timestamptz,
  embed_attempts int not null default 0,                -- failed embedding attempts; skipped after 3
  embed_error text
);
-- Products the model couldn't embed, for this text: skipped after 3 attempts until the text changes.
create table public.product_embed_failures (
  product_id uuid primary key references public.products (id) on delete cascade,
  text_hash text not null,
  attempts int not null default 1,
  last_error text,
  updated_at timestamptz not null default now()
);
alter table public.product_embed_failures enable row level security;

create index query_embeddings_pending_idx on public.query_embeddings (zero_hits desc, hits desc) where embedding is null;
alter table public.query_embeddings enable row level security;

-- The text a product is embedded from. Only approved tags (search_text), never AI tags waiting for review.
create function public._search_embed_text(p_product uuid) returns text
language sql stable security definer set search_path = public, extensions as $$
  select concat_ws(' | ', p.title, b.name, concat_ws(' > ', gc.name, pc.name, c.name), p.description,
                   (select string_agg(distinct s.colour, ', ') from skus s where s.product_id = p.id and s.is_active),
                   nullif(array_to_string(p.occasions, ', '), ''), nullif(t.search_text, ''))
  from products p
  join brands b on b.id = p.brand_id
  join categories c on c.id = p.category_id
  left join categories pc on pc.id = c.parent_id
  left join categories gc on gc.id = pc.parent_id
  left join product_search_tags t on t.product_id = p.id
  where p.id = p_product
$$;

-- A vector from the worker: exactly 1024 finite numbers, not all zero. Returned scaled to length 1.
create function public._search_vec(p jsonb) returns real[]
language plpgsql immutable as $$
declare
  v float8[];
  n float8;
begin
  if p is null or jsonb_typeof(p) <> 'array' or jsonb_array_length(p) <> 1024
     or exists (select 1 from jsonb_array_elements(p) x where jsonb_typeof(x) <> 'number' or abs((x #>> '{}')::float8) > 1e6) then
    perform _fail('BAD_VECTOR', 'A vector is 1024 finite numbers.');
  end if;
  v := array(select (x #>> '{}')::float8 from jsonb_array_elements(p) with ordinality e(x, i) order by i);
  n := sqrt((select sum(x * x) from unnest(v) x));
  if n is null or n = 0 or n = 'NaN'::float8 or n = 'Infinity'::float8 then
    perform _fail('BAD_VECTOR', 'A vector is 1024 finite numbers.');
  end if;
  return array(select (x / n)::real from unnest(v) with ordinality u(x, i) order by i);
end $$;

-- Worker: what needs embedding with p_model. Products whose text changed (or that have none, or another model's),
-- then search phrases waiting, zero-result and frequent ones first.
create function public.search_embed_work(p_model text, p_limit int default 16) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare v_limit int := least(greatest(coalesce(p_limit, 16), 1), 64);
begin
  if coalesce(trim(p_model), '') = '' then
    perform _fail('BAD_MODEL', 'Say which model makes the vectors.');
  end if;
  return jsonb_build_object(
    'products', (select coalesce(jsonb_agg(jsonb_build_object('product_id', x.id, 'text', x.txt, 'text_hash', md5(x.txt))), '[]')
                 from (select p.id, _search_embed_text(p.id) as txt
                       from products p join brands b on b.id = p.brand_id and b.status = 'approved'
                       left join product_embeddings e on e.product_id = p.id
                       where p.status = 'live'
                         and (e.product_id is null or e.model <> p_model or e.text_hash <> md5(_search_embed_text(p.id)))
                         and not exists (select 1 from product_embed_failures f where f.product_id = p.id and f.attempts >= 3
                                         and f.text_hash = md5(_search_embed_text(p.id)))
                       order by e.product_id is not null, p.created_at desc
                       limit v_limit) x),
    'queries', (select coalesce(jsonb_agg(q.normalized_query order by q.zero_hits desc, q.hits desc, q.last_searched_at desc), '[]')
                from (select * from query_embeddings
                      where (embedding is null or model <> p_model) and embed_attempts < 3
                      order by zero_hits desc, hits desc, last_searched_at desc limit v_limit) q));
end $$;

-- Worker: saves vectors made with p_model. p_products: [{product_id, text_hash, embedding}], p_queries:
-- [{query, embedding}], up to 64 of each. Each vector is checked (1024 finite numbers) and scaled to length 1.
create function public.search_save_embeddings(p_model text, p_products jsonb default '[]', p_queries jsonb default '[]')
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  x jsonb;
  v_products int := 0;
  v_queries int := 0;
begin
  if coalesce(trim(p_model), '') = '' or length(p_model) > 80 then
    perform _fail('BAD_MODEL', 'Say which model makes the vectors.');
  end if;
  if jsonb_typeof(coalesce(p_products, '[]')) <> 'array' or jsonb_typeof(coalesce(p_queries, '[]')) <> 'array'
     or jsonb_array_length(coalesce(p_products, '[]')) > 64 or jsonb_array_length(coalesce(p_queries, '[]')) > 64 then
    perform _fail('BAD_BATCH', 'Up to 64 products and 64 phrases at a time.');
  end if;
  for x in select value from jsonb_array_elements(coalesce(p_products, '[]')) loop
    if not exists (select 1 from products where id = (x ->> 'product_id')::uuid) then
      continue; -- deleted meanwhile
    end if;
    insert into product_embeddings (product_id, embedding, model, text_hash)
    values ((x ->> 'product_id')::uuid, _search_vec(x -> 'embedding'), p_model, coalesce(x ->> 'text_hash', ''))
    on conflict (product_id) do update set embedding = excluded.embedding, model = excluded.model,
                                           text_hash = excluded.text_hash, updated_at = now();
    delete from product_embed_failures where product_id = (x ->> 'product_id')::uuid;
    v_products := v_products + 1;
  end loop;
  for x in select value from jsonb_array_elements(coalesce(p_queries, '[]')) loop
    update query_embeddings set embedding = _search_vec(x -> 'embedding'), model = p_model, embedded_at = now()
    where normalized_query = x ->> 'query';
    if found then
      v_queries := v_queries + 1;
    end if;
  end loop;
  return jsonb_build_object('products', v_products, 'queries', v_queries);
end $$;

-- Keyword results plus, when the phrase has an embedding (p_qvec) and keywords found fewer than 10 strong matches,
-- the products closest in meaning (similarity at least search_vector_min_similarity, top 40). Strong keyword matches
-- (an average of 2 points a word or more: the word in the title, category or tags) come first, in stock first; then
-- everything else by similarity. Reasons get {field: 'vector', similarity}.
create function public._search_hybrid(p_store uuid, p_query text, p_qvec real[])
returns table (product_id uuid, matched int, score numeric, reasons jsonb, in_stock boolean, similarity real)
language sql stable security definer set search_path = public, extensions as $$
  with k as (select * from _search_ranked(p_store, p_query)),
  strong as (select count(*) as n from k where k.score / greatest(k.matched, 1) >= 2.0),
  -- shortcut: a brute-force dot product over every live product's real[] (fine for a few thousand products); when the
  -- catalogue passes that, a Supabase-only migration adds a pgvector column with an HNSW index and this reads it.
  v as (
    select e.product_id, (select sum(a * b) from unnest(e.embedding, p_qvec) u(a, b))::real as sim
    from product_embeddings e
    join products p on p.id = e.product_id and p.status = 'live'
    join brands b on b.id = p.brand_id and b.status = 'approved'
    where p_qvec is not null and (select n from strong) < 10
      and coalesce((_cfg('search_vector_enabled') #>> '{}')::boolean, true)),
  vv as (select * from v where v.sim >= coalesce((_cfg('search_vector_min_similarity') #>> '{}')::real, 0.5)
         order by v.sim desc limit 40),
  allc as (
    select coalesce(k.product_id, vv.product_id) as product_id, k.matched, k.score, k.reasons, vv.sim,
           coalesce(k.score / greatest(k.matched, 1) >= 2.0, false) as strong
    from k full join vv on vv.product_id = k.product_id),
  st as (
    select a.*, p.created_at,
           exists (select 1 from skus s join inventory i on i.sku_id = s.id and i.store_id = p_store
                   where s.product_id = p.id and s.is_active and i.on_hand - i.reserved > 0) as in_stock
    from allc a join products p on p.id = a.product_id)
  select st.product_id, coalesce(st.matched, 0), coalesce(st.score, 0),
         coalesce(st.reasons, '[]') || case when st.sim is null then '[]'::jsonb
                                            else jsonb_build_array(jsonb_build_object('field', 'vector',
                                                   'similarity', round(st.sim::numeric, 3))) end,
         st.in_stock, st.sim
  from st
  order by st.strong desc, st.in_stock desc, case when st.strong then st.score end desc nulls last,
           st.sim desc nulls last, st.score desc nulls last, st.created_at desc, st.product_id
  limit 500
$$;

-- A phrase's cached embedding, if any, and only if products have embeddings from the same model to compare with.
create function public._search_qvec(p_norm text) returns real[]
language sql stable security definer set search_path = public, extensions as $$
  select q.embedding from query_embeddings q
  where q.normalized_query = p_norm and q.embedding is not null
    and exists (select 1 from product_embeddings e where e.model = q.model)
$$;

-- Worker: an item the model couldn't embed (p_kind 'product' with its text_hash, or 'query'). After 3 failures it is
-- skipped (a product until its text changes), so one bad item never stalls the rest.
create function public.search_embed_failed(p_kind text, p_key text, p_error text, p_text_hash text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_attempts int;
begin
  if p_kind = 'product' then
    insert into product_embed_failures (product_id, text_hash, last_error)
    select id, coalesce(p_text_hash, ''), left(coalesce(p_error, 'unknown error'), 300) from products where id = p_key::uuid
    on conflict (product_id) do update set
      attempts = case when product_embed_failures.text_hash = excluded.text_hash then product_embed_failures.attempts + 1 else 1 end,
      text_hash = excluded.text_hash, last_error = excluded.last_error, updated_at = now()
    returning attempts into v_attempts;
  elsif p_kind = 'query' then
    update query_embeddings set embed_attempts = embed_attempts + 1, embed_error = left(coalesce(p_error, 'unknown error'), 300)
    where normalized_query = p_key
    returning embed_attempts into v_attempts;
  else
    perform _fail('BAD_KIND', 'Kind is product or query.');
  end if;
  if v_attempts is null then
    perform _fail('NOT_FOUND', 'No such product or phrase.');
  end if;
  return jsonb_build_object('attempts', v_attempts, 'skipped', v_attempts >= 3);
end $$;

-- Search in any of the five languages. Same filter arguments (minus p_ids) as browse. Returns
-- {event_id, results}: results are browse cards; event_id names this search for track_search_action (null for later
-- pages, an empty query, p_log false, or past 30 logged searches a minute for one person; the app keeps page one's).
-- With p_sort the matches are sorted like browse; without it, best match first. p_from_suggestion: the shopper picked
-- a suggestion or an intent chip. p_log false: a reload for new filters, not a new search.
-- 20261106000134, plus meaning search: a phrase with a cached embedding also gets products close in meaning
-- (_search_hybrid); a logged phrase without one is queued for the worker. search_events.used_vector says which.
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
  v_used boolean := false;
begin
  if v_norm is null then
    return jsonb_build_object('event_id', null, 'results',
      browse(p_store, p_category, null, p_occasion, p_limit, p_offset, p_express, null, p_brand, p_sort,
             p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions));
  end if;
  v_qvec := _search_qvec(v_norm);
  select coalesce(array_agg(r.product_id order by r.n), '{}'), coalesce(bool_or(r.similarity is not null), false)
  into v_ids, v_used
  from _search_hybrid(p_store, v_norm, v_qvec) with ordinality r(product_id, matched, score, reasons, in_stock, similarity, n);
  v_cards := case when p_sort is not null
                  then browse(p_store, p_category, null, p_occasion, p_limit, p_offset, p_express, v_ids, p_brand, p_sort,
                              p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions)
                  else _search_cards(v_ids, p_store, p_category, p_occasion, p_limit, p_offset, p_express, p_brand,
                                     p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions) end;
  -- Results are what the shopper saw after filters. Logging stops at 30 searches a minute per person (rate limit).
  if coalesce(p_offset, 0) <= 0 and coalesce(p_log, true)
     and (select count(*) from search_events where user_id is not distinct from v_uid
                                                and created_at > now() - interval '1 minute') < 30 then
    insert into search_events (user_id, store_id, query, normalized, results, out_of_stock_only, from_suggestion, latency_ms,
                               used_vector)
    values (v_uid, (select id from stores where id = p_store), left(trim(p_query), 120), v_norm, jsonb_array_length(v_cards),
            jsonb_array_length(v_cards) > 0
              and not exists (select 1 from jsonb_array_elements(v_cards) c where (c ->> 'in_stock')::boolean),
            coalesce(p_from_suggestion, false),
            greatest(0, round(extract(epoch from clock_timestamp() - v_started) * 1000))::int, v_used)
    returning id into v_event;
    -- Learn from searches: the worker embeds this phrase later (zero-result and frequent phrases first).
    insert into query_embeddings (normalized_query, hits, zero_hits)
    values (v_norm, 1, case when jsonb_array_length(v_cards) = 0 then 1 else 0 end)
    on conflict (normalized_query) do update set hits = query_embeddings.hits + 1,
      zero_hits = query_embeddings.zero_hits + excluded.zero_hits, last_searched_at = now();
  end if;
  return jsonb_build_object('event_id', v_event, 'results', v_cards);
end $$;

-- What a query finds and why: the groups and words it was expanded to, and for each result which group matched
-- where (title, brand, category, tag with its language, or fuzzy) and through what (query, synonym, dictionary).
-- Not logged. 20261106000134, plus meaning search: results matched by meaning carry {field: 'vector', similarity};
-- vector_cached says whether this phrase has an embedding yet.
create or replace function public.ops_search_test(p_store uuid, p_query text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_norm text;
  v_hits jsonb;
  v_cards jsonb;
begin
  perform _ops();
  v_norm := _search_norm(left(p_query, 120));
  select coalesce(jsonb_agg(jsonb_build_object('id', r.product_id, 'matched', r.matched, 'score', r.score, 'reasons', r.reasons,
                                               'similarity', r.similarity) order by r.n), '[]')
  into v_hits
  from (select * from _search_hybrid(p_store, v_norm, _search_qvec(v_norm))
                      with ordinality h(product_id, matched, score, reasons, in_stock, similarity, n) limit 100) r;
  v_cards := _search_cards(array(select (h ->> 'id')::uuid from jsonb_array_elements(v_hits) h), p_store, null, null, 100, 0,
                           null, null, null, null, null, null, null, null);
  return jsonb_build_object(
    'query', p_query, 'normalized', v_norm, 'groups', _search_groups(v_norm),
    'vector_cached', _search_qvec(v_norm) is not null,
    'total', jsonb_array_length(v_hits),
    'results', coalesce((select jsonb_agg(e || (h - 'id') order by x.n)
                         from jsonb_array_elements(v_cards) with ordinality x(e, n)
                         join jsonb_array_elements(v_hits) h on h ->> 'id' = e ->> 'id'), '[]'));
end $$;

-- Console > Search dashboard for the last p_days days (1, 7 or 30), optionally one city. 20261106000134, plus
-- searches.used_vector and vectors {products_embedded, products_missing, queries_embedded, queries_pending}.
create or replace function public.ops_search_overview(p_days int default 7, p_city text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_since timestamptz;
begin
  perform _ops();
  if p_days is null or p_days not in (1, 7, 30) then
    perform _fail('BAD_PERIOD', 'Pick 1, 7 or 30 days.');
  end if;
  v_since := now() - make_interval(days => p_days);
  return (
  with _search_period as (
    select e.id, e.user_id, e.normalized, e.results, e.latency_ms, e.out_of_stock_only, e.from_suggestion, e.used_vector,
           coalesce(_city_of(s), 'Unknown') as city, e.created_at
    from search_events e left join stores s on s.id = e.store_id
    where e.created_at > v_since and (p_city is null or coalesce(_city_of(s), 'Unknown') = p_city))
  select jsonb_build_object(
    'days', p_days, 'city', p_city,
    'searches', (select jsonb_build_object(
                   'total', count(*), 'unique_visitors', count(distinct user_id),
                   'signed_in_visitors', count(distinct user_id), 'guest_searches', count(*) filter (where user_id is null),
                   'zero_results', count(*) filter (where results = 0),
                   'zero_rate', coalesce(round(count(*) filter (where results = 0)::numeric / nullif(count(*), 0), 3), 0),
                   'out_of_stock_only', count(*) filter (where out_of_stock_only),
                   'used_vector', count(*) filter (where used_vector),
                   'from_suggestions', count(*) filter (where from_suggestion),
                   'clicked', (select count(distinct a.event_id) from search_actions a join _search_period e on e.id = a.event_id
                               where a.action = 'click'),
                   'click_through_rate', coalesce(round((select count(distinct a.event_id) from search_actions a
                                                         join _search_period e on e.id = a.event_id where a.action = 'click')::numeric
                                                        / nullif(count(*), 0), 3), 0),
                   'add_to_cart', (select count(*) from search_actions a join _search_period e on e.id = a.event_id
                                   where a.action = 'add_to_cart'),
                   'latency_p50_ms', coalesce(round(percentile_cont(0.5) within group (order by latency_ms))::int, 0),
                   'latency_p95_ms', coalesce(round(percentile_cont(0.95) within group (order by latency_ms))::int, 0))
                 from _search_period),
    'by_city', (select coalesce(jsonb_agg(jsonb_build_object('city', city, 'searches', n, 'zero_results', z) order by n desc, city), '[]')
                from (select city, count(*) as n, count(*) filter (where results = 0) as z from _search_period group by city) c),
    'zero_queries', (select coalesce(jsonb_agg(jsonb_build_object('query', z.q, 'count', z.n, 'last_at', z.last_at)
                                               order by z.n desc, z.last_at desc), '[]')
                     from (select normalized as q, count(*) as n, max(created_at) as last_at from _search_period
                           where results = 0 group by normalized order by n desc, last_at desc limit 20) z),
    'top_queries', (select coalesce(jsonb_agg(jsonb_build_object('query', z.q, 'count', z.n, 'results', z.r)
                                              order by z.n desc, z.q), '[]')
                    from (select normalized as q, count(*) as n, (array_agg(results order by created_at desc))[1] as r
                          from _search_period group by normalized order by n desc, q limit 20) z),
    'top_clicked', (select coalesce(jsonb_agg(jsonb_build_object('product_id', z.id, 'title', z.title, 'clicks', z.clicks,
                                                                 'add_to_cart', z.carts) order by z.clicks desc, z.title), '[]')
                    from (select p.id, p.title, count(*) filter (where a.action = 'click') as clicks,
                                 count(*) filter (where a.action = 'add_to_cart') as carts
                          from search_actions a join _search_period e on e.id = a.event_id join products p on p.id = a.product_id
                          group by p.id, p.title order by clicks desc, p.title limit 20) z),
    'tags', (select jsonb_build_object(
               'learned', coalesce((select sum(jsonb_array_length(l.value)) from product_search_tags t
                                    cross join lateral jsonb_each(t.tags) l
                                    where t.source in ('ai', 'manual') and t.reviewed_at > v_since), 0),
               'needs_review', (select count(*) from product_search_tags where review_status = 'needs_review'))),
    'vectors', (select jsonb_build_object(
                  'products_embedded', count(*) filter (where e.product_id is not null and e.text_hash = md5(_search_embed_text(p.id))),
                  'products_missing', count(*) filter (where e.product_id is null or e.text_hash <> md5(_search_embed_text(p.id))),
                  'queries_embedded', (select count(*) from query_embeddings where embedding is not null),
                  'queries_pending', (select count(*) from query_embeddings where embedding is null))
                from products p join brands b on b.id = p.brand_id and b.status = 'approved'
                left join product_embeddings e on e.product_id = p.id
                where p.status = 'live'),
    'queue', (select jsonb_object_agg(s, (select count(*) from search_tag_jobs j where j.status = s))
              from unnest(array['pending', 'working', 'done', 'failed', 'cancelled']) s),
    'products', (select jsonb_build_object('live', count(*), 'tagged', count(*) filter (where t.search_text <> ''),
                                           'untagged', count(*) filter (where coalesce(t.search_text, '') = ''))
                 from products p left join product_search_tags t on t.product_id = p.id where p.status = 'live'),
    'sources', (select jsonb_build_object('ai', count(*) filter (where t.source = 'ai'),
                                          'dictionary', count(*) filter (where t.source = 'dictionary'),
                                          'manual', count(*) filter (where t.source = 'manual'))
                from product_search_tags t join products p on p.id = t.product_id and p.status = 'live')));
end $$;

-- 20261106000134, plus the search worker's embedding functions as service-only.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge',
                               'release_scheduled_orders',
                               'search_claim_tag_jobs', 'search_save_tags', 'search_fail_tag_job', 'search_purge',
                               'search_embed_work', 'search_save_embeddings', 'search_embed_failed'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  -- Future migrations must opt in to exposing routines; CREATE FUNCTION otherwise grants PUBLIC execute.
  execute 'alter default privileges revoke execute on functions from public, anon, authenticated';
  execute 'alter default privileges in schema public revoke execute on functions from public, anon, authenticated';
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname, p.prosecdef
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f'
             and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass
                             and d.objid = p.oid and d.deptype = 'e') loop
    if f.prosecdef then
      -- pg_temp must be explicit and last: otherwise temporary relations are searched first.
      execute format('alter function %s set search_path = pg_catalog, public, extensions, pg_temp', f.sig);
    end if;
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

select public._apply_grants();
