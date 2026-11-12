// Multilingual search: English, Hindi, Hinglish, Marathi and Tamil words, typos, ops' synonyms, the search log,
// the tagging queue and who may call what.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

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
const shopperId = await user('919811106001')
const shopper = as(shopperId)
const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const searchFull = (q, extra = {}) => shopper('search_products', { p_store: store, p_query: q, ...extra })
const search = async (q, extra) => (await searchFull(q, extra)).results
const titles = (cards) => cards.map((c) => c.title)
const productId = async (title) => (await sql('select id from products where title = $1', [title]))[0].id

test('kurta in English, Hindi, Tamil or with a typo finds kurtas, the word in the title first', async () => {
  for (const q of ['kurta', 'कुर्ता', 'kurtaa', 'குர்தா']) {
    const found = await search(q)
    assert.ok(titles(found).includes('Straight Cotton Kurta'), `${q} finds the kurta`)
    assert.ok(titles(found).includes('Red Embroidered Kurta Set'), q)
    assert.match(found[0].title, /kurt/i, `${q}: a title match comes first`)
    assert.ok(found.every((c) => c.category.includes('kurta')), `${q}: only kurtas (${titles(found)})`)
  }
})

test('"laal saadi" finds red sarees, not every red thing and not every saree', async () => {
  const found = await search('laal saadi')
  assert.deepEqual(titles(found), ['Red Banarasi Silk Saree'])
  assert.ok(titles(await search('saadi')).includes('Handloom Cotton Saree'))
  assert.ok(titles(await search('साड़ी')).includes('Paithani Silk Saree'), 'Hindi with the nukta')
  assert.ok(titles(await search('புடவை')).includes('Paithani Silk Saree'), 'Tamil')
})

test('diya, दिवा and पणती find diyas first', async () => {
  for (const q of ['diya', 'दिवा', 'पणती', 'diyas']) {
    const found = titles(await search(q))
    assert.deepEqual(found.slice(0, 2).sort(), ['Brass Diya Pair', 'Hand-painted Clay Diyas (Set of 12)'], q)
    assert.ok(!found.some((t) => /kurta/i.test(t)), q)
  }
})

test('cards are browse cards; filters, sorting and pages work like browse', async () => {
  const [card] = await search('saree')
  const [browsed] = await shopper('browse', { p_store: store, p_ids: [card.id] })
  assert.deepEqual(Object.keys(card).sort(), Object.keys(browsed).sort())
  const cheap = await search('saree', { p_max_price: 300000 })
  assert.ok(cheap.length > 0 && cheap.every((c) => c.price <= 300000))
  const sorted = await search('saree', { p_sort: 'price_low' })
  assert.deepEqual(sorted.map((c) => c.price), sorted.map((c) => c.price).sort((a, b) => a - b))
  const all = await search('saree')
  assert.deepEqual(titles(await search('saree', { p_limit: 2, p_offset: 2 })), titles(all).slice(2, 4))
})

test('every search is logged; one that finds nothing shows in Console', async () => {
  const before = (await sql('select count(*)::int as n from search_events'))[0].n
  assert.deepEqual(await search('  Zxqv Blorp!  '), [])
  await search('zxqv blorp')
  await search('kurta', { p_offset: 20 }) // a second page isn't a new search
  const rows = await sql('select * from search_events order by created_at desc limit 2')
  assert.equal(rows.length, 2)
  assert.equal((await sql('select count(*)::int as n from search_events'))[0].n, before + 2)
  assert.equal(rows[0].normalized, 'zxqv blorp')
  assert.equal(rows[1].query, 'Zxqv Blorp!')
  assert.equal(rows[0].results, 0)
  assert.equal(rows[0].user_id, shopperId)
  assert.equal(rows[0].store_id, store)

  const overview = await admin('ops_search_overview', {})
  assert.deepEqual(overview.zero_queries.find((z) => z.query === 'zxqv blorp')?.count, 2)
  assert.ok(overview.searches.total >= 2 && overview.searches.zero_results >= 2)
  assert.ok(overview.searches.zero_rate > 0 && overview.searches.zero_rate <= 1)
  assert.ok(overview.top_queries.some((t) => t.query === 'zxqv blorp' && t.results === 0))
  assert.ok(overview.products.live > 80 && overview.products.untagged < overview.products.live)
  assert.ok(overview.queue.pending > 0, 'seed products wait for the AI')
})

