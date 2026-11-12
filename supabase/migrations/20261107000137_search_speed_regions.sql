-- Search, round three:
--   - speed: every product's search text is computed once and kept (search_docs), and a query first picks candidate
--     products through a trigram index on it, instead of normalising every product's text on every search
--   - meaning search at scale: with more than a few thousand embedded products, only products in the categories
--     closest in meaning are compared (category centroids), instead of every product
--   - search always uses the store that delivers to the shopper, and says which ({store} with the results)
--   - search analytics by state, city and store over time, for Console's graphs; stores get a state
--   - more intents shoppers type ("sangeet ke liye", "maa ke liye", "ghar sajana", "puja ke liye", ...)

-- Stores: state ----------------------------------------------------------------------------------------------------

alter table public.stores add column state text;

create function public._state_for_city(p_city text) returns text language sql immutable as $$
  select case p_city
    when 'Pune' then 'Maharashtra' when 'Mumbai' then 'Maharashtra' when 'Bengaluru' then 'Karnataka'
    when 'Delhi' then 'Delhi' when 'Hyderabad' then 'Telangana' when 'Chennai' then 'Tamil Nadu'
    when 'Kolkata' then 'West Bengal' when 'Ahmedabad' then 'Gujarat' end
$$;

-- A store's state: what central set, else from its city (_city_of).
create function public._state_of(p_store public.stores) returns text language sql immutable as $$
  select coalesce(nullif(btrim(p_store.state), ''), _state_for_city(_city_of(p_store)))
$$;
update public.stores s set state = _state_of(s) where state is null;

-- New stores get their state from their city; a city change moves the state along, unless central set the state
-- themselves (it differs from what the old city gives) or set it in the same change. Clearing it works it out again.
create function public._store_state() returns trigger language plpgsql as $$
begin
  if tg_op = 'INSERT' or nullif(btrim(new.state), '') is null then
    new.state := coalesce(nullif(btrim(new.state), ''), _state_for_city(_city_of(new)));
  elsif new.state is not distinct from old.state
        and (old.state is null or old.state = _state_for_city(_city_of(old))) then
    new.state := _state_for_city(_city_of(new));
  end if;
  return new;
end $$;
create trigger store_state before insert or update of city, code, state on public.stores
  for each row execute function public._store_state();

-- Search text, kept ---------------------------------------------------------------------------------------------------

-- What search matches against, per product, normalised once: title, brand, category (names, keywords, occasions,
-- gender, colours) and tags, each padded with spaces for whole-word matching. all_text joins them for the index.
create table public.search_docs (
  product_id uuid primary key references public.products (id) on delete cascade,
  title text not null,
  brand text not null,
  cat text not null,
  tagtext text not null,
  all_text text not null,
  live boolean not null
);
create index search_docs_trgm_idx on public.search_docs using gin (all_text extensions.gin_trgm_ops) where live;
alter table public.search_docs enable row level security;

create function public._search_doc_rows(p_products uuid[])
returns table (product_id uuid, title text, brand text, cat text, tagtext text, live boolean)
language sql stable security definer set search_path = public, extensions as $$
  select p.id,
    ' ' || coalesce(_search_norm(p.title), '') || ' ',
    ' ' || coalesce(_search_norm(b.name), '') || ' ',
    ' ' || coalesce(_search_norm(concat_ws(' ', c.name, pc.name, gc.name, array_to_string(c.keywords, ' '),
             array_to_string(pc.keywords, ' '), array_to_string(gc.keywords, ' '), array_to_string(p.occasions, ' '), p.gender,
             (select string_agg(distinct s.colour, ' ') from skus s where s.product_id = p.id and s.is_active))), '') || ' ',
    ' ' || coalesce(t.search_text, '') || ' ',
    p.status = 'live' and b.status = 'approved'
  from products p
  join brands b on b.id = p.brand_id
  join categories c on c.id = p.category_id
  left join categories pc on pc.id = c.parent_id
  left join categories gc on gc.id = pc.parent_id
  left join product_search_tags t on t.product_id = p.id
  where p.id = any (p_products)
