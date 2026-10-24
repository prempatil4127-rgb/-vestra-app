// Customer app Phase 1: brand rails on home that ops control from Console, and the bag remembering how they paid.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const code = (p) => p.then(() => 'OK', (e) => e.message)

const admin = as(await user('919000000001'))
const shopper = as(await user('919811100402'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)

test('home shows a rail per brand, and ops switch one off, rename or move it from Console', async () => {
  const rails = (await shopper('storefront', {})).rails
  assert.ok(rails.length >= 2, 'brands with at least four live products get a rail')
  const first = rails[0]
  const cards = await shopper('browse', { p_store: baner.id, p_brand: first.brand_id, p_limit: 20 })
  assert.ok(cards.length >= 4 && cards.every((c) => c.brand === first.brand), 'a rail shows only its brand')

  assert.notEqual(await code(shopper('ops_set_home_rail', { p_brand: first.brand_id, p_active: false })), 'OK')
  await admin('ops_set_home_rail', { p_brand: first.brand_id, p_active: false })
  assert.ok(!(await shopper('storefront', {})).rails.some((r) => r.brand_id === first.brand_id), 'switched off, gone from home')
  await admin('ops_set_home_rail', { p_brand: first.brand_id, p_active: true, p_sort: 1, p_title: 'New in from ' + first.brand })
  const back = (await shopper('storefront', {})).rails
  assert.deepEqual([back[0].brand_id, back[0].title], [first.brand_id, 'New in from ' + first.brand], 'moved to the top and renamed')
  assert.equal(await code(admin('ops_set_home_rail', { p_brand: '00000000-0000-0000-0000-000000000000', p_active: true })), 'RAIL_NOT_FOUND')
})

test('the bag remembers how the shopper paid last time', async () => {
  assert.equal((await shopper('me', {})).last_payment, null)
  const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id join inventory v on v.sku_id = s.id
                           and v.store_id = $1 where v.on_hand - v.reserved > 2 order by s.price limit 1`, [baner.id])
  const address = await shopper('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4B' } })
  await shopper('place_order', { p_address: address.id, p_items: [{ sku_id: sku.id, qty: 1 }], p_mode: 'rider',
                                 p_try_at_door: false, p_payment: 'pay_at_door' })
  assert.equal((await shopper('me', {})).last_payment, 'pay_at_door')
})
