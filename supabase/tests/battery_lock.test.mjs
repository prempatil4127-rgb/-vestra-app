// Battery lock (migration 172): at rider_offline_battery (12%) a rider goes offline (after the trip they're on) and
// can't take orders or go online again until the phone reaches rider_online_battery (20%).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code, hint) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  if (hint) assert.equal(e.hint, hint)
  return true
})

const STORE = [18.5590, 73.7868]
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])
const admin = as(await user('919000000001'))

let riders = 0
// An approved, online rider at (lat, lng) with battery unknown.
const rider = async (lat = STORE[0], lng = STORE[1]) => {
  riders += 1
  const id = await user(`9198111049${String(riders).padStart(2, '0')}`)
  await sql(`update profiles set role = 'rider', full_name = $2 where id = $1`, [id, `Rider ${riders}`])
  await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id, is_online, last_seen_at, last_location, fleet)
             select $1, 'approved', id, true, now(), _point($2, $3), 'own' from stores where code = 'PNQ-BAN-01'`, [id, lat, lng])
  return id
}
let customers = 0
const order = async () => {
  customers += 1
  const id = await user(`9198111048${String(customers).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: `${customers}F` } })
  return (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
}
const reset = () => db.exec(`update rider_profiles set is_online = false;
                         update deliveries set status = 'cancelled', offered_to = null where status in ('pending', 'offered')`)
const ping = (r, battery) => as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: battery })
const me = async (r) => (await sql(`select is_online, battery_locked_at is not null as locked,
                                    exists (select 1 from rider_sessions s where s.rider_id = user_id and ended_at is null) as session
                                    from rider_profiles where user_id = $1`, [r]))[0]
const notes = async (r) => (await sql(`select title, body, data from notifications where user_id = $1 and kind = 'battery_offline'
                                       order by created_at`, [r]))
const offeredTo = async (o) => (await sql('select offered_to from deliveries where order_id = $1', [o]))[0].offered_to

