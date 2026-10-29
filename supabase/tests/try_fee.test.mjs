// Try at the door costs Rs 50 on top of delivery: paid with prepaid orders, paid online first for pay-at-door orders.
// Kept when the shopper cancels or hands everything back; refunded when Vestra cancels. A pricier size in an
// exchange costs only the difference.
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

const FEE = 5000
const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const ops = as(await user('919000000001'))
const gitaId = await user('919811100901')
const gita = as(gitaId)
const sku = async (size) => (await sql(`select s.id, s.barcode, s.price from skus s join products p on p.id = s.product_id
  where p.title = 'Satin Slip Dress' and s.size = $1`, [size]))[0]
const refunds = async (o) => (await sql('select amount from refunds where order_id = $1', [o])).map((r) => Number(r.amount))
let address
const place = (payment, tryOn, sizes = ['S']) => Promise.all(sizes.map(sku)).then((skus) => gita('place_order', {
  p_address: address.id, p_mode: 'rider', p_try_at_door: tryOn, p_payment: payment,
  p_items: skus.map((s) => ({ sku_id: s.id, qty: 1 })) }))

let bag = 900
async function deliver(order, barcodes, returned = []) {
  const code = `B-${++bag}`
  await rider('rider_accept', { p_order: order })
  await staff('floor_start', { p_order: order })
  await staff('floor_pack', { p_order: order, p_scanned: barcodes, p_bag: code })
  await rider('rider_pickup', { p_order: order, p_code: code })
  await rider('rider_arrived', { p_order: order, ...DROP })
  if (returned.length) await rider('rider_start_tryon', { p_order: order })
  const bill = await rider('rider_finalize', { p_order: order, p_returned: returned })
  if (bill.amount_due > 0) await rider('dev_pay_door', { p_order: order })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  assert.equal((await rider('rider_complete', { p_order: order, p_otp: otp })).ok, true)
  await rider('rider_back_at_store', STORE)
  return bill
}

test('prepaid: the fee is added to the bill and paid with it', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  address = await gita('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9G' } })
  const plain = await place('online', false)
  const tried = await place('online', true)
  assert.equal(plain.try_fee, 0)
  assert.equal(tried.try_fee, FEE)
  assert.equal(tried.total, plain.total + FEE)
  assert.equal(tried.pay_now, tried.total)
  assert.equal((await gita('begin_online_payment', { p_order: tried.order_id })).amount, tried.total)
  await gita('cancel_order', { p_order: plain.order_id })
  await gita('dev_pay', { p_order: tried.order_id })
  assert.equal((await gita('order_detail', { p_order: tried.order_id })).status, 'confirmed')
  await gita('cancel_order', { p_order: tried.order_id })
  assert.deepEqual(await refunds(tried.order_id), [tried.total - FEE], 'the shopper cancelled: the fee is kept')
})

test('pay at door: the fee is paid online first, and the door bill leaves it out', async () => {
  const placed = await place('pay_at_door', true)
  assert.deepEqual([placed.status, placed.pay_now], ['placed', FEE], 'waits for the fee')
  assert.equal((await gita('order_detail', { p_order: placed.order_id })).pay_now, FEE)
  assert.equal((await gita('begin_online_payment', { p_order: placed.order_id })).amount, FEE)
  await gita('dev_pay', { p_order: placed.order_id })
  const paid = await gita('order_detail', { p_order: placed.order_id })
  assert.deepEqual([paid.status, paid.payment_status, paid.pay_now, paid.amount_due], ['confirmed', 'pending', 0, placed.total - FEE])
  await fails(gita('dev_pay', { p_order: placed.order_id }), 'NOTHING_TO_PAY')

  const s = await sku('S')
  const bill = await deliver(placed.order_id, [s.barcode])
  assert.equal(bill.amount_due, placed.total - FEE, 'the rider collects the rest')
  const [door] = await sql(`select amount from payments where order_id = $1 and purpose = 'at_door'`, [placed.order_id])
  assert.equal(Number(door.amount), placed.total - FEE)
})

test('pay at door without try at the door needs nothing up front', async () => {
  const placed = await place('pay_at_door', false)
  assert.deepEqual([placed.status, placed.pay_now, placed.try_fee], ['confirmed', 0, 0])
  await fails(gita('begin_online_payment', { p_order: placed.order_id }), 'NOTHING_TO_PAY')
  await gita('cancel_order', { p_order: placed.order_id })
})

test('handing everything back at the door keeps the fee', async () => {
  const placed = await place('online', true)
  await gita('dev_pay', { p_order: placed.order_id })
  const s = await sku('S')
  const [line] = await sql('select id from order_items where order_id = $1', [placed.order_id])
  const bill = await deliver(placed.order_id, [s.barcode], [{ order_item_id: line.id, qty: 1 }])
  const o = (await sql('select final_total, delivery_fee from orders where id = $1', [placed.order_id]))[0]
  assert.equal(Number(o.final_total), Number(o.delivery_fee) + FEE, 'delivery and the fee stay')
  assert.equal(bill.amount_due, 0)
  assert.deepEqual(await refunds(placed.order_id), [placed.total - Number(o.final_total)])
})

test('Vestra cancelling refunds the fee; an unpaid fee lets the order lapse', async () => {
  const placed = await place('pay_at_door', true)
  await gita('dev_pay', { p_order: placed.order_id })
  await ops('cancel_order', { p_order: placed.order_id, p_reason: 'Out of stock' })
  assert.deepEqual(await refunds(placed.order_id), [FEE])

  const unpaid = await place('pay_at_door', true)
  await gita('cancel_order', { p_order: unpaid.order_id })
  assert.deepEqual(await refunds(unpaid.order_id), [], 'nothing was paid, nothing to refund')
  const lapsed = await place('pay_at_door', true)
  await sql(`update orders set placed_at = now() - interval '1 hour' where id = $1`, [lapsed.order_id])
  await sql('select expire_unpaid_orders()')
  assert.equal((await gita('order_detail', { p_order: lapsed.order_id })).status, 'cancelled')
})

test('an exchange adds no fee: a pricier size costs only the difference, paid at the door', async () => {
  const s = await sku('S'), m = await sku('M')
  await sql('update skus set price = price + 20000 where id = $1', [m.id])
  const placed = await place('pay_at_door', true)
  await gita('dev_pay', { p_order: placed.order_id })
  await deliver(placed.order_id, [s.barcode])
  const [item] = await sql('select id from order_items where order_id = $1', [placed.order_id])
  const swap = await gita('request_exchange', { p_order: placed.order_id, p_order_item: item.id, p_sku: m.id })
  const fresh = await gita('order_detail', { p_order: swap.order_id })
  assert.deepEqual([fresh.status, fresh.total, fresh.try_fee, fresh.amount_due], ['confirmed', 20000, 0, 20000])
  assert.equal((await deliver(swap.order_id, [m.barcode])).amount_due, 20000)

  await sql('update skus set price = price - 40000 where id = $1', [m.id])
  await sql('update inventory set on_hand = on_hand + 5 where sku_id = $1', [s.id])
  const again = await place('pay_at_door', false)
  await deliver(again.order_id, [s.barcode])
  const [line] = await sql('select id from order_items where order_id = $1', [again.order_id])
  await fails(gita('request_exchange', { p_order: again.order_id, p_order_item: line.id, p_sku: m.id }), 'SIZE_PRICE_DIFFERS')
})
