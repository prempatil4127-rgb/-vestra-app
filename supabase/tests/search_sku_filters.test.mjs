// Price, size and colour filters narrow a search before its 500 best are picked (migration 139), search_docs keeps
// each product's live SKU price, sizes and colours in step with its SKUs, and kept meaning matches stay right per filter.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
let phone = 919811130000
const shopper = async () => as(await user(String(++phone)))
const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
let barcode = 0
const nextBarcode = () => '90' + String(++barcode).padStart(11, '0')

// search_docs against browse's own reading of the SKUs, for every product: how many differ.
const outOfStep = async () => (await sql(`
  select count(*)::int as n from search_docs d
  left join lateral (select min(s.price) as price, coalesce(array_agg(distinct s.size), '{}') as sizes,
                            coalesce(array_agg(distinct lower(trim(s.colour))), '{}') as colours
                     from skus s where s.product_id = d.product_id and s.is_active) k on true
  where d.price is distinct from k.price or not (d.sizes @> k.sizes and d.sizes <@ k.sizes)
     or not (d.colours @> k.colours and d.colours <@ k.colours)`))[0].n
const doc = async (id) => (await sql(`select price::int, array(select unnest(sizes) order by 1) as sizes,
                                             array(select unnest(colours) order by 1) as colours
                                      from search_docs where product_id = $1`, [id]))[0]

// Fake vectors: a lehenga and "baraat" point the same way, everything else its own way.
const fakeVector = (text) => {
  const v = new Array(1024).fill(0)
  for (const w of text.toLowerCase().split(/[^a-zऀ-௿]+/).filter(Boolean)) {
    if (['baraat', 'lehenga', 'bridal', 'sherwani'].includes(w)) v[0] += 5
    else v[10 + ([...w].reduce((h, c) => (h * 31 + c.charCodeAt(0)) >>> 0, 7) % 1000)] += 1
  }
  return v
}

test('search_docs keeps the live SKUs price, sizes and colours as SKUs are added, changed and deleted', async () => {
  assert.equal(await outOfStep(), 0, 'after the migrations and seed')
  const [{ id: p, id2: q }] = await sql(`
    with t as (select p.* from products p join brands b on b.id = p.brand_id and b.status = 'approved'
               where p.status = 'live' order by p.id limit 1),
    ins as (insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status)
            select t.brand_id, t.category_id, x.title, t.description, t.gender, t.occasions, t.hsn_code, t.gst_rate, 'live'
            from t cross join (values ('Skufilter Test Kurta'), ('Skufilter Other Kurta')) x(title) returning id, title)
    select (select id from ins where title like '%Test%') as id, (select id from ins where title like '%Other%') as id2`)
  const sku = async (product, code, size, colour, price) => (await sql(`
    insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
    values ($1, $2, $3, $4, '#000000', 900000, $5, $6, 300) returning id`, [product, code, size, colour, price, nextBarcode()]))[0].id

  const a = await sku(p, 'SKF-A', 'M', 'Blue', 200000)
  await sku(q, 'SKF-Q', 'XL', 'Black', 300000)
  assert.deepEqual(await doc(p), { price: 200000, sizes: ['M'], colours: ['blue'] }, 'a new SKU')
  const b = await sku(p, 'SKF-B', 'L', ' Red ', 150000)
  assert.deepEqual(await doc(p), { price: 150000, sizes: ['L', 'M'], colours: ['blue', 'red'] }, 'a cheaper SKU')
  await sql(`update skus set price = 250000 where id = $1`, [b])
  assert.equal((await doc(p)).price, 200000, 'a price change')
  await sql(`update skus set size = 'S' where id = $1`, [a])
  assert.deepEqual((await doc(p)).sizes, ['L', 'S'], 'a size change')
  await sql(`update skus set colour = 'Teal' where id = $1`, [a])
  assert.deepEqual((await doc(p)).colours, ['red', 'teal'], 'a colour change')
  await sql(`update skus set is_active = false where id = $1`, [b])
  assert.deepEqual(await doc(p), { price: 200000, sizes: ['S'], colours: ['teal'] }, 'a SKU taken off')
  await sql(`update skus set is_active = true, product_id = $2 where id = $1`, [b, q])
  assert.deepEqual(await doc(q), { price: 250000, sizes: ['L', 'XL'], colours: ['black', 'red'] }, 'moved to another product')
  assert.deepEqual(await doc(p), { price: 200000, sizes: ['S'], colours: ['teal'] }, 'and gone from the first')
  await sql(`delete from skus where id = $1`, [a])
  assert.deepEqual(await doc(p), { price: null, sizes: [], colours: [] }, 'no live SKU left')
  await sql(`update skus set weight_g = weight_g + 1 where id = $1`, [b])
  assert.equal((await doc(q)).price, 250000, 'an unrelated change leaves it')

  // One statement over many SKUs of many products.
  await sql(`update skus set price = price - 1000 where price > 100000 and product_id in (select id from products order by id limit 40)`)
  await sql(`update skus set is_active = not is_active where product_id in (select id from products order by id desc limit 10)`)
  assert.equal(await outOfStep(), 0, 'after bulk changes')
})