test('a synonym added by ops changes what search finds; deleting it changes it back', async () => {
  assert.deepEqual(await search('garba'), [])
  const list = await admin('ops_save_synonym', { p_term: ' Garba ', p_expands_to: ['Lehenga', 'lehenga', 'garba', ''] })
  assert.deepEqual(list.find((s) => s.term === 'garba').expands_to, ['lehenga'])
  assert.ok(titles(await search('garba')).includes('Embroidered Bridal Lehenga'))
  const tested = await admin('ops_search_test', { p_store: store, p_query: 'garba' })
  assert.deepEqual(tested.groups[0].terms.slice(0, 2), ['garba', 'lehenga'])
  assert.equal(tested.results[0].reasons[0].via, 'synonym')
  await fails(admin('ops_save_synonym', { p_term: 'x', p_expands_to: [] }), 'BAD_SYNONYM')
  await fails(admin('ops_save_synonym', { p_term: 'x', p_expands_to: ['y'.repeat(61)] }), 'BAD_SYNONYM')
  assert.ok(!(await admin('ops_delete_synonym', { p_term: 'GARBA' })).some((x) => x.term === 'garba'))
  assert.deepEqual(await search('garba'), [])
})

test('Console search test explains each match: field, language and how the word got there', async () => {
  const tested = await admin('ops_search_test', { p_store: store, p_query: 'குர்தா' })
  assert.equal(tested.normalized, 'குர்தா')
  assert.ok(tested.groups[0].terms.includes('kurta'))
  assert.ok(tested.total >= 3)
  const first = tested.results[0]
  assert.ok('best' in first && 'matched' in first && 'score' in first, 'browse card plus why')
  assert.deepEqual([first.reasons[0].field, first.reasons[0].via], ['title', 'dictionary'])

  const mug = await productId('Speckled Stoneware Mug')
  await admin('ops_set_product_tags', { p_product: mug, p_tags: { ta: ['காபி குவளை'], en: ['coffee mug'] } })
  const byTag = await admin('ops_search_test', { p_store: store, p_query: 'குவளை' })
  assert.equal(byTag.results[0].id, mug)
  assert.deepEqual([byTag.results[0].reasons[0].field, byTag.results[0].reasons[0].lang], ['tag', 'ta'])
  assert.equal((await sql('select count(*)::int as n from search_events where normalized = $1', ['குவளை']))[0].n, 0,
    'tests from Console are not logged')
})

test('suggestions understand other scripts and Hinglish', async () => {
  const labels = async (q) => (await shopper('search_suggest', { p_query: q })).map((s) => s.label)
  assert.ok((await labels('कुर्')).some((l) => /kurta/i.test(l)), 'while still typing')
  assert.ok((await labels('saadi')).some((l) => /saree/i.test(l)))
  assert.ok((await labels('banaras')).includes('Red Banarasi Silk Saree'), 'the old suggestions still work')
})

test('a new or changed product is queued once, and gets dictionary tags straight away', async () => {
  const kurta = await productId('Straight Cotton Kurta')
  await sql(`update search_tag_jobs set status = 'done' where product_id = $1`, [kurta])
  await sql(`update products set title = 'Straight Cotton Kurta' where id = $1`, [kurta]) // no change: no job
  assert.equal((await sql(`select count(*)::int as n from search_tag_jobs where product_id = $1 and status = 'pending'`, [kurta]))[0].n, 0)
  await sql(`update products set description = description || ' Now longer.' where id = $1`, [kurta])
  await sql(`update products set occasions = '{work}' where id = $1`, [kurta])
  await sql(`update skus set colour = 'Rose' where product_id = $1 and colour = 'Pink'`, [kurta])
  const jobs = await sql(`select reason from search_tag_jobs where product_id = $1 and status = 'pending'`, [kurta])
  assert.deepEqual(jobs, [{ reason: 'changed' }], 'one pending job however many changes')

  const [made] = await sql(`insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status)
    select brand_id, category_id, 'Lehriya Lehenga', 'Tie-dye lehenga', gender, '{wedding}', hsn_code, gst_rate, 'live'
    from products where title = 'Embroidered Bridal Lehenga' returning id`)
  const [job] = await sql('select reason, status from search_tag_jobs where product_id = $1', [made.id])
  assert.deepEqual(job, { reason: 'new', status: 'pending' })
  const [tags] = await sql('select source, tags from product_search_tags where product_id = $1', [made.id])
  assert.equal(tags.source, 'dictionary')
  assert.ok(tags.tags.hi.includes('लहंगा') && tags.tags.ta.includes('திருமணம்'))
})

