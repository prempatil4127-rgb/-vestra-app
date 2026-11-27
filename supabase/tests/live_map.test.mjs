// Ops live map (migration 183): stores, riders (free / offer / on trip, battery, signal, drops) and orders waiting for
// a rider; ops see every store, a store manager only their own; no customer names or phone numbers.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))  // Baner
const onTrip = await user('919000000004')         // Baner rider
const free = await user('919000000005')           // Hinjewadi rider
const offered = await user('919000000008')        // Baner rider, KYC approved below
const gone = await user('919811194009')
const shopperId = await user('919811194001')
const shopper = as(shopperId)
await sql(`update profiles set full_name = 'Asha Kulkarni' where id = $1`, [shopperId])
await sql(`update rider_profiles set kyc_status = 'approved' where user_id = $1`, [offered])
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
await sql(`update profiles set role = 'rider' where id = $1`, [gone])
await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id) values ($1, 'approved', $2)
           on conflict (user_id) do update set kyc_status = 'approved', home_store_id = $2`, [gone, ban.id])
const seen = (id, mins, online, battery) => sql(`update rider_profiles set is_online = $2, last_seen_at = now() - make_interval(mins => $3),
  last_location = _point(18.561, 73.789), battery = $4 where user_id = $1`, [id, online, mins, battery])
await seen(onTrip, 0, true, 64)
await seen(free, 0, true, 90)
await seen(offered, 10, false, 30)  // offline, seen 10 minutes ago: still on the map
await seen(gone, 120, false, 50)    // seen 2 hours ago: not on the map

const home = await shopper('save_address', { p: { lat: 18.562, lng: 73.79, flat: '5A' } })
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
const order = () => shopper('place_order', { p_address: home.id, p_items: [{ sku_id: sku.id, qty: 1 }], p_mode: 'rider',
                                            p_try_at_door: false, p_payment: 'pay_at_door' })
const o1 = await order()
const o2 = await order()
const o3 = await order()
await sql(`update deliveries set rider_id = $2, status = 'assigned', assigned_at = now(), silent_alert_at = now()
           where order_id = $1`, [o1.order_id, onTrip])
await sql(`update deliveries set offered_to = $2, status = 'offered', offer_expires_at = now() + interval '1 minute'
           where order_id = $1`, [o2.order_id, offered])

test('ops see every store, its riders and the orders waiting for one', async () => {
  const m = await admin('ops_live_map')
  assert.deepEqual(m.stores.map((s) => s.id).sort(), [ban.id, hjw.id].sort())
  const b = m.stores.find((s) => s.id === ban.id)
  assert.deepEqual(Object.keys(b).sort(), ['busy', 'id', 'lat', 'lng', 'name', 'paused', 'pressure', 'rain_mode'])
  assert.equal(typeof b.pressure, 'number')
  const by = Object.fromEntries(m.riders.map((r) => [r.id, r]))
  assert.equal(by[gone], undefined, 'seen 2 hours ago: off the map')
  assert.equal(by[free].status, 'free')
  assert.equal(by[offered].status, 'offer')
  assert.equal(by[offered].online, false)
  const r = by[onTrip]
  assert.equal(r.status, 'on_trip')
  assert.deepEqual([r.battery, r.battery_locked, r.signal_lost, r.store_id], [64, false, true, ban.id])
  assert.deepEqual(r.drops.map((d) => d.order_no), [o1.order_no])
  assert.ok(Math.abs(r.drops[0].lat - 18.562) < 1e-6 && Math.abs(r.drops[0].lng - 73.79) < 1e-6)
  assert.deepEqual(m.waiting.map((w) => w.order_no).sort(), [o2.order_no, o3.order_no].sort(), 'not yet with a rider')
  const text = JSON.stringify(m)
  assert.ok(!text.includes('Asha') && !text.includes('9811194001'), 'no customer name or phone')
})

test('a store manager sees only their own store; others are refused', async () => {
  const m = await manager('ops_live_map')
  assert.deepEqual(m.stores.map((s) => s.id), [ban.id])
  assert.ok(m.riders.every((r) => r.store_id === ban.id))
  assert.ok(!m.riders.some((r) => r.id === free))
  assert.deepEqual((await manager('ops_live_map', { p_store: ban.id })).stores.length, 1)
  await fails(manager('ops_live_map', { p_store: hjw.id }), 'NOT_ALLOWED')
  await fails(shopper('ops_live_map'), 'NOT_ALLOWED')
  await fails(as(onTrip)('ops_live_map'), 'NOT_ALLOWED')
  const one = await admin('ops_live_map', { p_store: hjw.id })
  assert.deepEqual([one.stores.length, one.riders.map((r) => r.id), one.waiting.length], [1, [free], 0])
})

test('finished drops and riders with no position yet are left out; a manager with no store is refused', async () => {
  const o4 = await order()
  await sql(`update deliveries set rider_id = $2, status = 'delivered', done_at = now() where order_id = $1`, [o4.order_id, onTrip])
  await sql(`update orders set status = 'delivered', delivered_at = now() where id = $1`, [o4.order_id])
  const nowhere = await user('919811194010')
  await sql(`update profiles set role = 'rider' where id = $1`, [nowhere])
  await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id, is_online, last_seen_at) values ($1, 'approved', $2, true, now())
             on conflict (user_id) do update set kyc_status = 'approved', home_store_id = $2, is_online = true,
             last_seen_at = now(), last_location = null`, [nowhere, ban.id])
  const m = await admin('ops_live_map')
  const r = m.riders.find((x) => x.id === onTrip)
  assert.deepEqual(r.drops.map((d) => d.order_no), [o1.order_no], 'the delivered drop is gone')
  assert.ok(!m.riders.some((x) => x.id === nowhere), 'no position, no pin')
  assert.ok(m.riders.every((x) => x.lat != null && x.lng != null))
  assert.ok(m.stores.every((x) => x.lat != null && x.lng != null))
  assert.ok(m.waiting.every((x) => x.lat != null && x.lng != null))
  const lost = await user('919811194011')
  await sql(`update profiles set role = 'store_manager', store_id = null where id = $1`, [lost])
  await fails(as(lost)('ops_live_map'), 'NOT_ALLOWED')
})
