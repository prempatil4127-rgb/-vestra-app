// Fast search (migration 138) gives the same answers as before: the reference here scores every live product the old
// way (_search_score), keeps those matching the most groups, and ranks them in stock first, then score, then newest.
// Also: the 500-in-stock shortcut and the typo shortcut at their edges, searches inside a category or brand page,
// the 20-term cap, kept meaning matches being cleared when anything they depend on changes, and who may call what.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
let phone = 919811120000
const shopper = async () => as(await user(String(++phone)))
const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)

const reference = (q) => sql(`
  with s as (select * from _search_score(array(select product_id from search_docs where live), _search_groups($2))),
  top as (select * from s where matched = (select max(matched) from s))
  select top.product_id as id, top.matched, round(top.score, 2)::float8 as score,
         exists (select 1 from skus k join inventory v on v.sku_id = k.id and v.store_id = $1
                 where k.product_id = top.product_id and k.is_active and v.on_hand - v.reserved > 0) as in_stock
  from top join products p on p.id = top.product_id
  order by in_stock desc, top.score desc, p.created_at desc, p.id limit 500`, [store, q])
const fast = (q) => sql(`select product_id as id, matched, round(score, 2)::float8 as score, in_stock
                         from _search_ranked($1, $2)`, [store, q])
const same = async (q) => assert.deepEqual(await fast(q), await reference(q), q)

test('the same products in the same order as scoring every product', async () => {
  for (const q of ['kurta', 'saree', 'कुर्ता', 'புடவை', 'kurtaa', 'laal saadi', 'shaadi ke liye', 'sangeet ke liye',
                   'red cotton kurta', 'kajal', 'काजल', 'ghar', 'ghar sajana', 'gift for mom', 'jhumka', 'silk saree',
                   'blue jeans', 'lehnga', 'cotton', 'phulkari dupatta', 'zxqv blorp', 'मै', 'nail polish']) {
    await same(q)
  }
  assert.ok((await fast('kurta')).length > 0)
  assert.ok((await fast('sangeet ke liye')).some((r) => r.score % 0.5 !== 0), 'synonym places count')
})

test('past 500 in stock, stock is checked only as far as needed; typo look-alikes only when exact matches run short', async () => {
  // 520 products with a made-up word in the title, 3 more whose title only looks like it.
  await sql(`
    insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status, created_at)
    select t.brand_id, t.category_id, case when g <= 520 then 'Zorbex Piece ' || g else 'Zorbexx Piece ' || g end,
           t.description, t.gender, t.occasions, t.hsn_code, t.gst_rate, 'live', now() - make_interval(mins => g)
    from generate_series(1, 523) g,
         (select p.* from products p join brands b on b.id = p.brand_id and b.status = 'approved'
          where p.status = 'live' order by p.id limit 1) t`)
  await sql(`
    insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
    select p.id, 'ZRB-' || row_number() over (), 'M', 'Black', '#000000', 200000, 150000, '88' || lpad((row_number() over ())::text, 11, '0'), 300
    from products p where p.title like 'Zorbex%'`)
  await sql(`insert into inventory (store_id, sku_id, on_hand, bin_code)
             select $1, k.id, 3, 'RZRB' from skus k join products p on p.id = k.product_id where p.title like 'Zorbex%'`, [store])

  const all = await fast('zorbex')
  assert.equal(all.length, 500)
  assert.ok(all.every((r) => r.in_stock && r.score === 3), 'the look-alikes are not needed: 500 exact matches in stock')
  await same('zorbex')

  // 30 out of stock: 490 exact in stock, then the in-stock look-alikes (1 point), then the out-of-stock exact ones.
  await sql(`update inventory v set on_hand = 0 from skus k join products p on p.id = k.product_id
             where v.sku_id = k.id and p.title in (select 'Zorbex Piece ' || g from generate_series(1, 30) g)`)
  const short = await fast('zorbex')
  assert.deepEqual(short.slice(490, 493).map((r) => [r.in_stock, r.score]), [[true, 1], [true, 1], [true, 1]])
  assert.equal(short[493].in_stock, false)
  await same('zorbex')
  await same('zorbex piece')
})

