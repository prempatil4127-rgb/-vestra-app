-- Search, fast at 50,000 products, with the same answers:
--   - keyword search scores each product in the same pass that finds it (no per-word, per-field row explosion), and
--     when some product has every query word it finds just those through an exact word index (which intersects the
--     words itself); stock is checked only until 500 in-stock matches are found, instead of for every match
--   - a search inside a category or brand page (p_category, p_brand, p_brands, also p_express and occasions) is narrowed
--     before the 500 best are picked, not after, so a page's matches can't be crowded out by better ones elsewhere
--   - a query word expands to at most 20 terms (a typo close to several dictionary words used to give ~48)
--   - a phrase's meaning matches are kept after the first search that computes them, until a product vector, the
--     catalogue or a search_vector_* setting changes (or an hour passes), instead of being computed on every search

-- Kept search text: plus its words, for an exact word index; the product's created_at (the ranking's tie-break, so
-- ranking needs no join); and what a search can be narrowed by (category, brand, express, occasions) -------------------

alter table public.search_docs add column created_at timestamptz, add column category_id uuid, add column brand_id uuid,
  add column is_express boolean, add column occasions text[];
update public.search_docs d set created_at = p.created_at, category_id = p.category_id, brand_id = p.brand_id,
  is_express = p.is_express, occasions = p.occasions
from public.products p where p.id = d.product_id;
alter table public.search_docs alter column created_at set not null, alter column category_id set not null,
  alter column brand_id set not null, alter column is_express set not null, alter column occasions set not null;
-- So a narrowed typo search checks look-alikes only within the category or brand (the index ANDs them with the trigram one).
create index search_docs_category_idx on public.search_docs (category_id) where live;
create index search_docs_brand_idx on public.search_docs (brand_id) where live;

-- The distinct words of space-separated text. A term matches a field when ' term ' is in it (20261106000134), so a
-- product has it exactly when its words include it: the index below finds matches with no false ones to recheck.
create function public._search_words(p text) returns text[] language sql immutable as $$
  select array(select distinct w from unnest(string_to_array(p, ' ')) w where w <> '')
$$;
alter table public.search_docs add column words text[] generated always as (public._search_words(all_text)) stored;
create index search_docs_words_idx on public.search_docs using gin (words) where live;

-- 20261107000137, plus created_at, category_id, brand_id, is_express and occasions.
drop function public._search_doc_rows(uuid[]);
create function public._search_doc_rows(p_products uuid[])
returns table (product_id uuid, title text, brand text, cat text, tagtext text, live boolean, created_at timestamptz,
               category_id uuid, brand_id uuid, is_express boolean, occasions text[])
language sql stable security definer set search_path = public, extensions as $$
  select p.id,
    ' ' || coalesce(_search_norm(p.title), '') || ' ',
    ' ' || coalesce(_search_norm(b.name), '') || ' ',
    ' ' || coalesce(_search_norm(concat_ws(' ', c.name, pc.name, gc.name, array_to_string(c.keywords, ' '),
             array_to_string(pc.keywords, ' '), array_to_string(gc.keywords, ' '), array_to_string(p.occasions, ' '), p.gender,
             (select string_agg(distinct s.colour, ' ') from skus s where s.product_id = p.id and s.is_active))), '') || ' ',
    ' ' || coalesce(t.search_text, '') || ' ',
    p.status = 'live' and b.status = 'approved',
    p.created_at, p.category_id, p.brand_id, p.is_express, p.occasions
  from products p
  join brands b on b.id = p.brand_id
  join categories c on c.id = p.category_id
  left join categories pc on pc.id = c.parent_id
  left join categories gc on gc.id = pc.parent_id
  left join product_search_tags t on t.product_id = p.id
  where p.id = any (p_products)
$$;

