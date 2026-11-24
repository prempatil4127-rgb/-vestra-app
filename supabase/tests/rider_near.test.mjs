// "Almost there" (migration 153): a rider ping within near_push_m of a picked-up delivery's drop tells that customer
// once (kind rider_near, live topic rider_near); never before pickup, never from further away; per drop on a trip.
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
const samId = await user('919000000004')
const sam = as(samId)
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)

let n = 0
const order = async ([lat, lng]) => {
  n += 1
  const id = await user(`9198111020${String(n).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat, lng, flat: `${n}C` } })
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  return { id: o, customer: id }
}
const pickUp = async (o) => {
  await sql(`update orders set status = 'out_for_delivery' where id = $1`, [o.id])
  await sql(`update deliveries set status = 'picked_up', picked_at = now(), rider_id = $2, offered_to = null
             where order_id = $1`, [o.id, samId])
}
const notes = async (o) => (await sql(`select data from notifications where user_id = $1 and kind = 'rider_near'`,
                                      [o.customer])).map((x) => x.data.order_id)
const ping = (lat, lng) => sam('rider_ping', { p_lat: lat, p_lng: lng })
let first

test('not before pickup, even at the door', async () => {
  await sam('rider_set_online', { p_online: true, ...STORE })
  first = await order(DROP)
  await sam('rider_accept', { p_order: first.id })
  await ping(...DROP)
  assert.deepEqual(await notes(first), [])
})

test('not from outside the radius', async () => {
  await pickUp(first)
  await ping(STORE.p_lat, STORE.p_lng)
  await ping(DROP[0], DROP[1] - 0.0060) // about 630 m away
  assert.deepEqual(await notes(first), [])
})

test('once inside the radius, with a live event; never twice', async () => {
  await ping(DROP[0], DROP[1] - 0.0030) // about 320 m away
  assert.deepEqual(await notes(first), [first.id])
  const [{ near }] = await sql('select near_notified_at is not null as near from deliveries where order_id = $1', [first.id])
  assert.equal(near, true)
  assert.deepEqual((await sql(`select user_id from live_events where topic = 'rider_near' and ref = $1`, [first.id]))
    .map((r) => r.user_id), [first.customer])
  await ping(DROP[0], DROP[1] - 0.0010)
  await ping(...DROP)
  assert.deepEqual(await notes(first), [first.id])
})

test('a trip: only the drop that is near', async () => {
  const second = await order(DROP2)
  const third = await order(DROP)
  await sql(`update deliveries set status = 'cancelled', offered_to = null where order_id = $1`, [first.id])
  await pickUp(second)
  await pickUp(third)
  await ping(DROP2[0] - 0.0020, DROP2[1]) // about 220 m from the second drop, 2 km from the third
  assert.deepEqual([await notes(second), await notes(third)], [[second.id], []])
  await ping(...DROP)
  assert.deepEqual([await notes(second), await notes(third)], [[second.id], [third.id]])
})

test('near_push_m is a whole number of metres from 100 to 3000, set by ops only', async () => {
  const admin = as(await user('919000000001'))
  for (const bad of [50, 3001, 250.5, 'far']) {
    await fails(admin('ops_set_config', { p_key: 'near_push_m', p_value: bad }), 'BAD_SETTING')
  }
  await admin('ops_set_config', { p_key: 'near_push_m', p_value: 800 })
  await fails(sam('ops_set_config', { p_key: 'near_push_m', p_value: 800 }), 'NOT_ALLOWED')

  // The ping uses the new radius: 630 m away now counts.
  await sql(`update deliveries set status = 'cancelled' where status in ('pending', 'offered', 'assigned', 'picked_up')`)
  const o = await order(DROP)
  await pickUp(o)
  await ping(DROP[0], DROP[1] - 0.0060)
  assert.deepEqual(await notes(o), [o.id])
  await sql(`update deliveries set status = 'cancelled' where order_id = $1`, [o.id])
})

test('a combined pair (same customer, same door) gets one notice', async () => {
  const first = await order(DROP)
  const [{ address_id: addressId }] = await sql('select address_id from orders where id = $1', [first.id])
  const second = (await as(first.customer)('place_order', { p_address: addressId, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  await pickUp(first)
  await pickUp({ id: second })
  await sql('update deliveries set combined_with = $1 where order_id = $2', [first.id, second])
  await ping(...DROP)
  assert.deepEqual(await notes(first), [first.id], 'one notice, for the first order')
  const flags = await sql('select near_notified_at is not null as near from deliveries where order_id = any ($1)',
                          [[first.id, second]])
  assert.deepEqual(flags.map((f) => f.near), [true, true], 'both marked, so neither is sent later')
})