$$;

create function public._search_docs_refresh(p_products uuid[]) returns void
language sql security definer set search_path = public, extensions as $$
  insert into search_docs (product_id, title, brand, cat, tagtext, all_text, live)
  select r.product_id, r.title, r.brand, r.cat, r.tagtext, r.title || r.brand || r.cat || r.tagtext, r.live
  from _search_doc_rows(p_products) r
  on conflict (product_id) do update set title = excluded.title, brand = excluded.brand, cat = excluded.cat,
    tagtext = excluded.tagtext, all_text = excluded.all_text, live = excluded.live;
$$;

-- Every product's search text from scratch (after a bulk load; the triggers below keep it current otherwise).
create function public._search_docs_refresh_all() returns int
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(select id from products));
  return (select count(*) from search_docs);
end $$;

create function public._search_doc_product() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array[new.id]);
  return null;
end $$;
create function public._search_doc_skus() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(select distinct product_id from changed));
  return null;
end $$;
create function public._search_doc_sku() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array[new.product_id]);
  return null;
end $$;
create function public._search_doc_tags() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array[new.product_id]);
  return null;
end $$;
create function public._search_doc_brand() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(select id from products where brand_id = new.id));
  return null;
end $$;
create function public._search_doc_category() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(
    select p.id from products p join categories c on c.id = p.category_id left join categories pc on pc.id = c.parent_id
    where new.id in (c.id, c.parent_id, pc.parent_id)));
  return null;
end $$;

create trigger search_doc_product after insert or update on public.products
  for each row execute function public._search_doc_product();
create trigger search_doc_skus_added after insert on public.skus referencing new table as changed
  for each statement execute function public._search_doc_skus();
create trigger search_doc_sku after update of colour, is_active on public.skus
  for each row execute function public._search_doc_sku();
create function public._search_doc_skus_gone() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_docs_refresh(array(select distinct product_id from gone));
  return null;
end $$;
create trigger search_doc_skus_deleted after delete on public.skus referencing old table as gone
  for each statement execute function public._search_doc_skus_gone();
create trigger search_doc_tags after insert or update of tags on public.product_search_tags
  for each row execute function public._search_doc_tags();
create trigger search_doc_brand after update of name, status on public.brands
  for each row execute function public._search_doc_brand();
create trigger search_doc_category after update of name, keywords, parent_id on public.categories
  for each row execute function public._search_doc_category();

select public._search_docs_refresh_all();

-- Scores the given products against the query groups (_search_hits does the choosing): per group the best match,
-- as in 20261106000134; each expansion word is first checked against the product's whole text, so words that are not
-- there cost one look. A synonym's words count a little less the further down its list they are ("sangeet": lehenga
-- before dress), so ops list them in order of importance.
create function public._search_score(p_products uuid[], p_groups jsonb)
returns table (product_id uuid, matched int, score numeric, reasons jsonb)
language sql stable security definer set search_path = public, extensions as $$
  with g as (
    select x.n, x.g ->> 'gram' as gram,
           array(select jsonb_array_elements_text(x.g -> 'terms')) as terms,
           array(select jsonb_array_elements_text(x.g -> 'via')) as via
    from jsonb_array_elements(coalesce(p_groups, '[]')) with ordinality x(g, n)),
  prod as (
    select d.product_id as id, t.tags, d.title, d.brand, d.cat, d.tagtext, d.all_text
    from search_docs d left join product_search_tags t on t.product_id = d.product_id
    where d.product_id = any (p_products)),
  m as (
    select p.id, p.tags, g.n, g.gram, best.score, best.field, best.term, best.via
    from prod p cross join g
    cross join lateral (
      select o.* from (
        select (case h.field when 'tag' then 2.0 when 'category' then 2.5 else 3.0 end)
                 - (case when a.via = 'query' then 0 else 0.5 end)
                 - (case when a.via = 'synonym' then 0.01 * least(a.pos, 20) else 0 end) as score, h.field, a.term, a.via
        from unnest(g.terms, g.via) with ordinality a(term, via, pos)
        cross join lateral (values ('title', p.title), ('brand', p.brand), ('category', p.cat), ('tag', p.tagtext)) h(field, txt)
        where strpos(p.all_text, ' ' || a.term) > 0
          and (h.field <> 'brand' or a.via = 'query')
          and (strpos(h.txt, ' ' || a.term || ' ') > 0 or strpos(h.txt, ' ' || a.term || 's ') > 0
               or strpos(h.txt, ' ' || a.term || 'es ') > 0)
        union all
        select 1.0, 'fuzzy', g.gram, 'query'
        where char_length(g.gram) >= 5 and cardinality(g.terms) = 1 and word_similarity(g.gram, p.all_text) >= 0.6
      ) o order by o.score desc limit 1) best)
  select m.id, count(*)::int, sum(m.score),
         jsonb_agg(jsonb_build_object('group', m.gram, 'field', m.field, 'term', m.term, 'via', m.via,
           'lang', case when m.field = 'tag' then
                     (select l.key from jsonb_each(m.tags) l
                      where exists (select 1 from jsonb_array_elements_text(l.value) v where strpos(' ' || v || ' ', ' ' || m.term || ' ') > 0)
                      order by l.key = 'en' desc, l.key limit 1) end) order by m.n)
  from m group by m.id
