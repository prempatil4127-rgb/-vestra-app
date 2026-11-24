// Buy again (migration 164): products a shopper kept from delivered orders, live and in stock at the store, as the
// usual product cards plus the SKU to add (the one bought, else another in stock, same size first). Most recent first,
// then most often bought.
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
  where p.title = $1 and s.size = $2 and s.colour = $3`, [title, size, colour]))[0].id
const outOfStock = (where, arg) => sql(`update inventory v set on_hand = v.reserved from skus s
  where s.id = v.sku_id and v.store_id = $1 and ${where}`, [baner.id, arg])
const SAME_TIME = `date_trunc('hour', now()) - interval '6 days'`

const ashaId = await user('919811103901')
const asha = as(ashaId)
const bought = async (uid, title, size, colour, { daysAgo = 1, at = null, status = 'delivered', back = null, received = true } = {}) => {
  const s = await sku(title, size, colour)
  const [o] = await sql(`insert into orders (customer_id, store_id, zone_id, address_snapshot, delivery_mode, payment_method,
                                             status, subtotal, total, eta_at, placed_at)
                         values ($1, $2, $3, '{}', 'rider', 'pay_at_door', $4, 100, 100, now(),
                                 ${at ?? 'now() - make_interval(days => $5)'}) returning id`,
                        at ? [uid, baner.id, zone.id, status] : [uid, baner.id, zone.id, status, daysAgo])
  const [i] = await sql(`insert into order_items (order_id, sku_id, qty, unit_price)
                         values ($1, $2, 1, (select price from skus where id = $2)) returning id`, [o.id, s])
  if (back) {
    const [r] = await sql(`insert into returns (order_id, kind, reason) values ($1, 'after_delivery', $2) returning id`, [o.id, back])
    await sql('insert into return_items (return_id, order_item_id, qty) values ($1, $2, 1)', [r.id, i.id])
    if (received) await sql('update order_items set returned_qty = 1 where id = $1', [i.id])
  }
}

test('setup', async () => {
  await bought(ashaId, 'Pique Polo T-shirt', 'M', 'Navy', { daysAgo: 1 })
  await bought(ashaId, 'Pima Cotton Crew Tee', 'M', 'White', { daysAgo: 5 })
  await bought(ashaId, 'Pima Cotton Crew Tee', 'M', 'White', { daysAgo: 3 })
  await bought(ashaId, 'Ribbed Crop Tee', 'S', 'Black', { daysAgo: 4 })
  await bought(ashaId, 'Tiered Midi Dress', 'M', 'Indigo', { at: SAME_TIME })
  await bought(ashaId, 'Tiered Midi Dress', 'M', 'Indigo', { at: SAME_TIME })
  await bought(ashaId, 'Linen Co-ord Set', 'M', 'Sand', { at: SAME_TIME })
  await bought(ashaId, 'Classic White Shirt', 'M', 'White', { daysAgo: 2, back: 'Too big' })             // returned
  await bought(ashaId, 'Boxy Resort Shirt', 'L', 'Terracotta', { daysAgo: 2, back: 'Too big', received: false }) // return asked
  await bought(ashaId, 'Oversized Graphic Tee', 'M', 'Off White', { daysAgo: 2 })                       // sold out below
  await bought(ashaId, 'Cotton Churidar', 'M', 'White', { status: 'cancelled' })
  await bought(ashaId, 'Floral Maxi Dress', 'M', 'Blue', { status: 'out_for_delivery' })                // not delivered yet
  await bought(await user('919811103902'), 'Wide-leg Linen Trousers', 'M', 'Sand')                       // someone else
  await outOfStock('s.product_id = $2', await product('Oversized Graphic Tee'))
  await outOfStock('s.id = $2', await sku('Pima Cotton Crew Tee', 'M', 'White'))
})

test('kept, in-stock products, most recent first, then most often bought', async () => {
  const r = await asha('buy_again', { p_store: baner.id })
  assert.deepEqual(r.map((c) => c.title),
    ['Pique Polo T-shirt', 'Pima Cotton Crew Tee', 'Ribbed Crop Tee', 'Tiered Midi Dress', 'Linen Co-ord Set'])
  assert.deepEqual(r.map((c) => c.times), [1, 2, 1, 2, 1])
  for (const c of r) for (const k of ['id', 'title', 'brand', 'price', 'mrp', 'image', 'in_stock', 'sku_id', 'size', 'colour',
                                      'bought_sku_id', 'bought_size', 'times', 'last_bought_at']) assert.ok(k in c, k)
  assert.equal((await asha('buy_again', { p_store: baner.id, p_limit: 2 })).length, 2)
})

test('the SKU: the one bought when in stock, else the same size in another colour', async () => {
  const r = await asha('buy_again', { p_store: baner.id })
  const polo = r.find((c) => c.title === 'Pique Polo T-shirt')
  assert.equal(polo.sku_id, await sku('Pique Polo T-shirt', 'M', 'Navy'))
  assert.equal(polo.sku_id, polo.bought_sku_id)
  const tee = r.find((c) => c.title === 'Pima Cotton Crew Tee')
  assert.equal(tee.bought_sku_id, await sku('Pima Cotton Crew Tee', 'M', 'White'))
  assert.equal(tee.sku_id, await sku('Pima Cotton Crew Tee', 'M', 'Navy'))
  assert.deepEqual([tee.size, tee.colour, tee.bought_size], ['M', 'Navy', 'M'])
})

test('nothing for a new shopper or without a store; customers only', async () => {
  assert.deepEqual(await as(await user('919811103903'))('buy_again', { p_store: baner.id }), [])
  assert.deepEqual(await asha('buy_again', { p_store: null }), [])
  await fails(as(await user('919000000004'))('buy_again', { p_store: baner.id }), 'NOT_ALLOWED')
  await fails(as(await user('919000000003'))('buy_again', { p_store: baner.id }), 'NOT_ALLOWED')
})