test('a search inside a category or brand page finds its matches even when 500 better ones are elsewhere', async () => {
  // The "cotton" on the Sarees page case: 510 newer in-stock kurtas from another brand with the word in the title
  // (3 points), and one older saree with it only in its tags (2 points).
  const [saree] = await sql(`select p.category_id, c.slug, p.brand_id from products p join categories c on c.id = p.category_id
                             join brands b on b.id = p.brand_id and b.status = 'approved'
                             where p.status = 'live' and p.title ilike '%saree%' order by p.id limit 1`)
  await sql(`
    insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status, created_at)
    select t.brand_id, t.category_id, 'Quillon Kurta ' || g, t.description, t.gender, t.occasions, t.hsn_code, t.gst_rate, 'live',
           now() - make_interval(mins => g)
    from generate_series(1, 510) g,
         (select p.* from products p join brands b on b.id = p.brand_id and b.status = 'approved'
          where p.status = 'live' and p.category_id <> $1 and p.brand_id <> $2 order by p.id limit 1) t`,
    [saree.category_id, saree.brand_id])
  const [{ id: inScope }] = await sql(`
    insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status, created_at)
    select $2, $1, 'Plain Handloom Saree', t.description, t.gender, t.occasions, t.hsn_code, t.gst_rate, 'live', now() - interval '30 days'
    from products t where t.category_id = $1 order by t.id limit 1 returning id`, [saree.category_id, saree.brand_id])
  await sql(`
    insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
    select p.id, 'QLN-' || row_number() over (), 'M', 'Blue', '#0000ff', 200000, 150000, '89' || lpad((row_number() over ())::text, 11, '0'), 300
    from products p where p.title like 'Quillon Kurta %' or p.id = $1`, [inScope])
  await sql(`insert into inventory (store_id, sku_id, on_hand, bin_code)
             select $1, k.id, 3, 'RQLN' from skus k where k.sku_code like 'QLN-%'`, [store])
  await sql(`insert into product_search_tags (product_id, tags) values ($1, '{"en": ["quillon"]}')
             on conflict (product_id) do update set tags = excluded.tags`, [inScope])

  assert.ok(!(await fast('quillon')).some((r) => r.id === inScope), 'across the catalogue, 500 better matches take every place')
  const s = await shopper()
  const ids = async (args) => (await s('search_products', { p_store: store, p_query: 'quillon', p_log: false, p_limit: 100, ...args }))
    .results.map((c) => c.id)
  assert.deepEqual(await ids({ p_category: saree.slug }), [inScope], 'the Sarees page')
  assert.deepEqual(await ids({ p_brand: saree.brand_id }), [inScope], 'the brand page')
  assert.deepEqual(await ids({ p_brands: [saree.brand_id] }), [inScope], 'the brand filter')
  assert.equal((await ids({})).length, 100, 'everywhere: the kurtas')
  assert.ok((await ids({ p_category: saree.slug, p_sort: 'price_low' })).includes(inScope), 'sorted too')
})

test('a word expands to at most 20 terms, the word itself first; odd dictionary terms stay data', async () => {
  await sql(`insert into search_dictionary (concept, kind, lang, term)
             select 'zz-test', 'item', 'hi', 'ज़्ज़' || g from generate_series(1, 30) g
             union all select 'zz-test', 'item', 'hi', 'zzqt'
             union all select 'zz-test', 'item', 'hi', '@f@ '' or true --'`)
  const [{ g }] = await sql(`select _search_group('zzqt') as g`)
  assert.equal(g.terms.length, 20)
  assert.equal(g.terms[0], 'zzqt')
  assert.deepEqual(await fast('zzqt'), [], 'a term that looks like SQL is just a word')
})

// Fake vectors: a lehenga and "baraat" point the same way, everything else its own way.
const fakeVector = (text) => {
  const v = new Array(1024).fill(0)
  for (const w of text.toLowerCase().split(/[^a-zऀ-௿]+/).filter(Boolean)) {
    if (['baraat', 'lehenga', 'bridal', 'sherwani'].includes(w)) v[0] += 5
    else v[10 + ([...w].reduce((h, c) => (h * 31 + c.charCodeAt(0)) >>> 0, 7) % 1000)] += 1
  }
  return v
}