$$;

-- 20261106000134, reading the kept search text, and only for candidates: products whose text contains one of the
-- query's words (or, for a typo, is close to it), found through the trigram index. Candidates are scored in two
-- tiers: first those that could match the most groups; only if none of them really does are the rest scored. It
-- returns only the products matching the most groups (all _search_ranked uses), the same ones as before.
-- shortcut: words under 3 letters ("மை") can't use the index and scan every product's text; fine while rare.
create or replace function public._search_hits(p_groups jsonb)
returns table (product_id uuid, matched int, score numeric, reasons jsonb)
language sql stable security definer set search_path = public, extensions as $$
  with g as (
    select x.n, x.g ->> 'gram' as gram,
           array(select jsonb_array_elements_text(x.g -> 'terms')) as terms,
           array(select jsonb_array_elements_text(x.g -> 'via')) as via
    from jsonb_array_elements(coalesce(p_groups, '[]')) with ordinality x(g, n)),
  words as (select distinct g.n, w from g cross join lateral unnest(g.terms) w),
  hits as (
    select distinct d.product_id, words.n from words cross join lateral (
      select s.product_id from search_docs s where s.live and s.all_text like '%' || words.w || '%') d
    union
    select d.product_id, g.n from g cross join lateral (
      select s.product_id from search_docs s
      where s.live and char_length(g.gram) >= 5 and cardinality(g.terms) = 1 and g.gram <% s.all_text) d),
  cand as (select h.product_id, count(distinct h.n) as est from hits h group by h.product_id),
  top_est as (select max(est) as e from cand),
  scored_top as (select * from _search_score(array(select product_id from cand where est = (select e from top_est)), p_groups)),
  scored_rest as (
    select * from _search_score(array(select product_id from cand where est < (select e from top_est)), p_groups)
    where coalesce((select max(matched) from scored_top), 0) < (select e from top_est)),
  m as (select * from scored_top union all select * from scored_rest)
  select m.product_id, m.matched, m.score, m.reasons from m where m.matched = (select max(matched) from m)
$$;

-- Meaning search at scale ---------------------------------------------------------------------------------------------

insert into app_config (key, value, is_public) values ('search_vector_scan_limit', '5000', false) on conflict (key) do nothing;

-- The average direction of each category's product vectors (scaled to length 1), for picking which categories to
-- compare against when the catalogue is too big to compare every product.
create table public.category_centroids (
  category_id uuid primary key references public.categories (id) on delete cascade,
  embedding real[] not null,
  products int not null,
  updated_at timestamptz not null default now()
);
alter table public.category_centroids enable row level security;

