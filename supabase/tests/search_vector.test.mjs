// Meaning search, learned from searches: a new phrase is keyword-only and queued; once the worker has embedded it
// (a fake bge-m3 here), the same phrase finds products close in meaning, with no word in common. Filters, stock,
// strong keyword matches and who may call what still hold.
import { test, after } from 'node:test'
import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import { createDb, rpc } from '../local/pglite.mjs'
import { run } from '../../search-worker/worker.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
let phone = 919811107000
const shopper = async () => as(await user(String(++phone))) // a fresh shopper each time: logging is 30 a minute each
const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const titles = (r) => r.results.map((c) => c.title)

// A fake bge-m3: words about weddings point one way, words about lighting up the home another, every other word its
// own direction. So "baraat" is close to a lehenga and "ghar roshan karna" to diyas, with no word in common.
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

const listen = (handler) => new Promise((ok) => {
  const server = createServer(async (req, res) => {
    let body = ''
    for await (const chunk of req) body += chunk
    const [status, json] = await handler(req, body ? JSON.parse(body) : {})
    res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(json))
  })
  server.listen(0, '127.0.0.1', () => ok(server))
})
const api = await listen(async (req, body) => {
  try {
    return [200, await rpc(db, { role: 'service_role' }, req.url.split('/').pop(), body)]
  } catch (e) {
    return [e.status ?? 400, { message: e.message }]
  }
})
let embedCalls = 0
let poison = null // texts containing this get a broken vector back
const ollama = await listen(async (req, body) => {
  if (req.url === '/api/embed') {
    embedCalls++
    return [200, { model: body.model, embeddings: body.input.map((t) => (poison && t.includes(poison) ? [1, 2, 3] : fakeVector(t))) }]
  }
  return [500, { error: 'no generate in this test' }]
})
after(() => { api.close(); ollama.close() })
const base = (s) => `http://127.0.0.1:${s.address().port}`
const cfg = { url: base(api), key: 'k', ollama: base(ollama), model: 'gemma3:4b', embedModel: 'bge-m3', pollMs: 10, backoffMs: 10 }
const work = async () => {
  await sql(`update search_tag_jobs set status = 'done' where status in ('pending', 'working')`) // tagging is not this test
  return run(cfg, { once: true, log: () => {} })
}

test('a new phrase is keyword-only and queued; once embedded it finds products close in meaning', async () => {
  const s = await shopper()
  const first = await s('search_products', { p_store: store, p_query: 'Baraat ki raat' })
  assert.deepEqual(first.results, [])
  const [ev] = await sql('select used_vector from search_events where id = $1', [first.event_id])
  assert.equal(ev.used_vector, false)
  await s('search_products', { p_store: store, p_query: 'baraat ki raat' })
  assert.deepEqual(await sql(`select 1 from query_embeddings where normalized_query = 'baraat ki raat'`), [],
    'one person searching it twice is not enough to queue a phrase')
  await (await shopper())('search_products', { p_store: store, p_query: 'baraat ki raat' })
  assert.deepEqual(await sql(`select hits, zero_hits, embedding from query_embeddings where normalized_query = 'baraat ki raat'`),
    [{ hits: 3, zero_hits: 3, embedding: null }], 'a second person queues it, with what was searched so far')

  await work()
  assert.ok(embedCalls > 0)
  const [{ n }] = await sql(`select count(*)::int as n from products p left join product_embeddings e on e.product_id = p.id
                             where p.status = 'live' and e.product_id is null`)
  assert.equal(n, 0, 'every live product embedded')
  const [{ len, norm }] = await sql(`select cardinality(embedding) as len, (select sqrt(sum(x * x)) from unnest(embedding) x) as norm
                                     from query_embeddings where normalized_query = 'baraat ki raat'`)
  assert.equal(len, 1024)
  assert.ok(Math.abs(norm - 1) < 1e-3, 'stored at length 1, so similarity is a dot product')

  const again = await s('search_products', { p_store: store, p_query: 'baraat ki raat' })
  assert.deepEqual(titles(again).slice(0, 2).sort(), ['Embroidered Bridal Lehenga', 'Mirror-work Lehenga Set'])
  assert.ok(!titles(again).includes('Brass Diya Pair'))
  assert.equal((await sql('select used_vector from search_events where id = $1', [again.event_id]))[0].used_vector, true)

  const tested = await admin('ops_search_test', { p_store: store, p_query: 'baraat ki raat' })
  assert.equal(tested.vector_cached, true)
  const reason = tested.results[0].reasons.find((r) => r.field === 'vector')
  assert.ok(reason && reason.similarity > 0.5 && reason.similarity <= 1)
  assert.ok(Math.abs(tested.results[0].similarity - reason.similarity) < 0.001)
})