test('kept meaning matches are kept per price, size and colour filter, and cleared when SKUs change', async () => {
  for (let i = 0; i < 20; i++) {
    const w = await service('search_embed_work', { p_model: 'fake', p_limit: 64 })
    if (!w.products.length) break
    await service('search_save_embeddings', { p_model: 'fake',
      p_products: w.products.map((p) => ({ product_id: p.product_id, text_hash: p.text_hash, embedding: fakeVector(p.text) })) })
  }
  await sql(`insert into query_embeddings (normalized_query, hits) values ('baraat ki raat', 1)`)
  await service('search_save_embeddings', { p_model: 'fake', p_queries: [{ query: 'baraat ki raat', embedding: fakeVector('baraat ki raat') }] })
  const s = await shopper()
  const find = async (args = {}) => (await s('search_products', { p_store: store, p_query: 'baraat ki raat', p_log: false, ...args })).results
  const kept = async () => (await sql(`select scope from search_vector_hits where normalized_query = 'baraat ki raat'`))
    .map((r) => r.scope).sort()

  const all = await find()
  const prices = all.map((c) => c.price).sort((x, y) => x - y)
  assert.ok(prices.length >= 2 && prices[0] < prices[prices.length - 1], 'meaning matches at several prices')
  const max = prices[0]
  const cheap = await find({ p_max_price: max })
  assert.ok(cheap.length > 0 && cheap.every((c) => c.price <= max), cheap.map((c) => c.price).join(', '))
  const priced = `{"max_price": ${max}}`
  assert.deepEqual(await kept(), [priced, '{}'].sort(), 'kept apart from the unfiltered ones')
  const [{ ok }] = await sql(`select bool_and(d.price <= $1) as ok from search_vector_hits h, unnest(h.product_ids) i
                              join search_docs d on d.product_id = i where h.scope = $2`, [max, priced])
  assert.equal(ok, true, 'the kept ones are within the price')
  assert.deepEqual((await find({ p_max_price: max })).map((c) => c.id), cheap.map((c) => c.id), 'kept, the same answer')

  const sizes = await find({ p_sizes: ['M'] })
  assert.ok(sizes.length > 0)
  assert.equal((await kept()).length, 3)

  const [{ id: anySku }] = await sql(`select id from skus order by id limit 1`)
  const clears = [
    `update skus set price = price + 100 where id = '${anySku}'`,
    `update skus set colour = 'Saffron' where id = '${anySku}'`,
    `insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
     select product_id, 'SKF-CLR', 'XXS', 'Plum', '#000000', 900000, 100000, '${nextBarcode()}', 300 from skus where id = '${anySku}'`,
    `delete from skus where sku_code = 'SKF-CLR'`,
  ]
  for (const change of clears) {
    await find({ p_max_price: max })
    await find()
    await sql(change)
    assert.deepEqual(await kept(), ['{}'], `only the filtered ones cleared by: ${change}`)
  }
  await find({ p_max_price: max })
  await sql(`update skus set weight_g = weight_g + 1 where id = $1`, [anySku])
  assert.deepEqual(await kept(), [priced, '{}'].sort(), 'an unrelated SKU change keeps them')

  for (const change of [`update products set is_express = is_express where id = (select id from products limit 1)`,
                        `update products set occasions = occasions where id = (select id from products limit 1)`]) {
    await find()
    await find({ p_express: true })
    await sql(change)
    assert.deepEqual(await kept(), [], `all cleared by: ${change}`)
  }
})

