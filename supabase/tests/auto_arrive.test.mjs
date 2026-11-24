// Auto "arrived" (migration 165): 3 rider pings in a row within arrive_drop_m of the trip's next drop (nearest to the
// store first) mark it arrived exactly as the rider's tap does (order status, rider_arrived notice, live event). Fewer
// pings or a drive past do nothing, it never moves backwards or twice, the tap is idempotent, settings are respected.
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

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = [18.5590, 73.8068] // about 2.1 km east of the store
const DROP2 = [18.5730, 73.7868] // about 1.6 km north
const NEAR = [DROP[0], DROP[1] - 0.0004] // about 42 m from DROP
const OUT = [DROP[0], DROP[1] - 0.0010] // about 105 m from DROP
const ON_WAY = [DROP[0], DROP[1] - 0.0014] // about 150 m before DROP, on the way from the store
const samId = await user('919000000004')
const sam = as(samId)
const admin = as(await user('919000000001'))
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])

let n = 0
const order = async ([lat, lng]) => {
  n += 1
  const id = await user(`9198111030${String(n).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat, lng, flat: `${n}D` } })
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  return { id: o, customer: id }
}
const pickUp = async (o) => {
  await sql(`update orders set status = 'out_for_delivery' where id = $1`, [o.id])
  await sql(`update deliveries set status = 'picked_up', picked_at = now(), rider_id = $2, offered_to = null
             where order_id = $1`, [o.id, samId])
}
const state = async (o) => {
  const [r] = await sql(`select o.status as o, d.status as d, d.arrived_at is not null as at from orders o
                         join deliveries d on d.order_id = o.id where o.id = $1`, [o.id])
  return `${r.o}/${r.d}/${r.at}`
}
const arrivedNotes = async (o) => (await sql(`select count(*)::int as n from notifications where user_id = $1
                                              and kind = 'rider_arrived'`, [o.customer]))[0].n
const ping = (lat, lng) => sam('rider_ping', { p_lat: lat, p_lng: lng })
const clear = () => sql(`update deliveries set status = 'cancelled', offered_to = null
                         where status in ('pending', 'offered', 'assigned', 'picked_up', 'arrived')`)
const pings = async (n, at) => { for (let i = 0; i < n; i++) await ping(...at) }
const deliver = (o) => sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [o.id])
let first

test('2 pings inside do nothing; the 3rd in a row marks it arrived like the tap', async () => {
  await sam('rider_set_online', { p_online: true, ...STORE })
  first = await order(DROP)
  await pickUp(first)
  await ping(...OUT)
  await pings(2, NEAR)
  assert.equal(await state(first), 'out_for_delivery/picked_up/false', '10 s inside is not enough')
  await sql('delete from live_events')
  await ping(...DROP)
  assert.equal(await state(first), 'arrived/arrived/true')
  assert.equal(await arrivedNotes(first), 1)
  assert.deepEqual((await sql(`select distinct user_id from live_events where topic = 'order' and ref = $1`, [first.id]))
    .map((r) => r.user_id).sort(), [first.customer, samId].sort())
})

test('idempotent and forward only: more pings change nothing; the tap after it just returns the jobs', async () => {
  await pings(3, DROP)
  await ping(STORE.p_lat, STORE.p_lng)
  assert.equal(await state(first), 'arrived/arrived/true')
  const jobs = await sam('rider_arrived', { p_order: first.id, p_lat: DROP[0], p_lng: DROP[1] })
  assert.equal(jobs.active.find((j) => j.order_id === first.id).delivery_status, 'arrived')
  assert.equal(await arrivedNotes(first), 1, 'no second notice')
  await deliver(first)
  await fails(sam('rider_arrived', { p_order: first.id }), 'BAD_STATUS')
})

test('a ping outside resets the count', async () => {
  await clear()
  const o = await order(DROP)
  await pickUp(o)
  await pings(2, NEAR)
  await ping(...OUT)
  await pings(2, NEAR)
  assert.equal(await state(o), 'out_for_delivery/picked_up/false')
  await ping(...NEAR)
  assert.equal(await state(o), 'arrived/arrived/true')
})

test('the manual tap still works before the geofence fires', async () => {
  await clear()
  const o = await order(DROP)
  await pickUp(o)
  await ping(...NEAR)
  await sam('rider_arrived', { p_order: o.id, p_lat: NEAR[0], p_lng: NEAR[1] })
  assert.equal(await state(o), 'arrived/arrived/true')
  await pings(3, NEAR)
  assert.equal(await arrivedNotes(o), 1)
})

test('a trip with two drops close together: only the next drop counts; driving past it does nothing', async () => {
  await clear()
  const far = await order(DROP)
  const next = await order(ON_WAY) // nearer the store: the trip's next drop
  await pickUp(far)
  await pickUp(next)
  await pings(2, ON_WAY) // passing by
  await pings(3, DROP) // the rider went to the far drop first
  assert.equal(await state(next), 'out_for_delivery/picked_up/false', 'passed by, not 3 pings')
  assert.equal(await state(far), 'out_for_delivery/picked_up/false', 'not the next drop: left to the tap')
  await sam('rider_arrived', { p_order: far.id, p_lat: DROP[0], p_lng: DROP[1] })
  await pings(3, ON_WAY)
  assert.equal(await state(next), 'out_for_delivery/picked_up/false', 'still at the other door of the trip')
  await deliver(far)
  await pings(3, ON_WAY)
  assert.equal(await state(next), 'arrived/arrived/true')
})

test('a drop outside arrival_radius_m (the check on the tap) is left to the rider, with no error', async () => {
  await clear()
  await sql(`update app_config set value = '30' where key = 'arrival_radius_m'`)
  const o = await order(DROP)
  await pickUp(o)
  await pings(4, NEAR) // 42 m: inside arrive_drop_m, outside the 30 m tap check
  assert.equal(await state(o), 'out_for_delivery/picked_up/false')
  await pings(3, DROP)
  assert.equal(await state(o), 'arrived/arrived/true')
  await sql(`update app_config set value = '500' where key = 'arrival_radius_m'`)
})

test('arrive_drop_m: 0 turns it off; a wider circle counts further out', async () => {
  for (const bad of [-1, 301, 50.5, 'near']) {
    await fails(admin('ops_set_config', { p_key: 'arrive_drop_m', p_value: bad }), 'BAD_SETTING')
  }
  await fails(sam('ops_set_config', { p_key: 'arrive_drop_m', p_value: 0 }), 'NOT_ALLOWED')

  await clear()
  await admin('ops_set_config', { p_key: 'arrive_drop_m', p_value: 0 })
  const off = await order(DROP)
  await pickUp(off)
  await pings(4, DROP)
  assert.equal(await state(off), 'out_for_delivery/picked_up/false')

  await clear()
  await admin('ops_set_config', { p_key: 'arrive_drop_m', p_value: 150 })
  const wide = await order(DROP)
  await pickUp(wide)
  await pings(3, OUT)
  assert.equal(await state(wide), 'arrived/arrived/true')
})

test('only riders can ping, and only their own delivery can be marked', async () => {
  await fails(admin('rider_ping', { p_lat: DROP[0], p_lng: DROP[1] }), 'NOT_ALLOWED')
  await fails(sam('rider_arrived', { p_order: (await order(DROP)).id }), 'JOB_NOT_FOUND')
})