test('the worker functions take the service key only', async () => {
  for (const caller of [shopper, admin]) {
    await assert.rejects(caller('search_claim_tag_jobs', { p_limit: 1 }), (e) => e.status === 403)
    await assert.rejects(caller('search_save_tags', { p_product: await productId('Velvet Bindi Pack'), p_tags: {} }),
      (e) => e.status === 403)
    await assert.rejects(caller('search_fail_tag_job', { p_job: '00000000-0000-0000-0000-000000000000', p_error: 'x' }),
      (e) => e.status === 403)
  }
})

test('the worker claims jobs with product facts, saves checked tags and gives up after three failures', async () => {
  const jobs = await service('search_claim_tag_jobs', { p_limit: 3 })
  assert.equal(jobs.length, 3)
  for (const k of ['job_id', 'product_id', 'title', 'description', 'brand', 'category', 'colours', 'occasions']) assert.ok(k in jobs[0], k)
  const again = await service('search_claim_tag_jobs', { p_limit: 50 })
  assert.ok(!again.some((j) => jobs.some((x) => x.job_id === j.job_id)), 'claimed jobs are not handed out twice')
  await sql(`update search_tag_jobs set status = 'pending' where id = any ($1::uuid[])`, [again.map((j) => j.job_id)])

  const [a, b] = jobs
  await fails(service('search_save_tags', { p_product: a.product_id, p_tags: { fr: ['robe'] } }), 'BAD_LANGUAGE')
  await fails(service('search_save_tags', { p_product: a.product_id, p_tags: { en: ['x'.repeat(41)] } }), 'BAD_TAG')
  await fails(service('search_save_tags', { p_product: a.product_id, p_tags: { en: Array.from({ length: 26 }, (_, i) => `t${i}`) } }),
    'TOO_MANY_TAGS')
  await fails(service('search_save_tags', { p_product: a.product_id, p_tags: ['x'] }), 'BAD_TAGS')
  await fails(service('search_save_tags', { p_product: a.product_id, p_tags: {}, p_source: 'manual' }), 'BAD_SOURCE')

  const saved = await service('search_save_tags', { p_product: a.product_id,
    p_tags: { en: ['  Festive  WEAR!! 🎉', '中文', '<b>x</b>'], hi: ['त्योहार 🙂'], ta: ['பண்டிகை'] } })
  assert.equal(saved.source, 'ai')
  assert.deepEqual(saved.tags.en.slice(0, 2), ['festive wear', 'b x b'], 'junk stripped, AI tags first')
  assert.equal(saved.tags.hi[0], 'त्योहार')
  assert.ok(!JSON.stringify(saved.tags).includes('中'))
  assert.equal((await sql('select status from search_tag_jobs where id = $1', [a.job_id]))[0].status, 'done')

  const paithani = await productId('Paithani Silk Saree')
  const mixed = await service('search_save_tags', { p_product: paithani,
    p_tags: { ta: ['பட்டு புடவை', 'பாரம்பரிய சட்டை'], en: ['silk saree', 'silk shirt'] } })
  assert.deepEqual([mixed.tags.ta[0], mixed.tags.en[0]], ['பட்டு புடவை', 'silk saree'])
  assert.ok(!JSON.stringify(mixed.tags).includes('சட்டை') && !mixed.tags.en.includes('silk shirt'),
    'item words that are not this product (a shirt on a saree) are dropped')
  assert.deepEqual(mixed.tags.ta, ['பட்டு புடவை', 'பாரம்பரிய'], 'the rest of the tag stays')
  const lehenga = await productId('Embroidered Bridal Lehenga')
  const compound = await service('search_save_tags', { p_product: lehenga,
    p_tags: { en: ['lehenga choli dupatta', 'bridal lehenga with blouse', 'dupatta', 'silk shirt'] } })
  assert.deepEqual(compound.tags.en, ['lehenga choli dupatta', 'bridal lehenga with blouse', 'silk'],
    'a tag naming the product itself keeps every word; a lone other item goes')

  const fallback = await service('search_save_tags', { p_product: b.product_id, p_tags: null, p_source: 'dictionary' })
  assert.equal(fallback.source, 'dictionary')

  const c = jobs[2]
  await sql(`update search_tag_jobs set status = 'done' where status = 'pending'`) // only c comes back below
  const first = await service('search_fail_tag_job', { p_job: c.job_id, p_error: 'Ollama timed out' })
  assert.deepEqual([first.status, first.attempts], ['pending', 1])
  assert.ok(new Date(first.retry_at) > new Date(), 'tried again in a few minutes, not straight away')
  assert.ok(!(await service('search_claim_tag_jobs', { p_limit: 50 })).some((j) => j.job_id === c.job_id))
  for (const n of [2, 3]) {
    await sql(`update search_tag_jobs set retry_at = null where id = $1`, [c.job_id])
    const [again2] = (await service('search_claim_tag_jobs', { p_limit: 50 })).filter((j) => j.job_id === c.job_id)
    assert.ok(again2, 'back in the queue')
    const r = await service('search_fail_tag_job', { p_job: c.job_id, p_error: 'Ollama timed out' })
    assert.equal(r.attempts, n)
  }
  const [failed] = await sql('select status, last_error from search_tag_jobs where id = $1', [c.job_id])
  assert.deepEqual(failed, { status: 'failed', last_error: 'Ollama timed out' })
  const late = await service('search_fail_tag_job', { p_job: c.job_id, p_error: 'x' })
  assert.deepEqual([late.status, late.attempts], ['failed', 3], 'a late report on a finished job is not an error')
  await fails(service('search_fail_tag_job', { p_job: '00000000-0000-0000-0000-000000000000', p_error: 'x' }), 'NOT_FOUND')
})