test('a price, size or colour filter finds its matches even when 500 better ones are outside it', async () => {
  // 510 newer in-stock products with the word in the title (3 points) at Rs 1,500 in M and Blue, and one older product
  // with it only in its tags (2 points) at Rs 500 in XXL and Mustard.
  await sql(`
    insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status, created_at)
    select t.brand_id, t.category_id, 'Vornix Kurta ' || g, t.description, t.gender, t.occasions, t.hsn_code, t.gst_rate, 'live',
           now() - make_interval(mins => g)
    from generate_series(1, 510) g,
         (select p.* from products p join brands b on b.id = p.brand_id and b.status = 'approved'
          where p.status = 'live' order by p.id limit 1) t`)
  const [{ id: inRange }] = await sql(`
    insert into products (brand_id, category_id, title, description, gender, occasions, hsn_code, gst_rate, status, created_at)
    select t.brand_id, t.category_id, 'Plain Cotton Dupatta', t.description, t.gender, t.occasions, t.hsn_code, t.gst_rate, 'live',
           now() - interval '30 days'
    from products t join brands b on b.id = t.brand_id and b.status = 'approved' where t.status = 'live'
    order by t.id desc limit 1 returning id`)
  await sql(`
    insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
    select p.id, 'VNX-' || row_number() over (), 'M', 'Blue', '#0000ff', 200000, 150000, '91' || lpad((row_number() over ())::text, 11, '0'), 300
    from products p where p.title like 'Vornix Kurta %'`)
  await sql(`insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
             values ($1, 'VNX-IN', 'XXL', 'Mustard', '#e1ad01', 90000, 50000, $2, 300)`, [inRange, nextBarcode()])
  await sql(`insert into inventory (store_id, sku_id, on_hand, bin_code)
             select $1, k.id, 3, 'RVNX' from skus k where k.sku_code like 'VNX-%'`, [store])
  await sql(`insert into product_search_tags (product_id, tags) values ($1, '{"en": ["vornix"]}')
             on conflict (product_id) do update set tags = excluded.tags`, [inRange])

  const ranked = await sql(`select product_id from _search_ranked($1, 'vornix')`, [store])
  assert.equal(ranked.length, 500)
  assert.ok(!ranked.some((r) => r.product_id === inRange), 'across the catalogue, 500 better matches take every place')

  const s = await shopper()
  const ids = async (args) => (await s('search_products', { p_store: store, p_query: 'vornix', p_log: false, p_limit: 100, ...args }))
    .results.map((c) => c.id)
  assert.deepEqual(await ids({ p_max_price: 60000 }), [inRange], 'up to Rs 600')
  assert.deepEqual(await ids({ p_min_price: 40000, p_max_price: 60000 }), [inRange], 'Rs 400 to 600')
  assert.deepEqual(await ids({ p_sizes: ['XXL'] }), [inRange], 'size XXL')
  assert.deepEqual(await ids({ p_colours: ['  MUSTARD '] }), [inRange], 'colour, any case and spacing')
  assert.deepEqual(await ids({ p_sizes: ['XXL', 'S'], p_colours: ['mustard', 'red'], p_max_price: 50000 }), [inRange], 'all three')
  assert.ok((await ids({ p_max_price: 60000, p_sort: 'price_low' })).includes(inRange), 'sorted too')
  assert.deepEqual(await ids({ p_min_price: 50001, p_max_price: 60000 }), [], 'a price just past it')
  const plain = await ids({})
  assert.equal(plain.length, 100, 'no filter: the kurtas')
  assert.ok(!plain.includes(inRange))

  // The price comes from SKUs: a price change moves it in and out of the filter.
  await sql(`update skus set price = 70000 where sku_code = 'VNX-IN'`)
  assert.deepEqual(await ids({ p_max_price: 60000 }), [], 'now past the price')
  await sql(`update skus set price = 55000 where sku_code = 'VNX-IN'`)
  assert.deepEqual(await ids({ p_max_price: 60000 }), [inRange], 'back within it')
})

test('the SKU triggers and narrowing helpers are internal', async () => {
  const s = await shopper()
  for (const [fn, args] of [['_search_doc_skus_changed', {}], ['_search_doc_skus', {}], ['_search_doc_skus_gone', {}],
                            ['_search_scope_sql', { p_scope: { max_price: 1 } }], ['_search_doc_rows', { p_products: [] }]]) {
    await assert.rejects(s(fn, args), (e) => e.status === 403, `${fn} is internal`)
  }
  await assert.rejects(rpc(db, { role: 'anon' }, 'search_products', { p_store: store, p_query: 'kurta', p_max_price: 100000 }),
                       (e) => e.status >= 400, 'search needs a signed-in shopper')
})
