// Store Console phase 4: the fleet coordinator runs the store's riders (fleet, SOS, skips, back-at-store, giving and
// taking riders on orders, rider cash) through the console's rider functions, limited to their own store.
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
const adityaId = await user('919000000005')  // Hinjewadi's rider
const customer = as(await user('919811100093'))
const [baner, hinjewadi] = await sql(`select id from stores where code in ('PNQ-BAN-01', 'PNQ-HJW-01') order by code`)
const person = async (phone, role, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: role, p_name: name })
  return as(await user('91' + phone))
}
const fleet = await person('9811400041', 'fleet_coordinator', 'Faisal')
const priya = await person('9811400042', 'assistant_store_manager', 'Priya')
const picker = await person('9811400043', 'store_staff', 'Kiran')
const [item] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3C' } })
const act = (who, order, action, p = {}) => who('ops_order_action', { p_order: order, p_action: action, p_reason: 'Rider stuck in traffic', p })

test('store people see only their own store\'s riders, whatever store they ask for', async () => {
  const f = await fleet('ops_fleet', { p_store: hinjewadi.id })
  assert.ok(f.riders.length > 0)
  assert.ok(f.riders.every((r) => r.store === 'PNQ-BAN-01'))
  assert.deepEqual(f.stores.map((s) => s.code), ['PNQ-BAN-01'])
  assert.ok((await priya('ops_fleet')).riders.some((r) => r.user_id === samId), 'assistant managers can look')
  await fails(picker('ops_fleet'), 'NOT_ALLOWED')
  assert.ok((await admin('ops_fleet')).riders.some((r) => r.user_id === adityaId), 'ops still see every store')
})

test('the store manager and fleet coordinator give and take their riders; other steps stay with ops', async () => {
  const order = (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                 p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  await fails(act(fleet, order, 'assign', { rider_id: adityaId }), 'RIDER_NOT_FOUND')
  await fails(act(priya, order, 'assign', { rider_id: samId }), 'NOT_ALLOWED')
  await act(fleet, order, 'assign', { rider_id: samId })
  assert.equal((await sql('select rider_id from deliveries where order_id = $1', [order]))[0].rider_id, samId)
  await act(manager, order, 'unassign')
  assert.equal((await sql('select rider_id from deliveries where order_id = $1', [order]))[0].rider_id, null)
  await fails(act(fleet, order, 'cancel'), 'NOT_ALLOWED')
  const [hjwOrder] = await sql(`select id from orders where store_id = $1 limit 1`, [hinjewadi.id])
  if (hjwOrder) await fails(act(fleet, hjwOrder.id, 'unassign'), 'ORDER_NOT_FOUND')
})

test('SOS: the fleet coordinator answers their own riders; closing it stays with the central desk', async () => {
  const sos = await sam('rider_sos', { p_kind: 'accident', p_lat: 18.565, p_lng: 73.791, p_note: 'Fell near Baner road' })
  const open = (await fleet('ops_fleet')).incidents
  assert.equal(open.length, 1)
  await fails(priya('ops_ack_incident', { p_incident: open[0].id }), 'NOT_ALLOWED')
  const ack = await fleet('ops_ack_incident', { p_incident: open[0].id })
  assert.equal(ack.status, 'acknowledged')
  assert.equal(ack.acknowledged_by, 'Faisal')
  await fails(fleet('ops_resolve_incident', { p_incident: open[0].id, p_note: 'ok' }), 'NOT_ALLOWED')
  assert.ok(sos)
})

test('skips and back-at-store for their own riders only', async () => {
  const skips = await fleet('ops_rider_skips')
  assert.ok(skips.riders.every((r) => r.store === 'PNQ-BAN-01'))
  await fleet('ops_waive_skips', { p_rider: samId })
  await fails(fleet('ops_waive_skips', { p_rider: adityaId }), 'RIDER_NOT_FOUND')
  await fails(manager('ops_waive_skips', { p_rider: samId }), 'NOT_ALLOWED')

  await sql(`update rider_profiles set returning_since = now(), last_location = _point(18.60, 73.80) where user_id = $1`, [samId])
  const after = await fleet('store_rider_back', { p_rider: samId })
  assert.notEqual(after.riders.find((r) => r.user_id === samId).state, 'returning', 'back, and no longer far from the store')
  await fails(fleet('store_rider_back', { p_rider: adityaId }), 'RIDER_NOT_FOUND')
})

test('fleet coordinators and assistant managers take rider cash at the counter', async () => {
  assert.ok(Array.isArray(await fleet('store_rider_cash')))
  assert.ok(Array.isArray(await priya('store_rider_cash')))
  await fails(fleet('store_take_cash', { p_rider: samId, p_amount: 100 }), 'BAD_AMOUNT')
  await fails(fleet('store_take_cash', { p_rider: adityaId, p_amount: 100 }), 'RIDER_NOT_FOUND')
})

test('today\'s numbers, and tracking a rider live, for their own store only', async () => {
  const order = (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                 p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  const before = await fleet('store_orders_today')
  await customer('cancel_order', { p_order: order })
  const after = await fleet('store_orders_today')
  assert.equal(after.cancelled_by_customer, before.cancelled_by_customer + 1)
  assert.equal(after.undelivered, before.undelivered - 1)
  await fails(picker('store_rider_track', { p_rider: samId }), 'NOT_ALLOWED')
  await fails(fleet('store_rider_track', { p_rider: adityaId }), 'RIDER_NOT_FOUND')

  await sam('rider_set_online', { p_online: true, p_lat: 18.559, p_lng: 73.7868 })
  const next = (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  await act(fleet, next, 'assign', { rider_id: samId })
  const t = await fleet('store_rider_track', { p_rider: samId })
  assert.equal(t.online, true)
  assert.equal(t.store.name, 'Vestra Baner')
  assert.deepEqual(t.orders.map((o) => [o.delivery, o.lat]), [['assigned', 18.562]])
  assert.deepEqual(t.route, [])
  const row = (await fleet('store_board')).orders.find((o) => o.id === next)
  assert.equal(row.rider.id, samId)
  assert.ok(row.km > 0 && row.km < 5, `${row.km} km`)
})

test('the lists behind the numbers, and an order\'s details for the store team', async () => {
  const today = await fleet('store_orders_today')
  const lists = {}
  for (const v of ['delivered', 'undelivered', 'late', 'cancelled_by_customer']) lists[v] = await fleet('store_order_list', { p_view: v })
  assert.equal(lists.undelivered.length, today.undelivered)
  assert.equal(lists.cancelled_by_customer.length, today.cancelled_by_customer)
  assert.equal(lists.delivered.length, today.delivered)
  await fails(fleet('store_order_list', { p_view: 'everything' }), 'BAD_VIEW')
  await fails(picker('store_order_list', { p_view: 'late' }), 'NOT_ALLOWED')

  const o = lists.undelivered.find((x) => x.rider === 'Sameer Shaikh') ?? lists.undelivered[0]
  const d = await fleet('store_order_detail', { p_order: o.id })
  assert.equal(d.order_no, o.order_no)
  assert.equal(d.customer.phone, '919811100093')
  assert.equal(d.items[0].title, 'Liquid Eyeliner')
  assert.equal(d.subtotal + d.delivery_fee + d.surge_fee - d.discount, d.total)
  assert.ok(!('otp' in d) && !JSON.stringify(d).includes('"otp"'), 'no delivery code')
  const [hjw] = await sql(`select id from orders where store_id = $1 limit 1`, [hinjewadi.id])
  if (hjw) await fails(fleet('store_order_detail', { p_order: hjw.id }), 'ORDER_NOT_FOUND')
})