test('Console search functions refuse anyone but ops', async () => {
  const p = await productId('Velvet Bindi Pack')
  const calls = {
    ops_search_overview: {}, ops_search_test: { p_store: store, p_query: 'kurta' }, ops_product_tags: {},
    ops_set_product_tags: { p_product: p, p_tags: {} }, ops_retag: {}, ops_synonyms: {},
    ops_save_synonym: { p_term: 'a', p_expands_to: ['b'] }, ops_delete_synonym: { p_term: 'a' },
    ops_search_log: {}, ops_tag_review_queue: {}, ops_approve_tags: { p_product: p }, ops_reject_tags: { p_product: p },
    ops_quick_tags: { p_title: 'kurta' }, ops_request_ai_tags: { p_product: p },
  }
  const manager = as(await user('919000000002'))
  for (const caller of [shopper, manager]) {
    for (const [fn, args] of Object.entries(calls)) await fails(caller(fn, args), 'NOT_ALLOWED')
  }
})

test('tags set by hand stay put; a retag of everything skips them, a retag of one product does not', async () => {
  const bindi = await productId('Velvet Bindi Pack')
  await fails(admin('ops_set_product_tags', { p_product: bindi, p_tags: { de: ['x'] } }), 'BAD_LANGUAGE')
  const set = await admin('ops_set_product_tags', { p_product: bindi, p_tags: { hi: ['बिंदी', 'टीका'], en: ['bindi'] } })
  assert.equal(set.source, 'manual')
  assert.equal((await sql(`select count(*)::int as n from search_tag_jobs where product_id = $1 and status = 'pending'`, [bindi]))[0].n, 0,
    'its queued job is cancelled')
  assert.equal((await search('टीका'))[0].title, 'Velvet Bindi Pack')
  const listed = (await admin('ops_product_tags', { p_query: 'टीका' }))
  assert.deepEqual(listed.map((x) => [x.title, x.source]), [['Velvet Bindi Pack', 'manual']])
  assert.ok(['tags', 'job', 'image', 'brand', 'category', 'updated_at'].every((k) => k in listed[0]))
  assert.deepEqual((await service('search_save_tags', { p_product: bindi, p_tags: { en: ['ai tag'] } })).saved, false,
    'a late AI answer does not overwrite it')
  await sql(`update products set title = 'Velvet Bindi Pack ' where id = $1`, [bindi])
  assert.equal((await sql(`select count(*)::int as n from search_tag_jobs where product_id = $1 and status = 'pending'`, [bindi]))[0].n, 0,
    'edits do not queue hand-tagged products')

  await sql(`update search_tag_jobs set status = 'done' where status in ('pending', 'working')`)
  const all = await admin('ops_retag', {})
  const [{ live }] = await sql(`select count(*)::int as live from products where status = 'live'`)
  const [{ manual }] = await sql(`select count(*)::int as manual from product_search_tags where source = 'manual'`)
  assert.equal(manual, 2, 'the bindi and the mug from the Console test')
  assert.equal(all.queued, live - manual)
  assert.equal(all.pending, live - manual)
  assert.equal((await sql(`select count(*)::int as n from search_tag_jobs where status = 'pending' and reason = 'retag'`))[0].n, live - manual)
  assert.deepEqual(await admin('ops_retag', {}), { queued: 0, pending: live - manual }, 'no duplicates')
  assert.deepEqual(await admin('ops_retag', { p_product: bindi }), { queued: 1, pending: live - manual + 1 })
  await fails(admin('ops_retag', { p_product: '00000000-0000-0000-0000-000000000000' }), 'NOT_FOUND')
})