test('idle at 12%: offline at once, told so, and an open offer goes to the next rider without counting as a pass', async () => {
  await reset()
  const a = await rider()
  const o = await order()
  assert.equal(await offeredTo(o), a)
  const b = await rider(STORE[0] + 0.0030, STORE[1])
  await ping(a, 12)
  assert.deepEqual(await me(a), { is_online: false, locked: true, session: false })
  assert.deepEqual(await notes(a), [{ title: 'Battery at 12%: you\'re offline', body: 'Charge to 20% to go online.',
                                      data: { after_trip: false } }])
  assert.equal((await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'low_battery'`,
                          [a]))[0].n, 0, 'the lock\'s notice replaces the 15% one')
  assert.equal(await offeredTo(o), b)
  assert.equal((await sql(`select count(*)::int as n from order_events where kind = 'rider_passed' and data ->> 'rider_id' = $1`,
                          [a]))[0].n, 0)
  const jobs = await as(a)('rider_jobs')
  assert.deepEqual([jobs.online, jobs.battery_locked, jobs.online_battery], [false, true, 20])
})

test('mid-trip at 12%: keeps the trip, gets no new orders, goes offline once the trip is done; told once', async () => {
  await reset()
  const a = await rider()
  const o = await order()
  await as(a)('rider_accept', { p_order: o })
  await ping(a, 12)
  await ping(a, 11)
  assert.deepEqual(await me(a), { is_online: true, locked: true, session: true })
  assert.deepEqual((await notes(a)).map((n) => [n.title, n.data.after_trip]), [['Battery at 12%: offline after this trip', true]])
  // A new order (even one that could join the trip) is not offered to a locked rider.
  const next = await order()
  assert.equal(await offeredTo(next), null)
  assert.notEqual((await sql('select rider_id from deliveries where order_id = $1', [next]))[0].rider_id, a)
  assert.equal((await sql(`select _free_riders(id) as f from stores where code = 'PNQ-BAN-01'`))[0].f, 0)
  await sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [o])
  await sql('update rider_profiles set returning_since = null where user_id = $1', [a])
  await ping(a, 11)
  assert.deepEqual(await me(a), { is_online: false, locked: true, session: false })
  assert.equal((await notes(a)).length, 1)
})

let locked
test('locked: going online under 20% (or with the battery unknown) is refused with BATTERY_LOW', async () => {
  await reset()
  locked = await rider()
  await ping(locked, 10)
  await fails(as(locked)('rider_set_online', { p_online: true, p_battery: 15 }), 'BATTERY_LOW',
              'Charge your phone to 20% to go online. It\'s at 15%.')
  await fails(as(locked)('rider_set_online', { p_online: true }), 'BATTERY_LOW', 'Charge your phone to 20% to go online.')
  await ping(locked, 19)
  assert.equal((await me(locked)).locked, true, '19% is not enough')
  assert.equal((await me(locked)).is_online, false)
})

test('at 20% going online works and clears the lock', async () => {
  const jobs = await as(locked)('rider_set_online', { p_online: true, p_lat: STORE[0], p_lng: STORE[1], p_battery: 20 })
  assert.deepEqual([jobs.online, jobs.battery_locked], [true, false])
  assert.deepEqual(await me(locked), { is_online: true, locked: false, session: true })
})

test('a ping at 20% or more also clears the lock', async () => {
  await reset()
  const r = await rider()
  await ping(r, 12)
  await ping(r, 25)
  assert.equal((await me(r)).locked, false)
})

test('not locked: going online at 12% or under is refused too; over it is fine', async () => {
  await reset()
  const r = await rider()
  await sql('update rider_profiles set is_online = false where user_id = $1', [r])
  await fails(as(r)('rider_set_online', { p_online: true, p_battery: 10 }), 'BATTERY_LOW',
              'Charge your phone to 20% to go online. It\'s at 10%.')
  const jobs = await as(r)('rider_set_online', { p_online: true, p_battery: 13 })
  assert.equal(jobs.online, true)
  assert.equal((await me(r)).locked, false)
})

test('an unknown battery never locks or blocks', async () => {
  await reset()
  const r = await rider()
  await as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1] })
  await ping(r, 150) // out of range: unknown
  assert.deepEqual(await me(r), { is_online: true, locked: false, session: true })
  await sql('update rider_profiles set is_online = false where user_id = $1', [r])
  assert.equal((await as(r)('rider_set_online', { p_online: true })).online, true)
  assert.equal(await offeredTo(await order()), r)
})

test('settings: offline 0 to 50 (0 = off), online 0 to 100, never under the offline value; ops only', async () => {
  for (const [key, bad] of [['rider_offline_battery', 51], ['rider_offline_battery', -1], ['rider_offline_battery', 12.5],
                            ['rider_online_battery', 101], ['rider_online_battery', 'full'],
                            ['rider_offline_battery', 25], ['rider_online_battery', 10]]) {
    await fails(admin('ops_set_config', { p_key: key, p_value: bad }), 'BAD_SETTING')
  }
  await fails(as(await rider())('ops_set_config', { p_key: 'rider_online_battery', p_value: 30 }), 'NOT_ALLOWED')
  await admin('ops_set_config', { p_key: 'rider_online_battery', p_value: 30 })
  await admin('ops_set_config', { p_key: 'rider_offline_battery', p_value: 25 })
  await admin('ops_set_config', { p_key: 'rider_offline_battery', p_value: 0 })
  await reset()
  const r = await rider()
  await ping(r, 3)
  assert.deepEqual(await me(r), { is_online: true, locked: false, session: true }, '0 turns the lock off')
  await admin('ops_set_config', { p_key: 'rider_offline_battery', p_value: 12 })
  await admin('ops_set_config', { p_key: 'rider_online_battery', p_value: 20 })
})
