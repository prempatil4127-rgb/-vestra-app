// Search load test (not part of test:db): an in-memory database with the real migrations and seed, plus N synthetic
// live products cloned from the seed catalogue (varied titles, brands, colours, stock, tags and fake vectors), then
// P50/P95 of search_products for representative queries.
//   node supabase/tests/perf/search_load.mjs [products=50000] [runs=10]
import { performance } from 'node:perf_hooks'
import { createDb, rpc } from '../../local/pglite.mjs'

const N = Number(process.argv[2] ?? 50000)
const RUNS = Number(process.argv[3] ?? 10)
const t0 = performance.now()
const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
console.log(`database ready in ${((performance.now() - t0) / 1000).toFixed(1)} s`)

// The same fake embedder as search_vector.test.mjs: wedding words one way, lighting words another.
const TOPICS = { baraat: 0, lehenga: 0, lehengas: 0, sangeet: 0, bridal: 0, sherwani: 0, shaadi: 0,
                 diya: 1, diyas: 1, lamp: 1, lamps: 1, lights: 1, candle: 1, candles: 1, ghar: 1, roshan: 1 }
const fakeVector = (text) => {
  const v = new Array(1024).fill(0)
  for (const w of text.toLowerCase().split(/[^a-zऀ-௿]+/).filter(Boolean)) {
    if (w in TOPICS) v[TOPICS[w]] += 5
    else v[10 + ([...w].reduce((h, c) => (h * 31 + c.charCodeAt(0)) >>> 0, 7) % 1000)] += 1
  }
  return v
}
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const seedWork = await service('search_embed_work', { p_model: 'fake', p_limit: 64 })
for (let i = 0; i < seedWork.products.length; i += 32) {
  const batch = seedWork.products.slice(i, i + 32)
  await service('search_save_embeddings', { p_model: 'fake',
    p_products: batch.map((p) => ({ product_id: p.product_id, text_hash: p.text_hash, embedding: fakeVector(p.text) })) })
}
const rest = await service('search_embed_work', { p_model: 'fake', p_limit: 64 })
if (rest.products.length) {
  await service('search_save_embeddings', { p_model: 'fake',
    p_products: rest.products.map((p) => ({ product_id: p.product_id, text_hash: p.text_hash, embedding: fakeVector(p.text) })) })
}

// N clones, set-based and with triggers off (bulk load): products, one SKU each, stock at both stores, tags, vectors.
const t1 = performance.now()
await db.exec(`
  set session_replication_role = replica;
  create temp table tpl as select row_number() over (order by p.id) - 1 as k, p.* from products p where p.status = 'live';
  create temp table brs as select row_number() over (order by id) - 1 as k, id from brands where status = 'approved';
  create temp table syn as
    select g, gen_random_uuid() as id, t.id as tpl_id, t.category_id, t.description, t.fabric, t.gender, t.occasions,
           t.hsn_code, t.gst_rate,
           (array['Classic','Festive','Everyday','Handcrafted','Premium','Soft','Bold','Summer','Winter','Royal','Pastel','Vintage'])[1 + g % 12]
             || ' ' || t.title || ' ' || g as title,
           (select id from brs where brs.k = g % (select count(*) from brs)) as brand_id,
           (array['Red','Black','White','Blue','Green','Yellow','Pink','Gold','Maroon','Beige','Teal','Orange'])[1 + (g / 7) % 12] as colour
    from generate_series(1, ${N}) g
    join tpl t on t.k = g % (select count(*) from tpl);
  insert into products (id, brand_id, category_id, title, description, fabric, gender, occasions, hsn_code, gst_rate, status, created_at)
  select id, brand_id, category_id, title, description, fabric, gender, occasions, hsn_code, gst_rate, 'live',
         now() - make_interval(hours => g % 3000) from syn;
  insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
  select s.id, 'SYN-' || s.g, 'M', s.colour, '#888888', 100000 + (s.g % 50) * 10000, 50000 + (s.g % 50) * 8000,
         '77' || lpad(s.g::text, 11, '0'), 300 from syn s;
  insert into inventory (store_id, sku_id, on_hand, bin_code)
  select st.id, k.id, case when k.price % 7 = 0 then 0 else 1 + k.price % 5 end, 'RSYN'
  from skus k join syn s on s.id = k.product_id cross join stores st;
  insert into product_search_tags (product_id, tags, source)
  select s.id, t.tags, 'dictionary' from syn s join product_search_tags t on t.product_id = s.tpl_id;
  insert into product_embeddings (product_id, embedding, model, text_hash)
  select s.id, e.embedding, e.model, 'synthetic' from syn s join product_embeddings e on e.product_id = s.tpl_id;
  set session_replication_role = origin;
`)
// Precomputed search text, when the schema has it (migration 137).
if ((await sql(`select to_regprocedure('public._search_docs_refresh_all()') as f`))[0].f) await sql('select public._search_docs_refresh_all()')
if ((await sql(`select to_regprocedure('public.search_refresh_centroids()') as f`))[0].f) {
  const t2 = performance.now()
  await sql('select public.search_refresh_centroids()')
  console.log(`category centroids in ${((performance.now() - t2) / 1000).toFixed(1)} s`)
}
await db.exec(`update app_config set value = '100000' where key = 'search_rate_per_minute'`) // a load test, not a shopper
await db.exec('analyze')
const [{ live }] = await sql(`select count(*)::int as live from products where status = 'live'`)
console.log(`${live} live products after ${((performance.now() - t1) / 1000).toFixed(1)} s of loading`)

