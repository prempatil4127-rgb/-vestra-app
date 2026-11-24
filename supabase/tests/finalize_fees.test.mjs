// The door bill keeps every fee: rider_finalize's final_total includes the gift wrap fee, so a pay-at-door gift order
// owes its full total at the door and a prepaid gift order isn't refunded the fee.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const samId = await user('919000000004')
const sam = as(samId)
const customer = as(await user('919811100201'))
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3D' } })
const [tee] = await sql(`select p.title from products p join categories c on c.id = p.category_id where c.slug = 'men-tees-oversized' limit 1`)
const [teeA, teeB] = await sql(`select s.id, s.price from skus s join products p on p.id = s.product_id where p.title = $1
                                order by s.size, s.colour limit 2`, [tee.title])

const place = (payment, tryAtDoor) => customer('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: tryAtDoor,
  p_payment: payment, p_gift: true, p_gift_note: 'For you',
  p_items: [{ sku_id: teeA.id, qty: 1 }, { sku_id: teeB.id, qty: 1 }] }).then((r) => r.order_id)
const paid = async (o) => {
  const [{ total }] = await sql('select total from orders where id = $1', [o])
  await sql(`update orders set payment_status = 'paid' where id = $1`, [o])
  await sql(`insert into payments (order_id, amount, status, paid_at) values ($1, $2, 'captured', now())`, [o, total])
}
// The rider is at the door with the order.
const atDoor = async (o) => {
  await sql(`update deliveries set rider_id = $1, offered_to = null, status = 'arrived', arrived_at = now() where order_id = $2`, [samId, o])
  await sql(`update orders set status = 'arrived' where id = $1`, [o])
}
const order = async (o) => {
  const [r] = await sql('select total, gift_fee, try_fee, final_total from orders where id = $1', [o])
  return Object.fromEntries(Object.entries(r).map(([k, v]) => [k, v == null ? null : Number(v)]))
}
const refunds = async (o) => (await sql('select amount from refunds where order_id = $1 order by created_at', [o])).map((r) => Number(r.amount))

test('pay at the door, gift wrapped: the whole total is due at the door, gift fee included', async () => {
  const o = await place('pay_at_door', false)
  const before = await order(o)
  assert.ok(before.gift_fee > 0)
  await atDoor(o)
  const r = await sam('rider_finalize', { p_order: o, p_returned: [] })
  assert.deepEqual([r.final_total, r.amount_due, r.refund], [before.total, before.total, 0])
  assert.equal((await order(o)).final_total, before.total)
  const [due] = await sql(`select amount from payments where order_id = $1 and purpose = 'at_door'`, [o])
  assert.equal(Number(due.amount), before.total)
  assert.deepEqual(await refunds(o), [])
})

test('prepaid, gift wrapped, everything kept: no refund, the gift fee stays paid', async () => {
  const o = await place('online', false)
  await paid(o)
  await sql('select _confirm($1)', [o])
  const before = await order(o)
  await atDoor(o)
  const r = await sam('rider_finalize', { p_order: o, p_returned: [] })
  assert.deepEqual([r.final_total, r.amount_due, r.refund], [before.total, 0, 0])
  assert.deepEqual(await refunds(o), [])
})

test('prepaid, gift wrapped, try at the door, one piece returned: refund is exactly that piece', async () => {
  const o = await place('online', true)
  await paid(o)
  await sql('select _confirm($1)', [o])
  const before = await order(o)
  assert.ok(before.try_fee > 0 && before.gift_fee > 0)
  await atDoor(o)
  const [line] = await sql('select id from order_items where order_id = $1 and sku_id = $2', [o, teeB.id])
  const r = await sam('rider_finalize', { p_order: o, p_returned: [{ order_item_id: line.id, qty: 1 }] })
  assert.deepEqual([r.final_total, r.refund], [before.total - Number(teeB.price), Number(teeB.price)])
  assert.deepEqual(await refunds(o), [Number(teeB.price)])
})

test('prepaid but partly refunded already: a piece returned at the door is still refunded, exactly', async () => {
  const o = await place('online', true)
  await paid(o)
  await sql('select _confirm($1)', [o])
  const [early] = await sql(`insert into refunds (order_id, amount, reason, status) values ($1, 100, 'Earlier refund', 'processed') returning id`, [o])
  await sql(`update orders set payment_status = 'partially_refunded' where id = $1`, [o])
  const before = await order(o)
  await atDoor(o)
  const [line] = await sql('select id from order_items where order_id = $1 and sku_id = $2', [o, teeB.id])
  const r = await sam('rider_finalize', { p_order: o, p_returned: [{ order_item_id: line.id, qty: 1 }] })
  assert.deepEqual([r.final_total, r.refund], [before.total - Number(teeB.price), Number(teeB.price)])
  const refunds = await sql('select amount from refunds where order_id = $1 and id <> $2', [o, early.id])
  assert.deepEqual(refunds.map((x) => Number(x.amount)), [Number(teeB.price)])
})
