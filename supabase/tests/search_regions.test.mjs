// Search runs against the store that delivers to the shopper; Console's search graphs by state, city and store; the
// intents shoppers type; and the kept search text staying current.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hinjewadi] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
let phone = 919811110000
const shopperAt = async (lat, lng) => {
  const s = as(await user(String(++phone)))
  if (lat != null) await s('save_address', { p: { lat, lng, flat: '1A' } })
  return s
}
const titles = (r) => r.results.map((c) => c.title)

test('stores know their state', async () => {
  assert.deepEqual((await sql(`select distinct _state_of(s) as state from stores s`)).map((r) => r.state), ['Maharashtra'],
    'from the city when central has not set one')
})

test('a Baner address gets Baner, a Hinjewadi address gets Hinjewadi, whatever store the app sent', async () => {
  await sql(`update inventory v set on_hand = v.reserved from skus k join products p on p.id = k.product_id
             where v.sku_id = k.id and p.title = 'Phulkari Dupatta' and v.store_id = $1`, [baner.id])
  const banerShopper = await shopperAt(18.562, 73.79)
  const hjwShopper = await shopperAt(18.589, 73.715)

  const atBaner = await banerShopper('search_products', { p_store: hinjewadi.id, p_query: 'phulkari' })
  assert.equal(atBaner.store.id, baner.id)
  assert.equal(atBaner.store.changed, true, 'the app sent the wrong store; the answer says which one was used')
  assert.equal(atBaner.store.serviceable, true)
  assert.deepEqual([atBaner.store.city, atBaner.store.state], ['Pune', 'Maharashtra'])
  assert.ok(atBaner.store.express_eta_min > 0 && atBaner.store.eta_min >= atBaner.store.express_eta_min)
  assert.equal(atBaner.results[0].in_stock, false, 'Baner stock')

  const atHjw = await hjwShopper('search_products', { p_store: baner.id, p_query: 'phulkari' })
  assert.deepEqual([atHjw.store.id, atHjw.store.changed], [hinjewadi.id, true])
  assert.equal(atHjw.results[0].in_stock, true, 'Hinjewadi stock')
  const ok = await hjwShopper('search_products', { p_store: hinjewadi.id, p_query: 'phulkari' })
  assert.equal(ok.store.changed, false)
  assert.equal((await hjwShopper('search_products', { p_store: null, p_query: '' })).store.id, hinjewadi.id,
    'no store sent: the one that delivers to the default address')
})

test('an address we do not deliver to, or no store at all, is handled', async () => {
  const far = await shopperAt(19.076, 72.877) // Mumbai
  const r = await far('search_products', { p_store: baner.id, p_query: 'kurta' })
  assert.deepEqual([r.store.id, r.store.serviceable, r.store.changed], [baner.id, false, false], 'browsing Baner, not delivered to')
  assert.ok(r.results.length > 0)
  await fails(far('search_products', { p_store: null, p_query: 'kurta' }), 'NOT_SERVICEABLE')
  await sql(`update stores set is_active = false where id = $1`, [hinjewadi.id])
  await fails(far('search_products', { p_store: hinjewadi.id, p_query: 'kurta' }), 'NOT_SERVICEABLE')
  await sql(`update stores set is_active = true where id = $1`, [hinjewadi.id])
  const fresh = await shopperAt()
  assert.equal((await fresh('search_products', { p_store: baner.id, p_query: 'kurta' })).store.serviceable, null, 'no address yet')
})

test('intents shoppers type find the right things', async () => {
  const s = await shopperAt(18.562, 73.79)
  const find = async (q) => titles(await s('search_products', { p_store: baner.id, p_query: q, p_log: false }))
  const cases = [
    ['sangeet ke liye', ['Mirror-work Lehenga Set', 'Printed Co-ord Set']],
    ['संगीत के लिए', ['Embroidered Bridal Lehenga']],
    ['mehendi ke liye', ['Natural Mehendi Cones (Pack of 6)', 'Palazzo Kurta Set']],
    ['haldi ke liye', ['Palazzo Kurta Set']],
    ['maa ke liye', ['Red Banarasi Silk Saree', 'Rose Attar Roll-on']],
    ['gift for mom', ['Phulkari Dupatta', 'Glass Bangles Set of 12']],
    ['அம்மாவுக்கு பரிசு', ['Paithani Silk Saree']],
    ['ghar ko sajana hai', ['Velvet Cushion Covers (Set of 2)', 'White Ceramic Flower Vase', 'Marigold Door Toran']],
    ['घर सजावट', ['Madhubani Wall Art Print']],
    ['puja ke liye', ['Brass Pooja Thali Set', 'Hand-painted Clay Diyas (Set of 12)']],
    ['पूजेसाठी', ['Rangoli Colours Box']],
    ['office ke liye', ['Classic White Shirt', 'Straight Cotton Kurta']],
    ['college ke liye', ['High-rise Straight Jeans', 'White Canvas Sneakers']],
    ['party wear', ['Black Bodycon Dress']],
    ['tyohar ke liye', ['Embroidered Juttis']],
  ]
  for (const [q, want] of cases) {
    const found = await find(q)
    for (const t of want) assert.ok(found.includes(t), `${q} finds ${t} (${found.slice(0, 8).join(', ')})`)
    assert.ok(!found.includes('Speckled Stoneware Mug') || q.includes('ghar'), `${q}: not everything`)
  }
  assert.ok((await find('ghar ko sajana hai')).every((t) => !/kurta|saree|lehenga/i.test(t)), 'decor only')
  assert.match((await find('sangeet ke liye'))[0], /lehenga/i, 'the first word in the synonym list leads')
})