-- 20261107000137, plus created_at, category_id, brand_id, is_express and occasions.
create or replace function public._search_docs_refresh(p_products uuid[]) returns void
language sql security definer set search_path = public, extensions as $$
  insert into search_docs (product_id, title, brand, cat, tagtext, all_text, live, created_at, category_id, brand_id,
                           is_express, occasions)
  select r.product_id, r.title, r.brand, r.cat, r.tagtext, r.title || r.brand || r.cat || r.tagtext, r.live, r.created_at,
         r.category_id, r.brand_id, r.is_express, r.occasions
  from _search_doc_rows(p_products) r
  on conflict (product_id) do update set title = excluded.title, brand = excluded.brand, cat = excluded.cat,
    tagtext = excluded.tagtext, all_text = excluded.all_text, live = excluded.live, created_at = excluded.created_at,
    category_id = excluded.category_id, brand_id = excluded.brand_id, is_express = excluded.is_express,
    occasions = excluded.occasions;
$$;

-- Keyword matching -----------------------------------------------------------------------------------------------------

-- 20261106000134, plus: at most 20 terms. Kept first: the word itself, then ops' synonyms in their order, then the
-- dictionary concepts it is, then those it looks most like. The kept terms are listed in the same order as before.
create or replace function public._search_group(p_gram text) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with alts as (
    select p_gram as term, 'query' as via, 0 as ord, 0::bigint as k, 1.0::real as near
    union all
    select _search_norm(u.x), 'synonym', 1, u.k, 1.0 from search_synonyms s cross join lateral unnest(s.expands_to) with ordinality u(x, k)
    where s.term = p_gram
    union all
    select e.term, 'dictionary', 2, 0, case when d.term = p_gram then 1.0 else similarity(d.term, p_gram) end
    from search_dictionary d join search_dictionary e on e.concept = d.concept
    where d.term = p_gram or (char_length(p_gram) >= 4 and similarity(d.term, p_gram) >= 0.6)),
  one as (select distinct on (term) term, via, ord, k, near from alts where term is not null order by term, ord, k, near desc),
  kept as (select * from one order by ord, near desc, k, term limit 20)
  select jsonb_build_object('gram', p_gram, 'terms', jsonb_agg(term order by ord, k, term), 'via', jsonb_agg(via order by ord, k, term))
  from kept
$$;