-- Recomputes the centroids (the worker after a round of embeddings, and nightly). Returns how many categories.
create function public.search_refresh_centroids() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare v_n int;
begin
  lock table category_centroids in exclusive mode; -- searches keep reading the old ones until this commits
  delete from category_centroids where true;
  -- The newest 100 products of each category stand for it: enough to point the way, cheap on a big catalogue.
  insert into category_centroids (category_id, embedding, products)
  select x.category_id, array(select (v / x.norm)::real from unnest(x.sums) with ordinality u(v, i) order by i), x.n
  from (select s.category_id, s.sums, s.n, sqrt((select sum(v * v) from unnest(s.sums) v)) as norm
        from (select a.category_id, array_agg(a.total order by a.i) as sums,
                     (select count(*) from product_embeddings e2 join products p2 on p2.id = e2.product_id and p2.status = 'live'
                      where p2.category_id = a.category_id) as n
              from (select smp.category_id, u.i, sum(u.v) as total
                    from (select e.embedding, p.category_id,
                                 row_number() over (partition by p.category_id order by e.updated_at desc, e.product_id) as k
                          from product_embeddings e join products p on p.id = e.product_id and p.status = 'live') smp
                    cross join lateral unnest(smp.embedding) with ordinality u(v, i)
                    where smp.k <= 100
                    group by smp.category_id, u.i) a
              group by a.category_id) s) x
  where x.norm > 0;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- Search limits --------------------------------------------------------------------------------------------------------

insert into app_config (key, value, is_public) values
  ('search_rate_per_minute', '120', false),
  ('search_phrase_queue_max', '5000', false)
on conflict (key) do nothing;

-- Searches per person per minute (search_products), for the rate limit. search_purge clears old minutes.
create table public.search_rate (
  user_key uuid not null,
  minute timestamptz not null,
  calls int not null,
  primary key (user_key, minute)
);
alter table public.search_rate enable row level security;
create index search_events_normalized_idx on public.search_events (normalized, user_id);

-- 20261106000134, plus: phrases nobody searched for 90 days that were never embedded (or rarely searched) go, and so
-- do rate-limit minutes older than an hour.
create or replace function public.search_purge() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_anon int;
  v_deleted int;
  v_phrases int;
begin
  update search_events set user_id = null where user_id is not null and created_at < now() - interval '30 days';
  get diagnostics v_anon = row_count;
  delete from search_events where created_at < now() - interval '90 days';
  get diagnostics v_deleted = row_count;
  delete from query_embeddings where last_searched_at < now() - interval '90 days' and (embedding is null or hits < 3);
  get diagnostics v_phrases = row_count;
  delete from search_rate where minute < now() - interval '1 hour';
  return jsonb_build_object('anonymised', v_anon, 'deleted', v_deleted, 'phrases', v_phrases);
end $$;

-- Store connection -----------------------------------------------------------------------------------------------------