test('search returns an event id; clicks and add-to-bags on it feed Console', async () => {
  const { event_id: event, results } = await searchFull('banarasi saree', { p_from_suggestion: true })
  assert.ok(event && results.length > 0)
  assert.equal((await searchFull('banarasi saree', { p_offset: 40 })).event_id, null, 'later pages keep page one\'s id')
  const [row] = await sql('select * from search_events where id = $1', [event])
  assert.equal(row.from_suggestion, true)
  assert.ok(row.latency_ms >= 0)
  const saree = results[0].id
  await shopper('track_search_action', { p_event: event, p_action: 'click', p_product: saree })
  await shopper('track_search_action', { p_event: event, p_action: 'click', p_product: saree }) // counted once
  await shopper('track_search_action', { p_event: event, p_action: 'add_to_cart', p_product: saree })
  await fails(shopper('track_search_action', { p_event: event, p_action: 'buy', p_product: saree }), 'BAD_ACTION')
  const other = as(await user('919811106002'))
  await fails(other('track_search_action', { p_event: event, p_action: 'click', p_product: saree }), 'NOT_FOUND')

  // Everything at Baner out of stock: the search is marked out-of-stock-only.
  await sql(`update inventory v set on_hand = v.reserved from skus s join products p on p.id = s.product_id
             where v.sku_id = s.id and p.title = 'Kundan Choker Necklace' and v.store_id = $1`, [store])
  const oos = await searchFull('kundan')
  assert.equal((await sql('select out_of_stock_only from search_events where id = $1', [oos.event_id]))[0].out_of_stock_only, true)

  const o = await admin('ops_search_overview', { p_days: 1 })
  assert.equal(o.days, 1)
  assert.ok(o.searches.clicked >= 1 && o.searches.add_to_cart >= 1 && o.searches.click_through_rate > 0)
  assert.ok(o.searches.unique_visitors >= 1 && o.searches.from_suggestions >= 1 && o.searches.out_of_stock_only >= 1)
  assert.ok(o.searches.latency_p95_ms >= o.searches.latency_p50_ms)
  assert.deepEqual(o.by_city.map((c) => c.city), ['Pune'])
  assert.deepEqual(o.top_clicked[0], { product_id: saree, title: results[0].title, clicks: 1, add_to_cart: 1 })
  assert.equal((await admin('ops_search_overview', { p_days: 7, p_city: 'Mumbai' })).searches.total, 0)
  await fails(admin('ops_search_overview', { p_days: 3 }), 'BAD_PERIOD')

  const log = await admin('ops_search_log', { p_query_filter: 'banarasi' })
  assert.deepEqual([log[0].query, log[0].clicks, log[0].add_to_cart, log[0].city, log[0].from_suggestion],
    ['banarasi saree', 1, 1, 'Pune', true])
  assert.ok('latency_ms' in log[0] && 'results' in log[0])
})

