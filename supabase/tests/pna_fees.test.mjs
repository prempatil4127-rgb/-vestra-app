// PNA keeps every fee: dropping an item takes exactly its price off the total (try-at-door and gift wrap fees stay),
// and a prepaid order is refunded exactly that price.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const admin = as(await user('919000000001'))
const customer = as(await user('919811100191'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400191', p_role: 'store_staff', p_name: 'Om' })
const omId = await user('919811400191')
const om = as(omId)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3D' } })
const sku = async (title) => (await sql(`select s.id, s.price from skus s join products p on p.id = s.product_id
                                         where p.title = $1 order by s.size, s.colour limit 1`, [title]))[0]
const kajal = await sku('Smudge-proof Kajal')
const liner = await sku('Liquid Eyeliner')
const row = async (o) => {
  const [r] = await sql('select subtotal, delivery_fee, discount, try_fee, gift_fee, total from orders where id = $1', [o])
  return Object.fromEntries(Object.entries(r).map(([k, v]) => [k, Number(v)]))
}
// Takes the order and drops the kajal: no shelf has it.
const dropKajal = async (o) => {
  await sql(`update orders set picker_id = $1, picker_assigned_at = now() where id = $2`, [omId, o])
  await om('floor_start', { p_order: o })
  await sql('update shelf_stock set flagged_at = now() where sku_id = $1', [kajal.id])
  const r = await om('floor_pna', { p_order: o, p_sku: kajal.id, p_shelf: null, p_missing: 1 })
  await sql('update shelf_stock set flagged_at = null where sku_id = $1', [kajal.id])
  assert.equal(r.result, 'item_cancelled')
}

test('setup', async () => {
  await om('floor_shift', { p_action: 'online' })
})

test('prepaid with try-at-door and gift wrap: total and refund drop by exactly the item', async () => {
  const placed = await customer('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: true,
    p_payment: 'online', p_gift: true, p_gift_note: 'Happy birthday',
    p_items: [{ sku_id: kajal.id, qty: 1 }, { sku_id: liner.id, qty: 1 }] })
  const o = placed.order_id
  const before = await row(o)
  assert.ok(before.try_fee > 0 && before.gift_fee > 0, 'both fees on the order')
  assert.equal(before.total, before.subtotal + before.delivery_fee - before.discount + before.try_fee + before.gift_fee)
  await sql(`update orders set payment_status = 'paid' where id = $1`, [o])
  await sql(`insert into payments (order_id, amount, status, paid_at) values ($1, $2, 'captured', now())`, [o, before.total])
  await sql('select _confirm($1)', [o])

  await dropKajal(o)
  const after = await row(o)
  assert.equal(after.subtotal, before.subtotal - Number(kajal.price))
  assert.equal(after.total, before.total - Number(kajal.price), 'the fees stay on the order')
  assert.deepEqual([after.try_fee, after.gift_fee], [before.try_fee, before.gift_fee])
  const refunds = await sql('select amount from refunds where order_id = $1', [o])
  assert.deepEqual(refunds.map((r) => Number(r.amount)), [Number(kajal.price)])
})

test('pay at the door with gift wrap: the bill drops by exactly the item', async () => {
  const o = (await customer('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_gift: true, p_items: [{ sku_id: kajal.id, qty: 1 }, { sku_id: liner.id, qty: 1 }] })).order_id
  const before = await row(o)
  await dropKajal(o)
  const after = await row(o)
  assert.equal(after.total, before.total - Number(kajal.price))
  assert.equal(after.total, after.subtotal + after.delivery_fee - after.discount + after.gift_fee)
  assert.equal((await sql('select count(*)::int as n from refunds where order_id = $1', [o]))[0].n, 0)
})

test('prepaid but partly refunded already: the dropped item is still refunded, exactly', async () => {
  const o = (await customer('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'online',
    p_gift: true, p_items: [{ sku_id: kajal.id, qty: 1 }, { sku_id: liner.id, qty: 1 }] })).order_id
  const before = await row(o)
  await sql(`update orders set payment_status = 'paid' where id = $1`, [o])
  await sql(`insert into payments (order_id, amount, status, paid_at) values ($1, $2, 'captured', now())`, [o, before.total])
  await sql('select _confirm($1)', [o])
  const [early] = await sql(`insert into refunds (order_id, amount, reason, status) values ($1, 100, 'Earlier refund', 'processed') returning id`, [o])
  await sql(`update orders set payment_status = 'partially_refunded' where id = $1`, [o])
  await dropKajal(o)
  assert.equal((await row(o)).total, before.total - Number(kajal.price))
  const refunds = await sql('select amount from refunds where order_id = $1 and id <> $2', [o, early.id])
  assert.deepEqual(refunds.map((r) => Number(r.amount)), [Number(kajal.price)])
})