test('the kept search text follows renames of products, brands and categories, and new tags', async () => {
  const s = await shopperAt(18.562, 73.79)
  const find = async (q) => titles(await s('search_products', { p_store: baner.id, p_query: q, p_log: false }))
  await sql(`update products set title = 'Ikat Cotton Dupatta' where title = 'Phulkari Dupatta'`)
  assert.ok((await find('ikat')).includes('Ikat Cotton Dupatta'))
  await sql(`update brands set name = 'Moonbeam Loom' where name = 'Monsoon Loom'`)
  assert.ok((await find('moonbeam')).includes('Handloom Cotton Saree'))
  await sql(`update categories set keywords = keywords || '{odhani}' where slug = 'women-kurtas-dupattas'`)
  assert.ok((await find('odhani')).includes('Ikat Cotton Dupatta'))
  const [{ id }] = await sql(`select id from products where title = 'Canvas Tote Bag'`)
  await admin('ops_set_product_tags', { p_product: id, p_tags: { en: ['laptop jhola'] } })
  assert.ok((await find('laptop jhola')).includes('Canvas Tote Bag'))
  await sql(`update products set status = 'draft' where id = $1`, [id])
  assert.ok(!(await find('laptop jhola')).includes('Canvas Tote Bag'), 'not live: not found')
})

test('Console graphs: searches over time for India, a state, a city or a store, and a table by place', async () => {
  const b = await shopperAt(18.562, 73.79)
  const h = await shopperAt(18.589, 73.715)
  for (const q of ['kurta', 'saree', 'zxqv']) await b('search_products', { p_store: baner.id, p_query: q })
  await h('search_products', { p_store: hinjewadi.id, p_query: 'diya' })

  const india = await admin('ops_search_timeseries', { p_days: 1, p_bucket: 'hour', p_scope: 'india' })
  assert.equal(india.length, 24, 'whole hours only, the current one last')
  assert.ok(Object.keys(india[0]).sort().join() === 'add_to_cart,clicks,p50_ms,p95_ms,searches,t,used_vector,zero_results')
  assert.match(india[0].t, /^\d{4}-\d\d-\d\dT\d\d:00:00\+05:30$/)
  const total = india.reduce((n, x) => n + x.searches, 0)
  assert.equal(total, (await admin('ops_search_overview', { p_days: 1 })).searches.total)
  assert.ok(india.reduce((n, x) => n + x.zero_results, 0) >= 1)

  const sum = async (args) => (await admin('ops_search_timeseries', { p_days: 7, ...args })).reduce((n, x) => n + x.searches, 0)
  assert.equal(await sum({ p_scope: 'state', p_value: 'Maharashtra' }), total)
  assert.equal(await sum({ p_scope: 'city', p_value: 'Pune' }), total)
  const [{ n: atHjw, uv }] = await sql(`select count(*)::int as n, count(distinct user_id)::int as uv from search_events where store_id = $1`,
    [hinjewadi.id])
  assert.equal(await sum({ p_scope: 'store', p_value: hinjewadi.id }), atHjw)
  assert.equal(await sum({ p_scope: 'state', p_value: 'Karnataka' }), 0)
  assert.equal((await admin('ops_search_timeseries', { p_days: 7 })).length, 7, 'days by default, today last')
  await fails(admin('ops_search_timeseries', { p_bucket: 'week' }), 'BAD_BUCKET')
  await fails(admin('ops_search_timeseries', { p_scope: 'state' }), 'BAD_SCOPE')
  await fails(admin('ops_search_timeseries', { p_days: 2 }), 'BAD_PERIOD')

  const byStore = await admin('ops_search_breakdown', { p_days: 7, p_level: 'store' })
  assert.deepEqual(byStore.map((x) => x.label).sort(), ['Vestra Baner', 'Vestra Hinjewadi'])
  const hjw = byStore.find((x) => x.key === hinjewadi.id)
  assert.deepEqual([hjw.searches, hjw.unique_visitors], [atHjw, uv])
  assert.ok(['zero_rate', 'ctr', 'p50_ms', 'p95_ms'].every((k) => k in hjw))
  assert.deepEqual((await admin('ops_search_breakdown', { p_level: 'state' })).map((x) => x.key), ['Maharashtra'])
  await fails(admin('ops_search_breakdown', { p_level: 'planet' }), 'BAD_LEVEL')

  assert.equal((await admin('ops_search_overview', { p_days: 7, p_store: hinjewadi.id })).searches.total, atHjw)
  assert.equal((await admin('ops_search_overview', { p_days: 7, p_state: 'Karnataka' })).searches.total, 0)
  assert.equal((await admin('ops_search_overview', { p_days: 7, p_state: 'Maharashtra' })).searches.total, total)

  for (const [fn, args] of [['ops_search_timeseries', {}], ['ops_search_breakdown', {}]]) await fails(b(fn, args), 'NOT_ALLOWED')
})