test('another phrase with no shared word: "ghar roshan karna" finds diyas and lights', async () => {
  const s = await shopper()
  await (await shopper())('search_products', { p_store: store, p_query: 'ghar roshan karna' })
  const before = titles(await s('search_products', { p_store: store, p_query: 'ghar roshan karna' }))
  assert.deepEqual(before, [], 'no keyword matches ("ghar" is not a typo of "ghagra")')
  await work()
  const found = titles(await s('search_products', { p_store: store, p_query: 'ghar roshan karna' }))
  const top = found.slice(0, 4)
  assert.ok(top.includes('Brass Diya Pair') && top.includes('Hand-painted Clay Diyas (Set of 12)'), found.join(', '))
  assert.ok(!found.includes('Embroidered Bridal Lehenga'))
})

test('filters and stock still apply to meaning matches', async () => {
  const s = await shopper()
  const cheap = await s('search_products', { p_store: store, p_query: 'baraat ki raat', p_max_price: 600000 })
  assert.deepEqual(titles(cheap), ['Mirror-work Lehenga Set'], 'the bridal lehenga costs more')
  await sql(`update inventory v set on_hand = v.reserved from skus k join products p on p.id = k.product_id
             where v.sku_id = k.id and p.title = 'Mirror-work Lehenga Set' and v.store_id = $1`, [store])
  const r = await s('search_products', { p_store: store, p_query: 'baraat ki raat' })
  assert.equal(r.results[0].title, 'Embroidered Bridal Lehenga', 'in stock first')
  assert.equal(r.results.find((c) => c.title === 'Mirror-work Lehenga Set').in_stock, false)
})

test('strong keyword matches stay first; meaning only fills in after them', async () => {
  const s = await shopper()
  await s('search_products', { p_store: store, p_query: 'lehenga' })
  await (await shopper())('search_products', { p_store: store, p_query: 'lehenga' })
  await work()
  const r = titles(await s('search_products', { p_store: store, p_query: 'lehenga' }))
  assert.deepEqual(r.slice(0, 2).sort(), ['Embroidered Bridal Lehenga', 'Mirror-work Lehenga Set'])
  assert.ok(r.includes('Embroidered Cream Sherwani'), 'close in meaning, after the keyword matches')
  assert.ok(r.indexOf('Embroidered Cream Sherwani') > 1)

  await sql(`update app_config set value = 'false' where key = 'search_vector_enabled'`)
  assert.ok(!titles(await s('search_products', { p_store: store, p_query: 'lehenga' })).includes('Embroidered Cream Sherwani'),
    'switched off in app_config: keywords only')
  assert.deepEqual((await s('search_products', { p_store: store, p_query: 'baraat ki raat' })).results, [])
  await sql(`update app_config set value = 'true' where key = 'search_vector_enabled'`)
})

test('a product whose text changes is embedded again; Console counts what is embedded and waiting', async () => {
  await sql(`update products set title = 'Brass Diya Pair for Puja' where title = 'Brass Diya Pair'`)
  const w = await service('search_embed_work', { p_model: 'bge-m3' })
  assert.ok(w.products.some((p) => p.text.startsWith('Brass Diya Pair for Puja')))
  assert.ok(w.products.every((p) => /^[0-9a-f]{32}$/.test(p.text_hash)))
  assert.ok((await service('search_embed_work', { p_model: 'other-model' })).products.length >= 16, 'a new model redoes everything')

  for (let i = 0; i < 2; i++) await (await shopper())('search_products', { p_store: store, p_query: 'zzz unknown' })
  const o = await admin('ops_search_overview', { p_days: 1 })
  assert.equal(o.vectors.products_missing, 0, 'every live product has a vector (an old one counts until the worker redoes it)')
  assert.ok(o.vectors.products_embedded > 80)
  assert.ok(o.vectors.queries_embedded >= 3 && o.vectors.queries_pending >= 1)
  assert.ok(o.searches.used_vector >= 2)
})