-- The store a search runs against, as {id, name, city, state, eta_min, express_eta_min, serviceable, changed, open}.
-- p_store is used when it is an active store that delivers to one of the shopper's saved addresses (or the shopper
-- has no address yet, or none we deliver to). Otherwise the store that delivers to the shopper's default address is
-- used instead, with changed: true, so the app can switch. No usable store at all: NOT_SERVICEABLE.
-- eta_min is the whole catalogue's delivery time to the shopper's address (express_eta_min for Express items); without
-- an address it is the store's own inner zone.
create function public._search_store(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_uid uuid := (select id from profiles where id = auth.uid());
  v_home uuid;
  v_sid uuid;
  v_ok boolean := p_store is not null and exists (select 1 from stores where id = p_store and is_active);
begin
  select z.store_id into v_home
  from addresses a cross join lateral (select * from _zone_at(a.location)) z
  where a.user_id = v_uid and z.store_id is not null
  order by a.is_default desc, a.updated_at desc limit 1;
  if v_ok and (v_home is null or v_home = p_store
               or exists (select 1 from addresses a cross join lateral (select * from _zone_at(a.location)) z
                          where a.user_id = v_uid and z.store_id = p_store)) then
    v_sid := p_store;
  elsif v_home is not null then
    v_sid := v_home;
  else
    perform _fail('NOT_SERVICEABLE', 'We don''t deliver here yet.');
  end if;
  return (
    select jsonb_build_object('id', s.id, 'name', s.name, 'city', _city_of(s), 'state', _state_of(s),
             'eta_min', coalesce(greatest(mine.catalog_eta_min, mine.rider_eta_min), greatest(inner_z.catalog_eta_min, inner_z.rider_eta_min)),
             'express_eta_min', coalesce(mine.rider_eta_min, inner_z.rider_eta_min),
             'serviceable', case when v_uid is null or not exists (select 1 from addresses where user_id = v_uid) then null
                                 else mine.store_id is not null end,
             'changed', v_sid is distinct from p_store, 'open', coalesce(_store_open(s.id), false))
    from stores s
    left join lateral (select z.* from addresses a cross join lateral (select * from _zone_at(a.location)) z
                       where a.user_id = v_uid and z.store_id = s.id
                       order by a.is_default desc, a.updated_at desc limit 1) mine on true
    left join lateral (select * from zones z where z.store_id = s.id and z.is_active order by z.rider_eta_min limit 1) inner_z on true
    where s.id = v_sid);
end $$;

-- Keyword results plus, when the phrase has an embedding (p_qvec) and keywords found fewer than 10 strong matches,
-- the products closest in meaning (similarity at least search_vector_min_similarity, top 40). Strong keyword matches
-- (an average of 2 points a word or more: the word in the title, category or tags) come first, in stock first; then
-- everything else by similarity. Reasons get {field: 'vector', similarity}.
-- 20261107000136, plus: past search_vector_scan_limit embedded products, only products in the 4 categories whose
-- centroid is closest are compared (search_refresh_centroids keeps them).
create or replace function public._search_hybrid(p_store uuid, p_query text, p_qvec real[])
returns table (product_id uuid, matched int, score numeric, reasons jsonb, in_stock boolean, similarity real)
language sql stable security definer set search_path = public, extensions as $$
  with k as (select * from _search_ranked(p_store, p_query)),
  strong as (select count(*) as n from k where k.score / greatest(k.matched, 1) >= 2.0),
  scale as (select coalesce(sum(c.products), 0) > coalesce((_cfg('search_vector_scan_limit') #>> '{}')::int, 5000) as big
            from category_centroids c),
  -- Computed once, as an array (an IN (...) under OR was re-run for every product row). Null: compare everything.
  near as (select array_agg(n.category_id) as ids
           from (select c.category_id from category_centroids c
                 where p_qvec is not null and (select big from scale)
                 order by (select sum(a * b) from unnest(c.embedding, p_qvec) u(a, b)) desc limit 4) n),
  -- shortcut: a brute-force dot product over live products' real[] (all of them up to a few thousand, then the nearest
  -- categories' ones); the long-term answer is a Supabase-only migration adding a pgvector column with an HNSW index.
  -- Only product vectors from the phrase's own model, and at most search_vector_scan_limit of them: on a big catalogue
  -- the newest of each nearest category (an equal share each), so the cost of one search has a ceiling.
  cap as (select coalesce((_cfg('search_vector_scan_limit') #>> '{}')::int, 5000) as n,
                 (select model from query_embeddings where normalized_query = p_query) as model),
  pool as (
    select x.product_id, x.embedding from (
      select e.product_id, e.embedding,
             row_number() over (partition by p.category_id order by e.updated_at desc, e.product_id) as k
      from product_embeddings e
      join products p on p.id = e.product_id and p.status = 'live'
      join brands b on b.id = p.brand_id and b.status = 'approved'
      where p_qvec is not null and (select n from strong) < 10 and e.model = (select model from cap)
        and ((select ids from near) is null or p.category_id = any (coalesce((select ids from near), '{}'::uuid[])))
        and coalesce((_cfg('search_vector_enabled') #>> '{}')::boolean, true)) x
    where (select ids from near) is null or x.k <= ceil((select n from cap) / 4.0)
    limit (select n from cap)),
  v as (select pool.product_id, (select sum(a * b) from unnest(pool.embedding, p_qvec) u(a, b))::real as sim from pool),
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

-- Search in any of the five languages. Same filter arguments (minus p_ids) as browse. Returns
-- {event_id, results}: results are browse cards; event_id names this search for track_search_action (null for later
-- pages, an empty query, p_log false, or past 30 logged searches a minute for one person; the app keeps page one's).
-- With p_sort the matches are sorted like browse; without it, best match first. p_from_suggestion: the shopper picked
-- a suggestion or an intent chip. p_log false: a reload for new filters, not a new search.
-- 20261106000134, plus meaning search: a phrase with a cached embedding also gets products close in meaning
-- (_search_hybrid); a logged phrase without one is queued for the worker. search_events.used_vector says which.
-- 20261107000136, plus the store: the search runs against the store that delivers to the shopper (_search_store), and
-- the answer carries it as {store: {id, name, city, state, eta_min, express_eta_min, serviceable, changed, open}}.
-- NOT_SERVICEABLE when there is no store for this shopper at all.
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
  select coalesce(array_agg(r.product_id order by r.n), '{}'), coalesce(bool_or(r.similarity is not null), false)
  into v_ids, v_used
  from _search_hybrid(v_sid, v_norm, v_qvec) with ordinality r(product_id, matched, score, reasons, in_stock, similarity, n);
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

-- Console > Search dashboard for the last p_days days (1, 7 or 30), optionally one city. 20261106000134, plus
-- searches.used_vector and vectors {products_embedded, products_missing, queries_embedded, queries_pending}.
-- 20261107000136, plus p_state and p_store filters ('Unknown' picks searches with no known state or city).
drop function public.ops_search_overview(int, text);
create function public.ops_search_overview(p_days int default 7, p_city text default null, p_state text default null,
                                           p_store uuid default null) returns jsonb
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
    where e.created_at > v_since and (p_city is null or coalesce(_city_of(s), 'Unknown') = p_city)
      and (p_state is null or coalesce(_state_of(s), 'Unknown') = p_state) and (p_store is null or e.store_id = p_store))
  select jsonb_build_object(
    'days', p_days, 'city', p_city, 'state', p_state, 'store', p_store,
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
                  'products_embedded', count(e.product_id),
                  'products_missing', count(*) - count(e.product_id),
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

-- Region analytics ------------------------------------------------------------------------------------------------

-- Console graphs: searches over the last p_days (1, 7 or 30) in hour or day buckets (India time), for all of India
-- or one state, city or store (p_value: its name, or the store id). Every bucket is listed, empty ones as zeros.
create function public.ops_search_timeseries(p_days int default 7, p_bucket text default 'day', p_scope text default 'india',
                                             p_value text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_start timestamp;
begin
  perform _ops();
  if p_days is null or p_days not in (1, 7, 30) then
    perform _fail('BAD_PERIOD', 'Pick 1, 7 or 30 days.');
  end if;
  if p_bucket is null or p_bucket not in ('hour', 'day') then
    perform _fail('BAD_BUCKET', 'Pick hours or days.');
  end if;
  if p_scope is null or p_scope not in ('india', 'state', 'city', 'store') or (p_scope <> 'india' and nullif(trim(p_value), '') is null) then
    perform _fail('BAD_SCOPE', 'Pick India, or a state, city or store.');
  end if;
  -- Whole buckets only: the last p_days days (or p_days * 24 hours), counting the current one.
  v_start := date_trunc(p_bucket, now() at time zone 'Asia/Kolkata')
             - case p_bucket when 'hour' then make_interval(hours => p_days * 24 - 1) else make_interval(days => p_days - 1) end;
  return (
    with e as (
      select date_trunc(p_bucket, ev.created_at at time zone 'Asia/Kolkata') as t, ev.id, ev.results, ev.latency_ms, ev.used_vector
      from search_events ev left join stores s on s.id = ev.store_id
      where ev.created_at at time zone 'Asia/Kolkata' >= v_start
        and (p_scope = 'india'
             or (p_scope = 'state' and coalesce(_state_of(s), 'Unknown') = p_value)
             or (p_scope = 'city' and coalesce(_city_of(s), 'Unknown') = p_value)
             or (p_scope = 'store' and ev.store_id::text = p_value))),
    agg as (
      select e.t, count(*) as searches, count(*) filter (where e.results = 0) as zero, count(*) filter (where e.used_vector) as vec,
             round(percentile_cont(0.5) within group (order by e.latency_ms))::int as p50,
             round(percentile_cont(0.95) within group (order by e.latency_ms))::int as p95
      from e group by e.t),
    act as (
      select e.t, count(*) filter (where a.action = 'click') as clicks, count(*) filter (where a.action = 'add_to_cart') as carts
      from search_actions a join e on e.id = a.event_id group by e.t),
    b as (select generate_series(v_start,
                                 date_trunc(p_bucket, now() at time zone 'Asia/Kolkata'),
                                 case p_bucket when 'hour' then interval '1 hour' else interval '1 day' end) as t)
    select coalesce(jsonb_agg(jsonb_build_object(
             't', to_char(b.t, 'YYYY-MM-DD"T"HH24:MI:SS"+05:30"'), 'searches', coalesce(agg.searches, 0),
             'zero_results', coalesce(agg.zero, 0), 'clicks', coalesce(act.clicks, 0), 'add_to_cart', coalesce(act.carts, 0),
             'p50_ms', agg.p50, 'p95_ms', agg.p95, 'used_vector', coalesce(agg.vec, 0)) order by b.t), '[]')
    from b left join agg on agg.t = b.t left join act on act.t = b.t);
end $$;

-- Console table: searches over the last p_days by state, city or store, busiest first.
create function public.ops_search_breakdown(p_days int default 7, p_level text default 'city') returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_since timestamptz;
begin
  perform _ops();
  if p_days is null or p_days not in (1, 7, 30) then
    perform _fail('BAD_PERIOD', 'Pick 1, 7 or 30 days.');
  end if;
  if p_level is null or p_level not in ('state', 'city', 'store') then
    perform _fail('BAD_LEVEL', 'Pick state, city or store.');
  end if;
  v_since := now() - make_interval(days => p_days);
  return (
    with e as (
      select ev.*,
             case p_level when 'state' then coalesce(_state_of(s), 'Unknown') when 'city' then coalesce(_city_of(s), 'Unknown')
                          else coalesce(s.id::text, 'unknown') end as key,
             case p_level when 'state' then coalesce(_state_of(s), 'Unknown') when 'city' then coalesce(_city_of(s), 'Unknown')
                          else coalesce(s.name, 'Unknown') end as label,
             exists (select 1 from search_actions a where a.event_id = ev.id and a.action = 'click') as clicked
      from search_events ev left join stores s on s.id = ev.store_id
      where ev.created_at > v_since)
    select coalesce(jsonb_agg(jsonb_build_object('key', x.key, 'label', x.label, 'searches', x.n, 'unique_visitors', x.uv,
                                                 'zero_rate', x.zr, 'ctr', x.ctr, 'p50_ms', x.p50, 'p95_ms', x.p95)
                              order by x.n desc, x.label), '[]')
    from (select e.key, max(e.label) as label, count(*) as n, count(distinct e.user_id) as uv,
                 round(count(*) filter (where e.results = 0)::numeric / count(*), 3) as zr,
                 round(count(*) filter (where e.clicked)::numeric / count(*), 3) as ctr,
                 round(percentile_cont(0.5) within group (order by e.latency_ms))::int as p50,
                 round(percentile_cont(0.95) within group (order by e.latency_ms))::int as p95
          from e group by e.key) x);
end $$;

-- More intents --------------------------------------------------------------------------------------------------------

-- What shoppers type for an occasion or a need, in Hinglish, Hindi, Marathi and Tamil, and what it should show.
insert into public.search_synonyms (term, expands_to, intent_label, sort)
select public._search_norm(x.term), x.expands_to, x.label, x.sort
from (values
  ('sangeet', '{lehenga,co-ord,sequin,dress,jhumka,potli}'::text[], null, 0),
  ('sangeet ke liye', '{lehenga,co-ord,sequin,dress,jhumka,potli}', 'Sangeet ke liye', 9),
  ('संगीत के लिए', '{lehenga,co-ord,sequin,dress,jhumka,potli}', null, 0),
  ('mehendi ke liye', '{lehenga,kurta set,dupatta,mehendi,bangles,jhumka}', null, 0),
  ('mehendi function', '{lehenga,kurta set,dupatta,mehendi,bangles,jhumka}', null, 0),
  ('मेहंदी के लिए', '{lehenga,kurta set,dupatta,mehendi,bangles,jhumka}', null, 0),
  ('haldi ke liye', '{kurta set,lehenga,dupatta,yellow,mehendi}', null, 0),
  ('हल्दी के लिए', '{kurta set,lehenga,dupatta,yellow,mehendi}', null, 0),
  ('gift for mom', '{saree,dupatta,attar,bangles,potli,candle,cushion,jhumka,choker}', 'Gift for Mom', 10),
  ('maa ke liye', '{saree,dupatta,attar,bangles,potli,candle,cushion,jhumka,choker}', null, 0),
  ('mummy ke liye', '{saree,dupatta,attar,bangles,potli,candle,cushion,jhumka,choker}', null, 0),
  ('माँ के लिए', '{saree,dupatta,attar,bangles,potli,candle,cushion,jhumka,choker}', null, 0),
  ('आईसाठी', '{saree,dupatta,attar,bangles,potli,candle,cushion,jhumka,choker}', null, 0),
  ('அம்மாவுக்கு பரிசு', '{saree,dupatta,attar,bangles,potli,candle,cushion,jhumka,choker}', null, 0),
  ('ghar sajana', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', 'Ghar sajana', 11),
  ('ghar ko sajana', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', null, 0),
  ('ghar sajane', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', null, 0),
  ('घर सजाना', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', null, 0),
  ('घर सजावट', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', null, 0),
  ('घर सजवायचे', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', null, 0),
  ('வீட்டு அலங்காரம்', '{cushion,vase,wall art,toran,diya,candle,lamp,rug,curtain,fairy lights}', null, 0),
  ('office ke liye', '{kurta,shirt,trousers,chinos,kurti}', null, 0),
  ('college ke liye', '{jeans,tee,crop,sneakers,tote,cargo,sweatshirt}', 'College', 12),
  ('college wear', '{jeans,tee,crop,sneakers,tote,cargo,sweatshirt}', null, 0),
  ('party wear', '{dress,co-ord,sequin,bomber,lipstick}', null, 0),
  ('party ke kapde', '{dress,co-ord,sequin,bomber,lipstick}', null, 0),
  ('festive wear', '{kurta set,lehenga,saree,dupatta,jutti,jhumka}', null, 0),
  ('tyohar ke liye', '{kurta set,lehenga,saree,dupatta,jutti,jhumka}', null, 0),
  ('त्योहार के लिए', '{kurta set,lehenga,saree,dupatta,jutti,jhumka}', null, 0),
  ('puja ke liye', '{diya,pooja thali,rangoli,toran,kurta,saree}', 'Puja ke liye', 13),
  ('पूजा के लिए', '{diya,pooja thali,rangoli,toran,kurta,saree}', null, 0),
  ('पूजेसाठी', '{diya,pooja thali,rangoli,toran,kurta,saree}', null, 0),
  ('பூஜைக்கு', '{diya,pooja thali,rangoli,toran,kurta,saree}', null, 0)
) as x(term, expands_to, label, sort)
on conflict (term) do nothing;

-- 20261107000136, plus search_refresh_centroids as service-only.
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
                               'search_embed_work', 'search_save_embeddings', 'search_refresh_centroids',
                               'search_embed_failed'];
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