-- A search's narrowing (from search_products: {categories: [ids, children included], brand, brands, express,
-- occasion, occasions}, the same meaning as browse's arguments) as SQL conditions on search_docs s. Empty: none.
-- shortcut: price, size and colour filters still apply after the 500 best are picked (they live on SKUs, whose changes
-- don't refresh search_docs), so a narrow one can show fewer matches than exist; add them here when that matters.
create function public._search_scope_sql(p_scope jsonb) returns text language sql immutable as $$
  select concat(
    case when p_scope ? 'categories' then format(' and s.category_id = any (%L::uuid[])', array(select jsonb_array_elements_text(p_scope -> 'categories'))) end,
    case when p_scope ? 'brand' then format(' and s.brand_id = %L::uuid', p_scope ->> 'brand') end,
    case when p_scope ? 'brands' then format(' and s.brand_id = any (%L::uuid[])', array(select jsonb_array_elements_text(p_scope -> 'brands'))) end,
    case when p_scope ? 'express' then format(' and s.is_express = %L::boolean', p_scope ->> 'express') end,
    case when p_scope ? 'occasion' then format(' and %L = any (s.occasions)', p_scope ->> 'occasion') end,
    case when p_scope ? 'occasions' then format(' and s.occasions && %L::text[]', array(select jsonb_array_elements_text(p_scope -> 'occasions'))) end)
$$;

-- One query group (from _search_groups) as SQL against search_docs s:
--   find:  a condition the word index answers, met by every product the group matches (one of the terms, plus a
--          plural s/es, among its words; for a phrase, its first word)
--   score: the group's score for the product, null when it doesn't match; typo: the group can match by a typo
--   looks: for a typo group, the condition that finds look-alikes (the trigram index), cheap test first
-- The score is _search_score's, worked out field by field instead of term by term: the shopper's own word in the title
-- or brand 3, in the category 2.5, in the tags 2; a dictionary word half a point less; a synonym half a point and 0.01
-- per place down its list less (at most 0.2, so a better field always wins); a typo (5+ letters the dictionary and
-- synonyms don't know) 1. A term matches as a whole word, plus a plural s/es, as in 20261106000134.
create function public._search_group_sql(p_group jsonb, out find text, out score text, out typo boolean, out looks text)
language plpgsql immutable set search_path = public, extensions as $$
declare
  v_gram text := p_group ->> 'gram';
  v_terms text[] := array(select jsonb_array_elements_text(p_group -> 'terms'));
  v_via text[] := array(select jsonb_array_elements_text(p_group -> 'via'));
  -- Whole-word tests per field (title, brand, cat, tagtext) for the query word (q), its dictionary words (d) and
  -- synonyms (s); syn: the place of the first synonym found (1 = the query itself, so synonyms start at 2). Built with
  -- format() alone, so no term can change the SQL around it.
  v_f jsonb;
  -- A look-alike shares at least 60% of the word's trigrams (word_similarity can't be higher than that share), so first
  -- count those found in the text with strpos: ~100x cheaper than word_similarity, which then checks the few left.
  -- Trigrams with a space (word edges) or shown hashed (non-ASCII) can't be looked for that way and count as found.
  v_maybe text;
begin
  with t as (
    select u.t, u.v, u.k, fl.f,
           format('(strpos(s.%1$s, %2$L) > 0 and (strpos(s.%1$s, %3$L) > 0 or strpos(s.%1$s, %4$L) > 0 or strpos(s.%1$s, %5$L) > 0))',
                  fl.f, ' ' || u.t, ' ' || u.t || ' ', ' ' || u.t || 's ', ' ' || u.t || 'es ') as hit
    from unnest(v_terms, v_via) with ordinality u(t, v, k) cross join unnest(array['title', 'brand', 'cat', 'tagtext']) fl(f)),
  per as (
    select t.f, max(t.hit) filter (where t.k = 1) as q,
           coalesce(string_agg(t.hit, ' or ' order by t.k) filter (where t.v = 'dictionary'), 'false') as d,
           coalesce(string_agg(t.hit, ' or ' order by t.k) filter (where t.v = 'synonym'), 'false') as s,
           coalesce('case ' || string_agg(format('when %s then %s', t.hit, least(t.k, 20)), ' ' order by t.k)
                      filter (where t.v = 'synonym') || ' end', '0') as syn
    from t group by t.f)
  select jsonb_object_agg(per.f, jsonb_build_object('q', per.q, 'd', per.d, 's', per.s, 'syn', per.syn)) into v_f from per;
  find := (select format('s.words && %L::text[]', array_agg(distinct w))
           from unnest(v_terms) t cross join lateral unnest(case when strpos(t, ' ') > 0 then array[split_part(t, ' ', 1)]
                                                                 else array[t, t || 's', t || 'es'] end) w);
  typo := char_length(v_gram) >= 5 and cardinality(v_terms) = 1;
  if typo then
    select format('(%s) >= %s', coalesce(string_agg(format('(strpos(s.all_text, %L) > 0)::int', g) , ' + ')
                                           filter (where g !~ ' ' and g !~ '^0x'), '0'),
                  ceil(0.6 * count(*)) - count(*) filter (where g ~ ' ' or g ~ '^0x'))
    into v_maybe from unnest(show_trgm(v_gram)) g;
    looks := format('%s and s.all_text %%> %L', v_maybe, v_gram);
  end if;
  score := format('case when %s or %s then 3.0 when %s or %s then 2.5 when %s then 2.5 - 0.01 * %s
                        when %s or %s then 2.0 when %s then 2.0 - 0.01 * %s
                        when %s then 1.5 when %s then 1.5 - 0.01 * %s %s end',
                  v_f #>> '{title,q}', v_f #>> '{brand,q}', v_f #>> '{cat,q}', v_f #>> '{title,d}', v_f #>> '{title,s}', v_f #>> '{title,syn}',
                  v_f #>> '{tagtext,q}', v_f #>> '{cat,d}', v_f #>> '{cat,s}', v_f #>> '{cat,syn}',
                  v_f #>> '{tagtext,d}', v_f #>> '{tagtext,s}', v_f #>> '{tagtext,syn}',
                  case when typo then format('when %s and word_similarity(%L, s.all_text) >= 0.6 then 1.0', v_maybe, v_gram) else '' end);
end $$;

-- 20261106000134, faster, same answer: the products matching the most groups, in stock at the store first, then by
-- score and newest, at most 500. reasons is null here (ops_search_test adds them; search_products doesn't need them).
--   1. Usually some product has a word of every group: the word index finds just those (typo groups, which can also
--      match by a typo, are checked on what it finds).
--   2. A single typo-able word: its exact matches; products that only look like it (1 point, below every exact match)
--      are looked for only when exact matches don't already give 500 in stock.
--   3. Otherwise every group's matches (typo groups through the trigram index), as before.
-- Stock is then checked in rank order only until 500 in-stock products are found. p_scope (_search_scope_sql) narrows
-- every step, so the 500 are the best within it.
-- enable_seqscan off: with broad words the planner otherwise scans every product, several times slower than the index.
drop function public._search_ranked(uuid, text);
create function public._search_ranked(p_store uuid, p_query text, p_scope jsonb default '{}')
returns table (product_id uuid, matched int, score numeric, reasons jsonb, in_stock boolean)
language plpgsql stable security definer set search_path = public, extensions set enable_seqscan = off as $$
declare
  v_find text[];
  v_looks text[];
  v_scores text[];
  v_typos boolean[];
  v_ids uuid[] := '{}';
  v_m int[] := '{}';
  v_score numeric[] := '{}';
  v_at timestamptz[] := '{}';
  v_best int;
  v_in text := _search_scope_sql(coalesce(p_scope, '{}'));
  v_union text := 'select coalesce(array_agg(x.id), ''{}''), coalesce(array_agg(x.m), ''{}''), coalesce(array_agg(x.score), ''{}''),
                          coalesce(array_agg(x.at), ''{}'')
                   from (select u.id, count(*)::int as m, sum(u.score) as score, min(u.at) as at from (%s) u
                         where u.score is not null group by u.id) x';
begin
  select coalesce(array_agg(x.find order by g.n), '{}'), coalesce(array_agg(x.score order by g.n), '{}'),
         coalesce(array_agg(x.typo order by g.n), '{}'), coalesce(array_agg(x.looks order by g.n), '{}')
  into v_find, v_scores, v_typos, v_looks
  from jsonb_array_elements(_search_groups(p_query)) with ordinality g(j, n) cross join lateral _search_group_sql(g.j) x;
  if cardinality(v_scores) = 0 then
    return;
  end if;

  if false = any (v_typos) then
    execute format('select coalesce(array_agg(x.id), ''{}''), coalesce(array_agg(x.score), ''{}''), coalesce(array_agg(x.at), ''{}'') from (
                      select s.product_id as id, %s as score, s.created_at as at from search_docs s
                      where s.live and %s%s) x where x.score is not null',
                   array_to_string(v_scores, ' + '),
                   (select string_agg(u.f, ' and ') from unnest(v_find, v_typos) u(f, t) where not u.t), v_in)
    into v_ids, v_score, v_at;
    v_m := array_fill(cardinality(v_scores), array[cardinality(v_ids)]);
  elsif cardinality(v_scores) = 1 then
    execute format(v_union, format('select s.product_id as id, %s as score, s.created_at as at from search_docs s where s.live and (%s)%s',
                                   v_scores[1], v_find[1], v_in))
    into v_ids, v_m, v_score, v_at;
    if (select count(*) from (select 1 from unnest(v_ids, v_score) h(id, s)
                              where h.s > 1.0
                                and exists (select 1 from skus k join inventory v on v.sku_id = k.id and v.store_id = p_store
                                            where k.product_id = h.id and k.is_active and v.on_hand - v.reserved > 0)
                              limit 500) x) < 500 then
      v_ids := '{}';
    end if;
  end if;
  if cardinality(v_ids) = 0 then
    execute format(v_union, (
      select string_agg(format('select s.product_id as id, %s as score, s.created_at as at from search_docs s where s.live and (%s)%s', u.sc,
                               case when u.t then u.lk else u.l end, v_in), ' union all ')
      from unnest(v_scores, v_find, v_typos, v_looks) u(sc, l, t, lk)))
    into v_ids, v_m, v_score, v_at;
  end if;
  v_best := (select max(m) from unnest(v_m) m);

  return query
  with o as materialized (
    select h.id, h.m, h.s, h.at from unnest(v_ids, v_m, v_score, v_at) h(id, m, s, at) where h.m = v_best),
  -- In rank order, stock checked row by row until 500 are in stock (offset 0 keeps the check above the sort).
  inst as materialized (
    select z.* from (select o.* from o order by o.s desc, o.at desc, o.id offset 0) z
    where exists (select 1 from skus k join inventory v on v.sku_id = k.id and v.store_id = p_store
                  where k.product_id = z.id and k.is_active and v.on_hand - v.reserved > 0)
    limit 500),
  x as (
    select inst.id, inst.m, inst.s, inst.at, true as in_stock from inst
    union all
    select o.id, o.m, o.s, o.at, false from o
    where (select count(*) from inst) < 500 and not (o.id = any (array(select inst.id from inst))))
  select x.id, x.m, x.s, null::jsonb, x.in_stock from x
  order by x.in_stock desc, x.s desc, x.at desc, x.id
  limit 500;
end $$;

-- _search_ranked does all of it now.
drop function public._search_hits(jsonb);

-- Meaning matches, kept ------------------------------------------------------------------------------------------------

-- A phrase's meaning matches as _search_near last computed them, best first. Cleared by anything that could change them.
-- shortcut: the first search of a phrase after a change still compares vectors (~0.6 s at 50k), and a search racing a
-- change can keep stale matches for up to an hour; both go with the pgvector + HNSW migration.
create table public.search_vector_hits (
  normalized_query text not null references public.query_embeddings (normalized_query) on delete cascade,
  scope text not null default '{}',                    -- the search's narrowing (_search_scope_sql), as jsonb text
  product_ids uuid[] not null,
  sims real[] not null,
  created_at timestamptz not null default now(),
  primary key (normalized_query, scope)
);
alter table public.search_vector_hits enable row level security;

create function public._search_vector_hits_clear() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from search_vector_hits where true;
  return null;
end $$;
create trigger search_vector_hits_embeddings after insert or update or delete on public.product_embeddings
  for each statement execute function public._search_vector_hits_clear();
create trigger search_vector_hits_products after update of status, category_id, brand_id on public.products
  for each statement execute function public._search_vector_hits_clear();
create trigger search_vector_hits_brands after update of status on public.brands
  for each statement execute function public._search_vector_hits_clear();
create trigger search_vector_hits_centroids after insert or update or delete on public.category_centroids
  for each statement execute function public._search_vector_hits_clear();
create trigger search_vector_hits_config after insert or update or delete on public.app_config
  for each statement execute function public._search_vector_hits_clear();

create function public._search_vector_hits_phrase() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from search_vector_hits where normalized_query = new.normalized_query;
  return null;
end $$;
create trigger search_vector_hits_phrase after update of embedding, model on public.query_embeddings
  for each row execute function public._search_vector_hits_phrase();

-- The products closest in meaning to a phrase (p_qvec, its embedding): at most 40, similarity at least
-- search_vector_min_similarity, best first. The kept ones when there are (an hour at most); else 20261107000137's
-- comparison, with a cheaper dot product (one unnest per array: ~35% faster than unnest(a, b)), within p_scope (the
-- conditions of _search_scope_sql, written out here).
create function public._search_near(p_query text, p_qvec real[], p_scope jsonb default '{}') returns table (product_id uuid, sim real)
language sql stable security definer set search_path = public, extensions as $$
  with kept as (select h.product_ids, h.sims from search_vector_hits h
                where p_qvec is not null and h.normalized_query = p_query and h.scope = coalesce(p_scope, '{}')::text
                  and h.created_at > now() - interval '1 hour'),
  sc as (select array(select jsonb_array_elements_text(p_scope -> 'categories'))::uuid[] as cats,
                array(select jsonb_array_elements_text(p_scope -> 'brands'))::uuid[] as brands,
                array(select jsonb_array_elements_text(p_scope -> 'occasions')) as occasions),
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

-- 20261107000137, with the meaning part from _search_near (kept or computed) and the keyword matches' stock reused.
-- Keyword results plus, when the phrase has an embedding (p_qvec) and keywords found fewer than 10 strong matches,
-- the products closest in meaning. Strong keyword matches (an average of 2 points a word or more: the word in the
-- title, category or tags) come first, in stock first; then everything else by similarity. Reasons get
-- {field: 'vector', similarity}. p_scope narrows both parts (_search_scope_sql).
drop function public._search_hybrid(uuid, text, real[]);
create function public._search_hybrid(p_store uuid, p_query text, p_qvec real[], p_scope jsonb default '{}')
returns table (product_id uuid, matched int, score numeric, reasons jsonb, in_stock boolean, similarity real)
language sql stable security definer set search_path = public, extensions as $$
  with k as (select * from _search_ranked(p_store, p_query, p_scope)),
  strong as (select count(*) as n from k where k.score / greatest(k.matched, 1) >= 2.0),
  vv as (select n.product_id, n.sim from _search_near(p_query, p_qvec, p_scope) n where p_qvec is not null and (select n from strong) < 10),
  allc as (
    select coalesce(k.product_id, vv.product_id) as product_id, k.matched, k.score, k.reasons, k.in_stock, vv.sim,
           coalesce(k.score / greatest(k.matched, 1) >= 2.0, false) as strong
    from k full join vv on vv.product_id = k.product_id),
  st as (
    select a.product_id, a.matched, a.score, a.reasons, a.sim, a.strong, p.created_at,
           coalesce(a.in_stock, exists (select 1 from skus s join inventory i on i.sku_id = s.id and i.store_id = p_store
                                        where s.product_id = p.id and s.is_active and i.on_hand - i.reserved > 0)) as in_stock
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

-- 20261107000137, plus: a phrase's meaning matches are kept (search_vector_hits) after the search that computed them,
-- and the category, brand, express and occasion filters narrow the search before its 500 best are picked.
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
  v_strong int;
  v_near_ids uuid[];
  v_near_sims real[];
  v_scope jsonb := jsonb_strip_nulls(jsonb_build_object(
    'categories', case when p_category is not null then coalesce((select jsonb_agg(c) from _category_ids(p_category) c), '[]') end,
    'brand', p_brand,
    'brands', case when cardinality(p_brands) > 0 then to_jsonb(p_brands) end,
    'express', p_express,
    'occasion', p_occasion,
    'occasions', case when cardinality(p_occasions) > 0 then to_jsonb(p_occasions) end));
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

-- 20261107000136, with the keyword reasons from _search_score (_search_ranked no longer works them out).
-- What a query finds and why: the groups and words it was expanded to, and for each result which group matched
-- where (title, brand, category, tag with its language, or fuzzy) and through what (query, synonym, dictionary).
-- Not logged. Results matched by meaning carry {field: 'vector', similarity}; vector_cached says whether this phrase
-- has an embedding yet.
create or replace function public.ops_search_test(p_store uuid, p_query text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_norm text;
  v_hits jsonb;
  v_cards jsonb;
begin
  perform _ops();
  v_norm := _search_norm(left(p_query, 120));
  with r as (select * from _search_hybrid(p_store, v_norm, _search_qvec(v_norm))
                           with ordinality h(product_id, matched, score, reasons, in_stock, similarity, n) limit 100),
  k as (select * from _search_score(array(select r.product_id from r where r.matched > 0), _search_groups(v_norm)))
  select coalesce(jsonb_agg(jsonb_build_object('id', r.product_id, 'matched', r.matched, 'score', r.score,
                                               'reasons', coalesce(k.reasons, '[]') || r.reasons,
                                               'similarity', r.similarity) order by r.n), '[]')
  into v_hits
  from r left join k on k.product_id = r.product_id;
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

select public._apply_grants();
