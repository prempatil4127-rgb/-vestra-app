// Delete my account, sort and filter, search suggestions, bag saved to account.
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

const lataId = await user('919811101201')
const lata = as(lataId)
const staff = as(await user('919000000003'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [dress] = await sql(`select s.id, s.product_id, p.brand_id from skus s join products p on p.id = s.product_id
  where p.title = 'Satin Slip Dress' and s.size = 'S'`)
const browse = (args) => lata('browse', { p_store: baner.id, p_limit: 100, ...args })

test('sort by price both ways, newest and discount; filter by price, size and brand', async () => {
  const low = await browse({ p_sort: 'price_low' })
  const inStock = (list) => list.filter((p) => p.in_stock)
  const prices = inStock(low).map((p) => p.price)
  assert.deepEqual(prices, [...prices].sort((a, b) => a - b))
  const high = inStock(await browse({ p_sort: 'price_high' })).map((p) => p.price)
  assert.deepEqual(high, [...high].sort((a, b) => b - a))
  const off = inStock(await browse({ p_sort: 'discount' })).map((p) => (p.mrp - p.price) / p.mrp)
  assert.deepEqual(off, [...off].sort((a, b) => b - a))

  const mid = await browse({ p_min_price: 50000, p_max_price: 150000 })
  assert.ok(mid.length > 0 && mid.every((p) => p.price >= 50000 && p.price <= 150000))
  const brand = await browse({ p_brands: [dress.brand_id] })
  assert.ok(brand.length > 0 && brand.every((p) => p.brand === brand[0].brand))
  const small = await browse({ p_sizes: ['S'], p_category: 'women' })
  assert.ok(small.some((p) => p.id === dress.product_id))
  assert.deepEqual(await browse({ p_sizes: ['XXXL-none'] }), [])
  assert.equal((await browse({ p_sizes: [], p_brands: [] })).length, (await browse({})).length, 'empty filters filter nothing')
})

test('search suggestions: categories, brands and products, up to 8, best match first', async () => {
  const s = await lata('search_suggest', { p_query: 'sat' })
  assert.ok(s.some((x) => x.kind === 'product' && x.label === 'Satin Slip Dress'))
  const k = await lata('search_suggest', { p_query: 'kes' })
  assert.deepEqual(k[0], { kind: 'brand', label: 'Kesari Studio', ref: dress.brand_id })
  assert.ok((await lata('search_suggest', { p_query: 'a' })).length <= 8)
  assert.deepEqual(await lata('search_suggest', { p_query: '   ' }), [])
})

test('the bag is saved to the account and comes back with what the app needs', async () => {
  assert.deepEqual(await lata('my_bag', {}), [])
  await lata('save_bag', { p_items: [{ sku_id: dress.id, qty: 2 }] })
  const [line] = await lata('my_bag', {})
  assert.equal(line.qty, 2)
  assert.deepEqual([line.sku.id, line.sku.size, line.product.title], [dress.id, 'S', 'Satin Slip Dress'])
  await fails(lata('save_bag', { p_items: [{ sku_id: dress.id, qty: 9 }] }), 'BAD_BAG')
  await sql(`update skus set is_active = false where id = $1`, [dress.id])
  assert.deepEqual(await lata('my_bag', {}), [], 'pieces no longer sold drop out')
  await sql(`update skus set is_active = true where id = $1`, [dress.id])
})

test('delete my account removes personal data and frees the number; staff can\'t', async () => {
  const address = await lata('save_address', { p: { lat: 18.562, lng: 73.79, flat: '6J' } })
  await lata('update_profile', { p_full_name: 'Lata', p_language: 'en' })
  await lata('wishlist_toggle', { p_product: dress.product_id })
  await lata('collection_create', { p_name: 'Diwali', p_product: dress.product_id })
  const placed = await lata('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: dress.id, qty: 1 }] })
  await fails(lata('delete_my_account', {}), 'ORDER_OPEN')
  await lata('cancel_order', { p_order: placed.order_id })

  assert.deepEqual(await lata('delete_my_account', {}), [])
  const [p] = await sql('select full_name, phone, deleted_at from profiles where id = $1', [lataId])
  assert.deepEqual([p.full_name, p.phone, p.deleted_at !== null], [null, null, true])
  const left = await sql(`select (select count(*) from addresses where user_id = $1)::int a, (select count(*) from wishlists where user_id = $1)::int w,
    (select count(*) from collections where user_id = $1)::int c, (select count(*) from saved_bags where user_id = $1)::int b`, [lataId])
  assert.deepEqual(left[0], { a: 0, w: 0, c: 0, b: 0 })
  assert.equal((await sql('select phone from auth.users where id = $1', [lataId]))[0].phone, null, 'the number can sign up again')
  assert.equal((await sql('select count(*)::int as n from orders where customer_id = $1', [lataId]))[0].n, 1, 'orders stay for the records')

  await fails(staff('delete_my_account', {}), 'STAFF_ACCOUNT')
})