test('stores keep their state in step with their city, unless central set it', async () => {
  assert.deepEqual((await sql(`select distinct state from stores`)).map((r) => r.state), ['Maharashtra'])
  await sql(`update stores set city = 'Bengaluru' where id = $1`, [hinjewadi.id])
  assert.equal((await sql(`select state from stores where id = $1`, [hinjewadi.id]))[0].state, 'Karnataka')
  await sql(`update stores set state = 'Goa' where id = $1`, [hinjewadi.id])
  await sql(`update stores set city = 'Pune' where id = $1`, [hinjewadi.id])
  assert.equal((await sql(`select state from stores where id = $1`, [hinjewadi.id]))[0].state, 'Goa', 'set by central: kept')
  await sql(`update stores set city = null, state = null where id = $1`, [hinjewadi.id])
  assert.equal((await sql(`select state from stores where id = $1`, [hinjewadi.id]))[0].state, 'Maharashtra', 'from the code again')
})

test('search calls are rate-limited per person, with a clear error', async () => {
  await sql(`update app_config set value = '5' where key = 'search_rate_per_minute'`)
  const s = await shopperAt(18.562, 73.79)
  for (let i = 0; i < 5; i++) await s('search_products', { p_store: baner.id, p_query: 'kurta', p_log: false })
  await fails(s('search_products', { p_store: baner.id, p_query: 'kurta', p_log: false }), 'RATE_LIMITED')
  await fails(s('search_products', { p_store: baner.id, p_query: 'saree' }), 'RATE_LIMITED')
  const other = await shopperAt(18.562, 73.79)
  assert.ok((await other('search_products', { p_store: baner.id, p_query: 'kurta' })).results.length > 0, 'others are not affected')
  await sql(`update app_config set value = '120' where key = 'search_rate_per_minute'`)
})

test('phrases are queued for meaning search only after two people, up to a cap, and old rare ones are purged', async () => {
  const phrase = async (q) => (await sql(`select hits from query_embeddings where normalized_query = $1`, [q]))[0]
  const a = await shopperAt(18.562, 73.79)
  const b = await shopperAt(18.562, 73.79)
  await a('search_products', { p_store: baner.id, p_query: 'velvet saree glow' })
  await a('search_products', { p_store: baner.id, p_query: 'velvet saree glow' })
  assert.equal(await phrase('velvet saree glow'), undefined)
  await b('search_products', { p_store: baner.id, p_query: 'velvet saree glow' })
  assert.equal((await phrase('velvet saree glow')).hits, 3)

  await sql(`update app_config set value = '0' where key = 'search_phrase_queue_max'`)
  await a('search_products', { p_store: baner.id, p_query: 'quilted potli' })
  await b('search_products', { p_store: baner.id, p_query: 'quilted potli' })
  assert.equal(await phrase('quilted potli'), undefined, 'the queue is full')
  await sql(`update app_config set value = '5000' where key = 'search_phrase_queue_max'`)

  await sql(`insert into query_embeddings (normalized_query, hits, last_searched_at) values ('old rare', 1, now() - interval '100 days')`)
  const r = await rpc(db, { role: 'service_role' }, 'search_purge', {})
  assert.ok(r.phrases >= 1)
  assert.equal(await phrase('old rare'), undefined)
})

test('removing a product\'s SKUs updates what search sees', async () => {
  const [{ id }] = await sql(`select id from products where title = 'Handloom Cotton Saree'`)
  await sql(`insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
             values ($1, 'TEST-SAFFRON', 'Free', 'Saffron', '#F4A300', 219900, 149900, '8999999999999', 550)`, [id])
  assert.match((await sql(`select cat from search_docs where product_id = $1`, [id]))[0].cat, / saffron /)
  await sql(`delete from skus where sku_code = 'TEST-SAFFRON'`)
  assert.doesNotMatch((await sql(`select cat from search_docs where product_id = $1`, [id]))[0].cat, / saffron /)
})
