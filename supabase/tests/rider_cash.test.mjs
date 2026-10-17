// Rider cash: cash at the door, the cash limit that stops new offers, and deposits at the store or online.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message}`)
  return true
})

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const staff = as(await user('919000000003'))
const riderId = await user('919000000004')
const rider = as(riderId)
const otherManager = as(await user('919000000007'))
const customer = as(await user('919811100079'))
const [item] = await sql(`select s.id, s.barcode, s.price from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4D' } })
const place = async (payment = 'pay_at_door') => (await customer('place_order', {
  p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }], p_mode: 'rider', p_try_at_door: false, p_payment: payment })).order_id

// Takes an offered order to the customer's door and settles the bill.
const toDoor = async (order) => {
  const [{ order_no }] = await sql('select order_no from orders where id = $1', [order])
  await rider('rider_accept', { p_order: order })
  await staff('store_start_picking', { p_order: order })
  await staff('store_mark_packed', { p_order: order, p_scanned: [item.barcode] })
  await rider('rider_pickup', { p_order: order, p_code: order_no })
  await rider('rider_arrived', { p_order: order, ...DROP })
  await rider('rider_finalize', { p_order: order, p_returned: [] })
}
const finish = async (order) => {
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  assert.deepEqual(await rider('rider_complete', { p_order: order, p_otp: otp }), { ok: true })
  await rider('rider_back_at_store', STORE)
}
const offered = async () => (await rider('rider_jobs')).offer?.order_id

let bill
test('a cash payment at the door completes the delivery and counts as cash the rider holds', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  const order = await place()
  await toDoor(order)
  const jobs = await rider('rider_take_cash', { p_order: order })
  bill = jobs.active[0].final_total
  assert.equal(jobs.active[0].door_payment, 'captured')
  assert.deepEqual(jobs.cash, { held: bill, limit: 50000, blocked: false })
  await fails(rider('rider_take_cash', { p_order: order }), 'ALREADY_PAID')
  await finish(order)
  const summary = await rider('rider_cash_summary')
  assert.equal(summary.new_rider, true)
  assert.equal(summary.recent[0].kind, 'collected')
})

let waiting
test('over the new-rider limit the rider gets no new orders and ops see why', async () => {
  const order = await place()
  assert.equal(await offered(), order)
  await toDoor(order)
  await rider('rider_take_cash', { p_order: order })
  await finish(order)
  assert.ok(2 * bill > 50000, 'two bills are over ₹500')

  waiting = await place()
  const jobs = await rider('rider_jobs')
  assert.equal(jobs.cash.blocked, true)
  assert.equal(jobs.offer, null, 'no offer while over the limit')
  const fleet = await admin('ops_fleet')
  const me = fleet.riders.find((r) => r.user_id === riderId)
  assert.equal(me.state, 'cash_limit')
  assert.equal(me.cash_held, 2 * bill)
  assert.equal((await admin('ops_rider_cash')).find((r) => r.user_id === riderId).blocked, true)
})

test('the store counter takes cash only from its own riders, up to what they hold, and that frees the rider', async () => {
  const listed = (await manager('store_rider_cash')).find((r) => r.user_id === riderId)
  assert.equal(listed.held, 2 * bill)
  await fails(otherManager('store_take_cash', { p_rider: riderId, p_amount: 1000 }), 'RIDER_NOT_FOUND')
  await fails(manager('store_take_cash', { p_rider: riderId, p_amount: 2 * bill + 1 }), 'BAD_AMOUNT')
  await fails(rider('store_take_cash', { p_rider: riderId, p_amount: 1000 }), 'NOT_ALLOWED')
  const left = await manager('store_take_cash', { p_rider: riderId, p_amount: bill })
  assert.equal(left.held, bill)
  assert.equal(await offered(), waiting, 'the waiting order is offered straight away')
})

test('cash after a UPI QR was shown: if the QR is paid too, that payment is refunded', async () => {
  await toDoor(waiting)
  await service('register_payment_order', { p_order: waiting, p_provider_order: 'qr_cash_test', p_purpose: 'at_door' })
  await rider('rider_take_cash', { p_order: waiting })
  await service('confirm_payment', { p_provider_order: 'qr_cash_test', p_provider_payment: 'pay_cash_test', p_method: 'upi', p_amount: bill })
  const [refund] = await sql('select amount, reason from refunds where order_id = $1', [waiting])
  assert.equal(refund.amount, bill)
  await finish(waiting)
})

test('an online deposit counts once Razorpay confirms it', async () => {
  const held = (await rider('rider_cash_summary')).held
  await fails(service('register_rider_deposit', { p_rider: riderId, p_provider_order: 'dep_big', p_amount: held + 1 }), 'BAD_AMOUNT')
  await service('register_rider_deposit', { p_rider: riderId, p_provider_order: 'dep_1', p_amount: held })
  assert.equal((await rider('rider_cash_summary')).held, held, 'pending until paid')
  await fails(service('confirm_payment', { p_provider_order: 'dep_1', p_provider_payment: 'p1', p_method: 'upi', p_amount: held - 1 }), 'AMOUNT_MISMATCH')
  await service('confirm_payment', { p_provider_order: 'dep_1', p_provider_payment: 'p1', p_method: 'upi', p_amount: held })
  assert.deepEqual(await service('confirm_payment', { p_provider_order: 'dep_1', p_provider_payment: 'p1', p_method: 'upi', p_amount: held }),
    { ok: true, duplicate: true })
  assert.equal((await rider('rider_cash_summary')).held, 0)
  await fails(rider('register_rider_deposit', { p_rider: riderId, p_provider_order: 'x', p_amount: 1 }), 'permission denied for function register_rider_deposit')
})

test('online-paid orders can\'t be taken in cash; experienced riders get the higher limit; bad settings are refused', async () => {
  const paid = await place('online')
  await customer('dev_pay', { p_order: paid })
  await toDoor(paid)
  await fails(rider('rider_take_cash', { p_order: paid }), 'PAID_ONLINE')
  await finish(paid)

  await admin('ops_set_config', { p_key: 'cash_new_rider_deliveries', p_value: 2 })
  assert.equal((await rider('rider_cash_summary')).limit, 100000)
  await fails(admin('ops_set_config', { p_key: 'cash_limit', p_value: -1 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'cash_limit_new', p_value: true }), 'BAD_SETTING')
})