test('meaning matches are kept for the next search, and cleared when anything they depend on changes', async () => {
  for (let i = 0; i < 20; i++) {
    const w = await service('search_embed_work', { p_model: 'fake', p_limit: 64 })
    if (!w.products.length) break
    await service('search_save_embeddings', { p_model: 'fake',
      p_products: w.products.map((p) => ({ product_id: p.product_id, text_hash: p.text_hash, embedding: fakeVector(p.text) })) })
  }
  await sql(`insert into query_embeddings (normalized_query, hits) values ('baraat ki raat', 1)`)
  await service('search_save_embeddings', { p_model: 'fake', p_queries: [{ query: 'baraat ki raat', embedding: fakeVector('baraat ki raat') }] })
  const kept = async () => (await sql(`select product_ids from search_vector_hits where normalized_query = 'baraat ki raat' and scope = '{}'`))[0]?.product_ids
  const s = await shopper()
  const find = async () => (await s('search_products', { p_store: store, p_query: 'baraat ki raat', p_log: false })).results.map((c) => c.id)

  assert.equal(await kept(), undefined)
  const first = await find()
  assert.ok(first.length > 0)
  assert.ok((await kept()).length > 0, 'kept after the first search')
  assert.deepEqual(await find(), first, 'the kept matches give the same answer')

  const clears = [
    `update product_embeddings set updated_at = now() where product_id = (select product_id from product_embeddings limit 1)`,
    `update products set status = status where id = (select id from products limit 1)`,
    `update brands set status = status where id = (select id from brands limit 1)`,
    `update app_config set value = value where key = 'search_vector_min_similarity'`,
    `select search_refresh_centroids()`,
    `update query_embeddings set model = model where normalized_query = 'baraat ki raat'`,
  ]
  for (const change of clears) {
    await find()
    assert.ok(await kept(), change)
    await sql(change)
    assert.equal(await kept(), undefined, `cleared by: ${change}`)
  }
  assert.deepEqual(await find(), first, 'worked out again, the same')

  // Inside the lehengas' category: only its meaning matches, kept apart from the whole catalogue's.
  const [{ slug }] = await sql(`select c.slug from products p join categories c on c.id = p.category_id where p.title = 'Mirror-work Lehenga Set'`)
  const inside = (await s('search_products', { p_store: store, p_query: 'baraat ki raat', p_category: slug, p_log: false })).results
  assert.ok(inside.length > 0 && inside.every((c) => c.category === slug), inside.map((c) => c.category).join(', '))
  assert.equal((await sql(`select count(*)::int as n from search_vector_hits where normalized_query = 'baraat ki raat'`))[0].n, 2)
  assert.deepEqual(await find(), first, 'the whole catalogue answer is unchanged')

  await sql(`update search_vector_hits set product_ids = '{}', sims = '{}', created_at = now() - interval '2 hours'`)
  assert.deepEqual(await find(), first, 'kept matches older than an hour are not used')
  assert.ok((await kept()).length > 0, 'and are replaced')

  const internal = [
    ['_search_ranked', { p_store: store, p_query: 'kurta' }],
    ['_search_hybrid', { p_store: store, p_query: 'kurta', p_qvec: null }],
    ['_search_near', { p_query: 'baraat ki raat', p_qvec: [1] }],
    ['_search_group_sql', { p_group: { gram: 'kurta', terms: ['kurta'], via: ['query'] } }],
    ['_search_group', { p_gram: 'kurta' }],
    ['_search_scope_sql', { p_scope: {} }],
    ['_search_words', { p: 'kurta' }],
    ['_search_doc_rows', { p_products: [first[0]] }],
    ['_search_docs_refresh', { p_products: [first[0]] }],
    ['_search_vector_hits_clear', {}],
    ['_search_vector_hits_phrase', {}],
  ]
  for (const [fn, args] of internal) {
    await assert.rejects(s(fn, args), (e) => e.status === 403, `${fn} is internal`)
  }
})
