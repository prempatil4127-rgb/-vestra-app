// Console drill-down: the orders behind each dashboard number, and riders' delivery times.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message}`)
  return true
})

const admin = as(await user('919000000001'))
const samId = await user('919000000004')
const customer = as(await user('919811100082'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
const [item] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '6G' } })
const place = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const act = (order, action, p = {}) => admin('ops_order_action', { p_order: order, p_action: action, p_reason: 'Test run', p })
const ids = (list) => list.map((o) => o.id).sort()

let delivered, cancelled, waiting, old
test('setup: one delivered late, one cancelled, one waiting for a rider, one from yesterday', async () => {
  delivered = await place()
  await act(delivered, 'packed')
  await act(delivered, 'assign', { rider_id: samId })
  await act(delivered, 'dispatch')
  await sql(`update orders set eta_at = now() - interval '5 minutes' where id = $1`, [delivered])
  await act(delivered, 'delivered', { paid: 'upi' })
  // 40 minutes from placed to delivered, by moving the delivery later rather than the order earlier: an order placed
  // 40 minutes ago is yesterday's between midnight and 00:40 in Pune, and "today" would miss it.
  await sql(`update deliveries set done_at = done_at + interval '40 minutes' where order_id = $1`, [delivered])
  await sql(`update orders set delivered_at = delivered_at + interval '40 minutes' where id = $1`, [delivered])
  cancelled = await place()
  await act(cancelled, 'cancel')
  waiting = await place()
  old = await place()
  await sql(`update orders set placed_at = now() - interval '2 days' where id = $1`, [old])
})

test('dashboard numbers open the matching orders', async () => {
  const today = await admin('ops_orders', { p_today: true, p_limit: 200 })
  assert.ok(!today.some((o) => o.id === old), 'today only')
  assert.deepEqual(ids(await admin('ops_orders', { p_today: true, p_view: 'delivered' })), [delivered])
  const gone = await admin('ops_orders', { p_today: true, p_status: 'cancelled' })
  assert.deepEqual(ids(gone), [cancelled])
  assert.equal(gone[0].cancel_reason, 'Test run')
  assert.ok((await admin('ops_orders', { p_view: 'unassigned' })).some((o) => o.id === waiting))
  assert.ok(!(await admin('ops_orders', { p_view: 'unassigned' })).some((o) => o.id === delivered))
  const done = (await admin('ops_orders', { p_view: 'delivered', p_today: true }))[0]
  assert.equal(done.rider, 'Sameer Shaikh')
  assert.ok(done.delivered_at)
  await fails(admin('ops_orders', { p_view: 'everything' }), 'BAD_VIEW')
})

test('a store\'s orders, and its late ones', async () => {
  assert.ok((await admin('ops_orders', { p_store: baner.id, p_today: true })).length >= 3)
  assert.deepEqual(await admin('ops_orders', { p_store: hjw.id, p_today: true }), [])
  await sql(`update orders set eta_at = now() - interval '1 minute' where id = $1`, [waiting])
  assert.deepEqual(ids(await admin('ops_orders', { p_store: baner.id, p_view: 'late' })), [waiting])
  assert.ok((await admin('ops_orders', { p_store: baner.id, p_view: 'active' })).some((o) => o.id === waiting))
})

test('rider times: deliveries, averages and late ones, worst first', async () => {
  const sam = (await admin('ops_rider_times', { p_days: 1 })).find((r) => r.user_id === samId)
  assert.equal(sam.deliveries, 1)
  assert.equal(sam.late, 1)
  assert.ok(sam.avg_total_min >= 40, 'placed to delivered')
  assert.ok(sam.avg_ride_min >= 0)
  assert.equal(sam.late_now, null)
  await fails(customer('ops_rider_times', { p_days: 1 }), 'NOT_ALLOWED')
})