test('AI tags wait for review: search ignores them until ops approve; rejecting throws them away', async () => {
  const [jutti, sherwani] = [await productId('Embroidered Juttis'), await productId('Embroidered Cream Sherwani')]
  for (const p of [jutti, sherwani]) await sql(`insert into search_tag_jobs (product_id, reason, status) values ($1, 'retag', 'working')`, [p])
  const saved = await service('search_save_tags', { p_product: jutti, p_tags: { en: ['zardozi slip-ons'], hi: ['कढ़ाई जूती'] } })
  assert.deepEqual([saved.source, saved.status], ['ai', 'needs_review'])
  await service('search_save_tags', { p_product: sherwani, p_tags: { en: ['dulha outfit'] } })
  assert.deepEqual(await search('zardozi slip-ons'), [], 'not searchable before review')

  const queue = await admin('ops_tag_review_queue', {})
  const item = queue.find((q) => q.id === jutti)
  assert.deepEqual(item.suggested, { en: ['zardozi slip-ons'], hi: ['कढ़ाई जूती'] })
  assert.ok(item.tags.hi.includes('जूती'), 'what search uses now: the dictionary tags')
  assert.ok((await admin('ops_search_overview', {})).tags.needs_review >= 2)

  const approved = await admin('ops_approve_tags', { p_product: jutti })
  assert.equal(approved.source, 'ai')
  assert.ok(approved.tags.en.includes('zardozi slip-ons') && approved.tags.hi.includes('जूती'), 'AI and dictionary together')
  assert.equal((await search('zardozi slip-ons'))[0].id, jutti)
  await fails(admin('ops_approve_tags', { p_product: jutti }), 'NOTHING_TO_REVIEW')
  assert.equal((await admin('ops_approve_tags', { p_product: jutti, p_tags: { en: ['punjabi jutti'] } })).source, 'manual')

  await admin('ops_reject_tags', { p_product: sherwani })
  const [row] = await sql('select review_status, pending_tags, source from product_search_tags where product_id = $1', [sherwani])
  assert.deepEqual(row, { review_status: 'rejected', pending_tags: null, source: 'dictionary' })
  assert.deepEqual(await search('dulha outfit'), [])
  await fails(admin('ops_reject_tags', { p_product: sherwani }), 'NOTHING_TO_REVIEW')
})

test('the add-product form: the brand from the name, quick tags from the dictionary, AI on request first in line', async () => {
  const quick = await admin('ops_quick_tags', { p_title: 'Zari Lane red banarasi saree', p_category_slug: 'women-sarees-silk' })
  assert.equal(quick.brand_guess.name, 'Zari Lane')
  assert.ok(quick.tags.hi.includes('साड़ी') && quick.tags.ta.includes('சிவப்பு') && quick.tags.mr.includes('लाल'))
  assert.equal((await admin('ops_quick_tags', { p_title: 'Cotton tote' })).brand_guess, null)
  assert.deepEqual((await admin('ops_quick_tags', { p_title: '' })).tags, {})

  await sql(`update search_tag_jobs set status = 'done' where status in ('pending', 'working')`)
  await admin('ops_retag', {})
  const mug = await productId('Speckled Stoneware Mug')
  const asked = await admin('ops_request_ai_tags', { p_product: mug })
  assert.deepEqual([asked.status, asked.priority], ['pending', 1])
  const [first] = await service('search_claim_tag_jobs', { p_limit: 1 })
  assert.equal(first.product_id, mug, 'jumps the nightly batch')
  await fails(admin('ops_request_ai_tags', { p_product: '00000000-0000-0000-0000-000000000000' }), 'NOT_FOUND')
})

test('intent chips: what shows under the search box, and what tapping one finds', async () => {
  const chips = await shopper('search_intents', {})
  assert.equal(chips.length, 8)
  assert.deepEqual(chips[0], { label: 'Shaadi ke liye', query: 'shaadi ke liye', script: 'latin' })
  assert.deepEqual([...new Set(chips.map((c) => c.script))].sort(), ['devanagari', 'latin', 'tamil'])
  const shaadi = titles(await search('shaadi ke liye'))
  assert.ok(shaadi.includes('Embroidered Bridal Lehenga') && shaadi.includes('Embroidered Cream Sherwani'))
  assert.ok(!shaadi.includes('Speckled Stoneware Mug'))
  const diwali = titles(await search('दिवाळी सजावट'))
  assert.ok(diwali.includes('Marigold Door Toran') && diwali.includes('Rangoli Colours Box') && diwali.includes('Brass Diya Pair'))
  assert.ok(titles(await search('मेकअप')).includes('Creamy Matte Lipstick'))
  assert.ok(titles(await search('mujhe office wear chahiye')).includes('Classic White Shirt'), 'filler words around an intent')

  await admin('ops_save_synonym', { p_term: 'Navratri', p_expands_to: ['lehenga', 'jhumka'], p_intent_label: 'Navratri', p_sort: 0 })
  assert.equal((await shopper('search_intents', {}))[0].label, 'Navratri')
  await fails(admin('ops_save_synonym', { p_term: 'x', p_expands_to: ['y'], p_intent_label: 'z'.repeat(31) }), 'BAD_SYNONYM')
  await admin('ops_delete_synonym', { p_term: 'navratri' })
})

