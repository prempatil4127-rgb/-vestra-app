// Emergency order controls in Console: ops run each real step for a stuck order, with a reason.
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

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const samId = await user('919000000004')
const sam = as(samId)
const imranId = await user('919000000008')
await sql(`update rider_profiles set kyc_status = 'approved' where user_id = $1`, [imranId])
const imran = as(imranId)
const customer = as(await user('919811100081'))
const [store] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2F' } })
const place = async ({ payment = 'pay_at_door', tryOn = false, qty = 1 } = {}) => {
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty }],
                                                       p_mode: 'rider', p_try_at_door: tryOn, p_payment: payment })
  if (payment === 'online') await customer('dev_pay', { p_order: order_id })
  return order_id
}
const act = (order, action, p = {}, reason = 'Rider app stuck') =>
  admin('ops_order_action', { p_order: order, p_action: action, p_reason: reason, p })
const stock = async () => (await sql('select on_hand, reserved from inventory where store_id = $1 and sku_id = $2', [store.id, item.id]))[0]
const delivery = async (order) => (await sql('select * from deliveries where order_id = $1', [order]))[0]

test('only ops can override, and every change needs a reason', async () => {
  const order = await place()
  await fails(sam('ops_order_action', { p_order: order, p_action: 'packed', p_reason: 'x' }), 'NOT_ALLOWED')
  await fails(act(order, 'packed', {}, ' '), 'REASON_REQUIRED')
  await fails(act(order, 'teleport'), 'BAD_ACTION')
  await act(order, 'cancel', {}, 'Test order')
})

test('ops take a pay-at-door order all the way: pack, assign, dispatch, deliver with cash', async () => {
  const order = await place()
  const before = await stock()
  await act(order, 'start_picking')
  assert.equal((await act(order, 'packed', {}, 'Scanner broken')).status, 'packed')
  await fails(act(order, 'dispatch'), 'NO_RIDER')
  await act(order, 'assign', { rider_id: samId }, 'Sam is at the counter')
  assert.equal((await delivery(order)).status, 'assigned')
  assert.equal((await sam('my_notifications'))[0].title.endsWith('is yours'), true)

  const out = await act(order, 'dispatch', {}, 'Rider app crashed at pickup')
  assert.equal(out.status, 'out_for_delivery')
  assert.equal((await stock()).on_hand, before.on_hand - 1, 'stock left the store, as at a normal pickup')

  await fails(act(order, 'delivered'), 'PAYMENT_NEEDED')
  const done = await act(order, 'delivered', { paid: 'cash' }, 'Customer paid cash, rider phone dead')
  assert.equal(done.status, 'delivered')
  assert.equal((await sam('rider_cash_summary')).held, done.total, 'the cash counts as the rider\'s')
  const [{ n }] = await sql(`select count(*)::int as n from rider_earnings where order_id = $1 and kind = 'base' and rider_id = $2`, [order, samId])
  assert.equal(n, 1, 'the rider is paid for it')
  assert.ok((await sql('select returning_since from rider_profiles where user_id = $1', [samId]))[0].returning_since)

  const timeline = await admin('order_timeline', { p_order: order })
  const overrides = timeline.filter((e) => e.kind === 'ops_override')
  assert.deepEqual(overrides.map((e) => e.data.action), ['start_picking', 'packed', 'assign', 'dispatch', 'delivered'], 'the refused attempt left no trace')
  assert.equal(overrides.at(-1).data.reason, 'Customer paid cash, rider phone dead')
  assert.equal(overrides.at(-1).actor_role, 'admin')
  await fails(act(order, 'cancel'), 'ORDER_CLOSED')
})

test('try at the door: a new rider takes over mid-route, ops settle what was returned, the refund goes out', async () => {
  await sam('rider_back_at_store', { p_lat: 18.5590, p_lng: 73.7868 })
  const order = await place({ payment: 'online', tryOn: true, qty: 2 })
  await act(order, 'packed')
  await act(order, 'assign', { rider_id: samId })
  await act(order, 'dispatch')
  await act(order, 'assign', { rider_id: imranId }, 'Sam\'s bike broke down')
  const d = await delivery(order)
  assert.equal(d.rider_id, imranId)
  assert.equal(d.status, 'picked_up', 'the bag is still out')
  assert.equal((await sam('my_notifications'))[0].body, 'Sam\'s bike broke down')
  assert.equal((await imran('rider_jobs')).active[0].order_id, order, 'it\'s in the new rider\'s app')

  const [line] = await sql('select id, unit_price from order_items where order_id = $1', [order])
  const settled = await act(order, 'settle', { returned: [{ order_item_id: line.id, qty: 1 }] }, 'Customer kept one')
  assert.equal(settled.status, 'arrived')
  assert.equal(settled.final_total, settled.total - line.unit_price)
  const [refund] = await sql('select amount from refunds where order_id = $1', [order])
  assert.equal(refund.amount, Number(line.unit_price))
  assert.equal((await act(order, 'delivered')).status, 'delivered')
})

test('unassign sends the order back to dispatch, which offers it to another rider', async () => {
  const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
  await imran('rider_back_at_store', STORE)
  await imran('rider_set_online', { p_online: true, ...STORE })
  await sam('rider_set_online', { p_online: true, ...STORE })
  const order = await place()
  await act(order, 'assign', { rider_id: samId })
  await fails(act(order, 'assign', { rider_id: samId }), 'SAME_RIDER')
  await act(order, 'unassign', {}, 'Sam called in sick')
  const d = await delivery(order)
  assert.equal(d.rider_id, null)
  assert.equal(d.offered_to, imranId, 'offered to the other rider, not Sam')
  assert.equal((await sam('my_notifications'))[0].title.endsWith('was taken off you'), true)
  await act(order, 'cancel')
})

test('cancelling after dispatch refunds, keeps stock right, and the store gets the bag back in Returns', async () => {
  const order = await place({ payment: 'online' })
  await act(order, 'packed')
  await act(order, 'assign', { rider_id: imranId })
  await act(order, 'dispatch')
  const out = await stock()
  const cancelled = await act(order, 'cancel', {}, 'Customer not reachable, address wrong')
  assert.equal(cancelled.status, 'cancelled')
  assert.deepEqual(await stock(), out, 'nothing changes until the bag is back')
  assert.equal((await sql('select status from deliveries where order_id = $1', [order]))[0].status, 'cancelled')
  assert.equal((await sql('select count(*)::int as n from refunds where order_id = $1', [order]))[0].n, 1)
  assert.equal((await imran('my_notifications'))[0].body, 'Bring the bag back to the store.')

  const ret = (await manager('store_pending_returns')).find((r) => r.order_no === cancelled.order_no)
  await manager('store_receive_return', { p_return: ret.id, p_grades: [{ return_item_id: ret.items[0].id, grade: 'resell' }] })
  assert.equal((await stock()).on_hand, out.on_hand + 1, 'back on the shelf')
  assert.equal((await sql('select count(*)::int as n from refunds where order_id = $1', [order]))[0].n, 1, 'refunded once')
})
