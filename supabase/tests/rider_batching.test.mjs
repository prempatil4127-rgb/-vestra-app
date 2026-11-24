// Rider batching: with no rider free, a new order from the same store whose drop is near is offered to a rider still at
// the store, as one trip, when every order still arrives in time; never more than batch_max_orders, never to a rider
// who has left, and a free rider always comes first. Accepting is checked again under the rider's row lock.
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
const samId = await user('919000000004')
const sam = as(samId)
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])

let n = 0
// A new shopper's order to (lat, lng); returns the order id.
const order = async (lat, lng) => {
  n += 1
  const who = as(await user(`9198111015${String(n).padStart(2, '0')}`))
  const a = await who('save_address', { p: { lat, lng, flat: `${n}A` } })
  return (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
}
const delivery = async (o) => (await sql('select status, rider_id, offered_to from deliveries where order_id = $1', [o]))[0]
const NEAR = [18.5620, 73.7900]
const NEAR2 = [18.5625, 73.7905]
const FAR = [18.5590, 73.8068] // about 1.8 km from NEAR, still in the zone
const drop = (o) => sql(`update deliveries set status = 'cancelled', rider_id = null, offered_to = null where order_id = $1`, [o])
let first

test('a near order joins the busy rider\'s trip as an offer; they see two jobs', async () => {
  await sam('rider_set_online', { p_online: true, ...STORE })
  first = await order(...NEAR)
  await sam('rider_accept', { p_order: first })
  const second = await order(...NEAR2)
  assert.deepEqual(await delivery(second), { status: 'offered', rider_id: null, offered_to: samId })
  const [note] = await sql(`select title, data from notifications where user_id = $1 order by created_at desc limit 1`, [samId])
  assert.match(note.title, /^Add to your trip/)
  assert.equal(note.data.batch, true)
  const jobs = await sam('rider_jobs', {})
  assert.equal(jobs.offer.order_id, second)
  const after = await sam('rider_accept', { p_order: second })
  assert.deepEqual(after.active.map((j) => j.order_id).sort(), [first, second].sort())
  assert.equal((await delivery(second)).rider_id, samId)

  const third = await order(...NEAR)
  assert.equal((await delivery(third)).status, 'pending', 'two is the most on one trip')
  await drop(second)
  await drop(third)
})

test('not when the drop is too far', async () => {
  const far = await order(...FAR)
  assert.equal((await delivery(far)).status, 'pending')
  await drop(far)
})

test('not when an order would arrive late; yes again when it can make it', async () => {
  await sql(`update orders set eta_at = now() + interval '1 minute' where id = $1`, [first])
  const o = await order(...NEAR2)
  assert.equal((await delivery(o)).status, 'pending', 'the first order would be late')
  await sql(`update orders set eta_at = now() + interval '30 minutes' where id = $1`, [first])
  await sql(`select _redispatch(null)`)
  assert.equal((await delivery(o)).offered_to, samId)
  await drop(o)
})

test('not once the rider has left the store', async () => {
  await sql(`update deliveries set status = 'picked_up' where order_id = $1`, [first])
  const o = await order(...NEAR2)
  assert.equal((await delivery(o)).status, 'pending')
  await sql(`update deliveries set status = 'assigned' where order_id = $1`, [first])
  await drop(o)
})

test('batch_max_orders 1 turns batching off', async () => {
  await sql(`update app_config set value = '1' where key = 'batch_max_orders'`)
  const o = await order(...NEAR2)
  assert.equal((await delivery(o)).status, 'pending')
  await sql(`update app_config set value = '2' where key = 'batch_max_orders'`)
  await drop(o)
})

test('a free rider comes first', async () => {
  const otherId = await user('919811101599')
  await sql(`insert into profiles (id, role, full_name) values ($1, 'rider', 'Free Rider') on conflict (id) do update set role = 'rider'`, [otherId])
  await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id, is_online, last_seen_at, last_location)
             select $1, 'approved', id, true, now(), location from stores where code = 'PNQ-BAN-01'
             on conflict (user_id) do update set kyc_status = 'approved', home_store_id = excluded.home_store_id,
                                                 is_online = true, last_seen_at = now(), last_location = excluded.last_location`, [otherId])
  const o = await order(...NEAR2)
  assert.equal((await delivery(o)).offered_to, otherId)
  // Nobody else may take it: the offer is the free rider's.
  await fails(sam('rider_accept', { p_order: o }), 'OFFER_EXPIRED')
  assert.equal((await delivery(o)).rider_id, null)
  await drop(o)
  await sql(`update rider_profiles set is_online = false where user_id = $1`, [otherId])
})

test('accepting never goes over the most per trip', async () => {
  const o = await order(...NEAR2)
  await sam('rider_accept', { p_order: o })
  const extra = await order(...NEAR)
  assert.equal((await delivery(extra)).status, 'pending')
  // Even an offer that slipped through is refused at accept.
  await sql(`update deliveries set status = 'offered', offered_to = $1, offer_expires_at = now() + interval '20 seconds'
             where order_id = $2`, [samId, extra])
  await fails(sam('rider_accept', { p_order: extra }), 'BATCH_FULL')
  assert.equal((await delivery(extra)).rider_id, null)
  assert.equal((await sql(`select count(*)::int as n from deliveries where rider_id = $1 and status = 'assigned'`, [samId]))[0].n, 2)

  // Returning to the store only after the last drop of the trip.
  await sql(`update deliveries set status = 'delivered' where order_id = $1`, [first])
  assert.equal((await sql('select returning_since from rider_profiles where user_id = $1', [samId]))[0].returning_since, null)
  await sql(`update deliveries set status = 'delivered' where order_id = $1`, [o])
  assert.notEqual((await sql('select returning_since from rider_profiles where user_id = $1', [samId]))[0].returning_since, null)
})

test('the new settings are checked', async () => {
  const admin = as(await user('919000000001'))
  await fails(admin('ops_set_config', { p_key: 'batch_max_orders', p_value: 9 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'batch_max_drop_km', p_value: 'far' }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'restock_cover_days', p_value: 0 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'substitute_wait_s', p_value: 5 }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'batch_max_drop_km', p_value: 2.5 })
  await fails(sam('ops_set_config', { p_key: 'batch_max_orders', p_value: 3 }), 'NOT_ALLOWED')
})

test('a trip\'s jobs come in drop order, nearest to the store first, not the order they were accepted in', async () => {
  await sql(`update deliveries set status = 'cancelled', offered_to = null where offered_to = $1 and status = 'offered'`, [samId])
  await sql('update rider_profiles set returning_since = null where user_id = $1', [samId])
  const far = await order(...NEAR2)   // about 545 m from the store, accepted first
  await sam('rider_accept', { p_order: far })
  const near = await order(...NEAR)   // about 480 m, joins as a batch
  assert.equal((await delivery(near)).offered_to, samId)
  const jobs = await sam('rider_accept', { p_order: near })
  assert.deepEqual(jobs.active.map((j) => j.order_id), [near, far])
})