test('filler words are ignored; an empty query of fillers finds nothing', async () => {
  assert.deepEqual(titles(await search('red saree with')), titles(await search('red saree')))
  assert.deepEqual(titles(await search('saree ke liye')), titles(await search('saree')))
  assert.deepEqual(titles(await search('कुर्ता के लिए')), titles(await search('कुर्ता')))
  assert.deepEqual(await search('for the'), [])
})

test('logging: filter reloads are not logged, results are what was shown, and 30 a minute per person at most', async () => {
  const n = async () => (await sql('select count(*)::int as n from search_events'))[0].n
  const before = await n()
  const reload = await searchFull('saree', { p_max_price: 150000, p_log: false })
  assert.equal(reload.event_id, null)
  assert.equal(await n(), before)
  const fresh = as(await user('919811106004')) // the shopper above is past this minute's logging limit already
  const shown = await fresh('search_products', { p_store: store, p_query: 'saree', p_max_price: 150000 })
  const [row] = await sql('select results from search_events where id = $1', [shown.event_id])
  assert.equal(row.results, shown.results.length, 'counted after filters')

  const spammer = as(await user('919811106003'))
  for (let i = 0; i < 32; i++) {
    const r = await spammer('search_products', { p_store: store, p_query: `kurta ${i % 3}` })
    assert.ok(r.results.length > 0, 'results keep coming')
  }
  assert.equal((await sql(`select count(*)::int as n from search_events e join profiles p on p.id = e.user_id
                            where p.phone = '919811106003'`))[0].n, 30)
})

test('Console counts guests apart, and can filter searches with no known city', async () => {
  await sql(`insert into search_events (user_id, store_id, query, normalized, results) values (null, null, 'x', 'x', 0)`)
  const o = await admin('ops_search_overview', { p_days: 1 })
  assert.ok(o.searches.guest_searches >= 1)
  assert.equal(o.searches.signed_in_visitors, o.searches.unique_visitors)
  assert.ok((await admin('ops_search_overview', { p_days: 1, p_city: 'Unknown' })).searches.total >= 1)
})

test('AI tags that add nothing new skip review; approved AI tags give way when the product changes', async () => {
  const scarf = await productId('Phulkari Dupatta')
  const [{ tags }] = await sql('select tags from product_search_tags where product_id = $1', [scarf])
  const same = await service('search_save_tags', { p_product: scarf, p_tags: { hi: tags.hi.slice(0, 2), en: tags.en.slice(0, 1) } })
  assert.equal(same.status, 'unchanged')
  assert.equal((await sql('select review_status from product_search_tags where product_id = $1', [scarf]))[0].review_status, 'none')

  await service('search_save_tags', { p_product: scarf, p_tags: { en: ['punjabi odhni'] } })
  await admin('ops_approve_tags', { p_product: scarf })
  assert.equal((await search('punjabi odhni'))[0].id, scarf)
  await sql(`update search_tag_jobs set status = 'done' where status in ('pending', 'working')`)
  assert.equal((await admin('ops_retag', {})).queued > 0, true)
  assert.equal((await sql(`select count(*)::int as n from search_tag_jobs where product_id = $1 and status = 'pending'`, [scarf]))[0].n, 0,
    'the nightly batch skips approved AI tags on a product that has not changed')

  await sql(`update products set title = 'Phulkari Dupatta in Cotton' where id = $1`, [scarf])
  const [row] = await sql('select source, review_status, tags from product_search_tags where product_id = $1', [scarf])
  assert.deepEqual([row.source, row.review_status], ['dictionary', 'none'])
  assert.ok(!row.tags.en.includes('punjabi odhni'), 'old AI tags may not fit the changed product')
  assert.equal((await sql(`select count(*)::int as n from search_tag_jobs where product_id = $1 and status = 'pending'`, [scarf]))[0].n, 1)
})