test('the embedding functions take the service key only, and bad vectors are refused', async () => {
  const s = await shopper()
  for (const caller of [s, admin]) {
    await assert.rejects(caller('search_embed_work', { p_model: 'bge-m3' }), (e) => e.status === 403)
    await assert.rejects(caller('search_save_embeddings', { p_model: 'bge-m3' }), (e) => e.status === 403)
  }
  const [{ id }] = await sql(`select id from products where status = 'live' limit 1`)
  const save = (embedding, extra = {}) => service('search_save_embeddings',
    { p_model: 'bge-m3', p_products: [{ product_id: id, text_hash: 'x', embedding }], ...extra })
  const good = new Array(1024).fill(0.5)
  await fails(save(good.slice(1)), 'BAD_VECTOR')
  await fails(save([...good.slice(1), 'x']), 'BAD_VECTOR')
  await fails(save(new Array(1024).fill(0)), 'BAD_VECTOR')
  await fails(save([...good.slice(1), 1e300]), 'BAD_VECTOR')
  await fails(save(good, { p_model: ' ' }), 'BAD_MODEL')
  await fails(service('search_save_embeddings', { p_model: 'bge-m3', p_queries: Array.from({ length: 65 }, () => ({ query: 'q', embedding: good })) }),
    'BAD_BATCH')
  assert.deepEqual(await save(good), { products: 1, queries: 0 })
  assert.deepEqual(await service('search_save_embeddings', { p_model: 'bge-m3', p_queries: [{ query: 'never searched', embedding: good }] }),
    { products: 0, queries: 0 }, 'only phrases people searched')
})

test('on a big catalogue only the categories closest in meaning are compared, with the same answer', async () => {
  const s = await shopper()
  await assert.rejects(s('search_refresh_centroids', {}), (e) => e.status === 403)
  assert.ok((await service('search_refresh_centroids', {})) > 10)
  const find = async () => (await s('search_products', { p_store: store, p_query: 'baraat ki raat', p_log: false })).results.map((c) => c.title)
  const all = await find()
  await sql(`update app_config set value = '10' where key = 'search_vector_scan_limit'`) // "big" from 10 products
  const near = await find()
  assert.deepEqual(near.slice(0, 3), all.slice(0, 3))
  assert.ok(near.includes('Mirror-work Lehenga Set') && !near.includes('Brass Diya Pair for Puja'))
  await sql(`update app_config set value = '5000' where key = 'search_vector_scan_limit'`)
})

test('a product the model cannot embed is tried alone, recorded and skipped after three tries; the rest carry on', async () => {
  poison = 'Rangoli Colours Box'
  await sql(`update products set title = title || ' New' where title in ('Rangoli Colours Box', 'Marigold Door Toran')`)
  for (let i = 0; i < 3; i++) await work()
  const [f] = await sql(`select f.attempts, f.last_error from product_embed_failures f join products p on p.id = f.product_id
                         where p.title like 'Rangoli Colours Box%'`)
  assert.equal(f.attempts, 3)
  assert.match(f.last_error, /1024/)
  const [toran] = await sql(`select e.text_hash = md5(_search_embed_text(p.id)) as fresh from product_embeddings e
                             join products p on p.id = e.product_id where p.title = 'Marigold Door Toran New'`)
  assert.equal(toran.fresh, true, 'the other product in the batch was embedded')
  const w = await service('search_embed_work', { p_model: 'bge-m3' })
  assert.ok(!w.products.some((p) => p.text.startsWith('Rangoli')), 'skipped from now on')
  await assert.rejects((await shopper())('search_embed_failed', { p_kind: 'query', p_key: 'x', p_error: 'x' }), (e) => e.status === 403)
  poison = null
})

test('a phrase is only compared with product vectors from the same model', async () => {
  const s = await shopper()
  const find = async () => s('search_products', { p_store: store, p_query: 'baraat ki raat', p_log: false })
  assert.ok((await find()).results.length > 0)
  await sql(`update query_embeddings set model = 'another-model' where normalized_query = 'baraat ki raat'`)
  assert.deepEqual((await find()).results, [], 'no products from that model: keyword-only')
  await sql(`update query_embeddings set model = 'bge-m3' where normalized_query = 'baraat ki raat'`)
})
