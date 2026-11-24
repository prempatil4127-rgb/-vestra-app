// Size advice (migration 163): the size a shopper keeps, by brand first, then category, from their own orders.
// Kept pieces count for a size, pieces sent back for size count against it, an exchange counts as the new size.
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

const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [zone] = await sql('select id from zones where store_id = $1 limit 1', [baner.id])
const product = async (title) => (await sql('select id from products where title = $1', [title]))[0].id
const sku = async (title, size, colour) => (await sql(`select s.id from skus s join products p on p.id = s.product_id
  where p.title = $1 and s.size = $2 and ($3::text is null or s.colour = $3) order by s.colour limit 1`, [title, size, colour ?? null]))[0].id

// A delivered order of one piece; optionally sent back (received) with a reason.
const bought = async (uid, title, size, { status = 'delivered', back = null } = {}) => {
  const s = await sku(title, size)
  const [o] = await sql(`insert into orders (customer_id, store_id, zone_id, address_snapshot, delivery_mode, payment_method,
                                             status, subtotal, total, eta_at, delivered_at)
                         values ($1, $2, $3, '{}', 'rider', 'pay_at_door', $4, 100, 100, now(), now()) returning id`,
                        [uid, baner.id, zone.id, status])
  const [i] = await sql(`insert into order_items (order_id, sku_id, qty, unit_price)
                         values ($1, $2, 1, (select price from skus where id = $2)) returning id`, [o.id, s])
  if (back) {
    const [r] = await sql(`insert into returns (order_id, kind, reason, status) values ($1, 'after_delivery', $2, 'received')
                           returning id`, [o.id, back])
    await sql('insert into return_items (return_id, order_item_id, qty) values ($1, $2, 1)', [r.id, i.id])
    await sql('update order_items set returned_qty = 1 where id = $1', [i.id])
  }
  return { order: o.id, item: i.id }
}

const meeraId = await user('919811103801')
const meera = as(meeraId)
const kabirId = await user('919811103802')
const kabir = as(kabirId)
const fresh = as(await user('919811103803'))

test('setup: Meera\'s orders', async () => {
  await bought(meeraId, 'Straight Cotton Kurta', 'M')                            // Kesari, kept
  await bought(meeraId, 'Bandhani Crop Top', 'M')                                // Kesari, kept
  await bought(meeraId, 'Satin Slip Dress', 'L', { back: 'Too big' })            // Kesari, sent back for size
  await bought(meeraId, 'Black Bodycon Dress', 'L')                              // Kesari, kept: L is +1 -1 = 0
  await bought(meeraId, 'Mirror-work Kurta Set', 'XL', { back: 'Didn\'t like the colour' }) // not a size signal, not kept
  for (let k = 0; k < 3; k++) await bought(meeraId, 'Red Embroidered Kurta Set', 'S', { status: 'cancelled' })
  await bought(meeraId, 'Pure Linen Shirt', 'XL')                                // Monsoon Loom, Casual shirts, kept
})

test('brand match: the size she keeps in this brand, among this product\'s sizes', async () => {
  const r = await meera('size_advice', { p_product: await product('Chikankari Cotton Kurti') })
  assert.deepEqual(r, { size: 'M', sku_id: await sku('Chikankari Cotton Kurti', 'M', 'Powder Blue'), basis: 'brand', count: 2,
                        note: 'You usually keep M in Kesari Studio' })
})

test('category fallback when the brand is new to her', async () => {
  const r = await meera('size_advice', { p_product: await product('Oxford Button-down Shirt') }) // Sahyadri, Casual shirts
  assert.equal(r.size, 'XL')
  assert.equal(r.basis, 'category')
  assert.equal(r.count, 1)
  assert.equal(r.note, 'You usually keep XL in Casual shirts')
  assert.equal(r.sku_id, await sku('Oxford Button-down Shirt', 'XL'))
})

test('an exchange from S to M counts as M', async () => {
  const { order, item } = await bought(kabirId, 'Satin Slip Dress', 'S')
  await kabir('request_exchange', { p_order: order, p_order_item: item, p_sku: await sku('Satin Slip Dress', 'M') })
  const r = await kabir('size_advice', { p_product: await product('Black Bodycon Dress') })
  assert.equal(r.size, 'M')
  assert.equal(r.basis, 'brand')
  assert.equal(r.count, 1)
})

test('no data: null; only her own orders count', async () => {
  assert.equal(await fresh('size_advice', { p_product: await product('Chikankari Cotton Kurti') }), null)
  assert.equal(await meera('size_advice', { p_product: await product('Slim Fit Dark Jeans') }), null, 'nothing in her sizes')
  const k = await kabir('size_advice', { p_product: await product('Chikankari Cotton Kurti') })
  assert.equal(k.count, 1, 'Kabir\'s one exchange, not Meera\'s two')
})

test('permissions: customers only', async () => {
  await fails(as(await user('919000000003'))('size_advice', { p_product: await product('Chikankari Cotton Kurti') }), 'NOT_ALLOWED')
  await fails(as(await user('919000000004'))('size_advice', { p_product: await product('Chikankari Cotton Kurti') }), 'NOT_ALLOWED')
  await fails(meera('size_advice', { p_product: meeraId }), 'PRODUCT_NOT_FOUND')
})