// A cached embedding for the meaning-search phrase.
await sql(`insert into query_embeddings (normalized_query, hits) values ('baraat ki raat', 1) on conflict do nothing`)
await service('search_save_embeddings', { p_model: 'fake', p_queries: [{ query: 'baraat ki raat', embedding: fakeVector('baraat ki raat') }] })

const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [{ id: uid }] = await sql(`insert into auth.users (phone) values ('919811109876') returning id`)
const queries = [
  ['single word', 'kurta'], ['single word', 'saree'], ['Hindi', 'कुर्ता'], ['Tamil', 'புடவை'], ['typo', 'kurtaa'],
  ['2-word Hinglish', 'laal saadi'], ['3-word Hinglish', 'shaadi ke liye'], ['3-word English', 'red cotton kurta'],
  ['meaning (cached vector)', 'baraat ki raat'], ['zero results', 'zxqv blorp'],
  ['inside the Sarees page', 'cotton', { p_category: 'women-sarees' }],
  ['price Rs 1,000-1,500', 'kurta', { p_min_price: 100000, p_max_price: 150000 }],
]
console.log(`\n| query | kind | results | P50 ms | P95 ms |\n|---|---|---|---|---|`)
for (const [kind, q, args] of queries) {
  const ms = []
  let n = 0
  for (let i = 0; i < RUNS; i++) {
    const t = performance.now()
    const r = await rpc(db, { role: 'authenticated', sub: uid }, 'search_products', { p_store: store, p_query: q, p_log: false, ...args })
    ms.push(performance.now() - t)
    n = r.results.length
  }
  ms.sort((a, b) => a - b)
  console.log(`| ${q} | ${kind} | ${n} | ${ms[Math.floor(RUNS / 2)].toFixed(0)} | ${ms[Math.min(RUNS - 1, Math.floor(RUNS * 0.95))].toFixed(0)} |`)
}

// PROFILE=1: where the time goes for one query.
if (process.env.PROFILE) {
  const q = process.env.PROFILE_QUERY || 'baraat ki raat'
  const t = async (label, text, params = []) => {
    const s = performance.now()
    const r = await sql(text, params)
    console.log(`${label}: ${(performance.now() - s).toFixed(0)} ms (${JSON.stringify(r[0])})`)
  }
  await t('groups', `select jsonb_array_length(_search_groups($1)) as n`, [q])
  await t('keyword ranked', `select count(*) from _search_ranked($1, $2)`, [store, q])
  await t('hybrid', `select count(*) from _search_hybrid($1, $2, _search_qvec($2))`, [store, q])
  await t('vector near categories', `select count(*) from product_embeddings e join products p on p.id = e.product_id
    where p.category_id in (select c.category_id from category_centroids c
      order by (select sum(a * b) from unnest(c.embedding, _search_qvec($1)) u(a, b)) desc limit 4)`, [q])
}
if (process.env.PROFILE) {
  const s1 = performance.now()
  console.log(JSON.stringify((await sql(`select sum(products) as n, count(*) as cats from category_centroids`))[0]))
  console.log(JSON.stringify((await sql(`select _cfg('search_vector_scan_limit') as lim`))[0]))
  const plan = await sql(`explain analyze select * from _search_hybrid($1, 'baraat ki raat', _search_qvec('baraat ki raat'))`, [store])
  console.log(plan.map((r) => r['QUERY PLAN']).join('\n').slice(0, 1500), (performance.now() - s1).toFixed(0))
}
if (process.env.PROFILE) {
  const t = async (label, text) => { const s = performance.now(); const r = await sql(text, [store]); console.log(`${label}: ${(performance.now() - s).toFixed(0)} ms ${JSON.stringify(r[0])}`) }
  await t('v standalone', `with near as (select c.category_id from category_centroids c order by (select sum(a * b) from unnest(c.embedding, _search_qvec('baraat ki raat')) u(a, b)) desc limit 4)
    select count(*), max(sim) from (select (select sum(a * b) from unnest(e.embedding, _search_qvec('baraat ki raat')) u(a, b)) as sim
    from product_embeddings e join products p on p.id = e.product_id and p.status = 'live' where p.category_id in (select category_id from near)) x where $1::uuid is not null`)
  await t('v with qvec var', `with q as (select _search_qvec('baraat ki raat') as v), near as (select c.category_id from category_centroids c order by (select sum(a * b) from unnest(c.embedding, (select v from q)) u(a, b)) desc limit 4)
    select count(*), max(sim) from (select (select sum(a * b) from unnest(e.embedding, (select v from q)) u(a, b)) as sim
    from product_embeddings e join products p on p.id = e.product_id and p.status = 'live' where p.category_id in (select category_id from near)) x where $1::uuid is not null`)
}
