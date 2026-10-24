// Customer app Phase 1: the wishlist, and each card's best price with a coupon the shopper can use.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const code = (p) => p.then(() => 'OK', (e) => e.message)

const shopper = as(await user('919811100401'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const card = async (title) => (await shopper('browse', { p_store: baner.id, p_query: title, p_limit: 5 })).find((c) => c.title === title)
const [top] = await sql(`select id from products where title = 'Sequin Party Top'`)

test('a heart saves a product, a second tap removes it, and the wishlist uses the shop\'s own cards', async () => {
  assert.equal(await shopper('wishlist_toggle', { p_product: top.id }), true)
  assert.deepEqual(await shopper('my_wishlist_ids', {}), [top.id])
  const saved = await shopper('browse', { p_store: baner.id, p_ids: [top.id] })
  assert.deepEqual(saved.map((c) => c.id), [top.id])
  assert.equal(await shopper('wishlist_toggle', { p_product: top.id }), false)
  assert.deepEqual(await shopper('my_wishlist_ids', {}), [])
  assert.equal(await code(shopper('wishlist_toggle', { p_product: '00000000-0000-0000-0000-000000000000' })), 'PRODUCT_NOT_FOUND')
})

test('the best price uses the biggest saving the shopper can actually get on that item', async () => {
  const c = await card('Sequin Party Top') // ₹1,199: only WELCOME100 (₹100 off above ₹799) applies
  assert.deepEqual(c.best, { price: c.price - 10000, code: 'WELCOME100' })
  const [{ min }] = await sql(`select min(price)::int as min from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
  assert.equal((await card('Smudge-proof Kajal')).best, null, `₹${min / 100} is under every coupon's minimum`)
  const pricey = (await shopper('browse', { p_store: baner.id, p_limit: 100 })).find((x) => x.price >= 150000)
  assert.equal(pricey.best.code, 'PUNE20', '20% off (up to ₹300) beats ₹100 off on a big item')
})