test('approving AI tags on a hand-tagged product keeps the hand tags', async () => {
  const mug = await productId('Speckled Stoneware Mug')
  await admin('ops_set_product_tags', { p_product: mug, p_tags: { en: ['chai mug'] } })
  await sql(`insert into search_tag_jobs (product_id, reason, status) values ($1, 'retag', 'working')`, [mug])
  await service('search_save_tags', { p_product: mug, p_tags: { en: ['coffee cup'] } })
  const approved = await admin('ops_approve_tags', { p_product: mug })
  assert.equal(approved.source, 'manual')
  assert.ok(approved.tags.en.includes('chai mug') && approved.tags.en.includes('coffee cup'))
})

test('a job requeued after a timeout is closed by the late save, and a late failure is not an error', async () => {
  const bag = await productId('Canvas Tote Bag')
  await sql(`update search_tag_jobs set status = 'done' where product_id = $1 and status in ('pending', 'working')`, [bag])
  const [job] = await sql(`insert into search_tag_jobs (product_id, reason, status, last_error) values ($1, 'retag', 'pending', 'timed out')
                           returning id`, [bag])
  await service('search_save_tags', { p_product: bag, p_tags: { en: ['jhola bag'] }, p_job: job.id })
  assert.equal((await sql('select status from search_tag_jobs where id = $1', [job.id]))[0].status, 'done')
  assert.equal((await service('search_fail_tag_job', { p_job: job.id, p_error: 'late' })).status, 'done')
})

test('retention: names go after 30 days, searches after 90; only the server may purge', async () => {
  const [old] = await sql(`insert into search_events (user_id, store_id, query, normalized, results, created_at)
    values ($1, $2, 'old', 'old', 1, now() - interval '40 days') returning id`, [shopperId, store])
  await sql(`insert into search_events (user_id, store_id, query, normalized, results, created_at)
    values ($1, $2, 'ancient', 'ancient', 1, now() - interval '100 days')`, [shopperId, store])
  await assert.rejects(shopper('search_purge', {}), (e) => e.status === 403)
  await assert.rejects(admin('search_purge', {}), (e) => e.status === 403)
  const r = await service('search_purge', {})
  assert.ok(r.anonymised >= 1 && r.deleted >= 1)
  assert.equal((await sql('select user_id from search_events where id = $1', [old.id]))[0].user_id, null)
  assert.equal((await sql(`select count(*)::int as n from search_events where normalized = 'ancient'`))[0].n, 0)
})

test('clicks count on live products only; very long suggestion queries are cut short', async () => {
  const { event_id: event } = await searchFull('kurta')
  const draft = (await sql(`select id from products where status <> 'live' limit 1`))[0].id
  await fails(shopper('track_search_action', { p_event: event, p_action: 'click', p_product: draft }), 'NOT_FOUND')
  assert.ok(Array.isArray(await shopper('search_suggest', { p_query: 'kurta '.repeat(200) })))
})

test('a product that is the searched item outranks ones that only share a word with its brand or tags', async () => {
  for (const q of ['काजल', 'kajal', 'kaajal']) {
    const found = titles(await search(q)).map((t) => t.trim()) // an earlier test renamed the bindi with a trailing space
    assert.deepEqual(found.slice(0, 2).sort(), ['Ayurvedic Kajal Pencil', 'Smudge-proof Kajal'], q)
    assert.ok(!found.includes('Velvet Bindi Pack') && !found.includes('Rose Attar Roll-on'),
      `${q}: "kohl" means kajal, but the brand Kohl & Co is not a kajal (${found})`)
  }
  assert.ok(titles(await search('kohl')).map((t) => t.trim()).includes('Velvet Bindi Pack'), 'the brand still matches its own name')
})

test('the nightly batch is an internal function, for cron', async () => {
  await sql(`update search_tag_jobs set status = 'done' where status in ('pending', 'working')`)
  const [{ n }] = await sql('select public._search_retag_all() as n')
  assert.ok(n > 80)
  await assert.rejects(shopper('_search_retag_all', {}), (e) => e.status === 403)
  await assert.rejects(admin('_search_retag_all', {}), (e) => e.status === 403)
})
