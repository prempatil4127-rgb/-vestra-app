// Smarter rider score (migrations 165-166): route history (30-day pickup-to-delivered time against the store's
// average) and battery join the score; a reported battery under rider_min_battery keeps a rider out of new offers
// (unknown never does), and the rider is told once when it drops under.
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

const STORE = [18.5590, 73.7868]
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])
const admin = as(await user('919000000001'))

let riders = 0
// A free rider at (lat, lng), online for idleMin minutes, battery unknown.
const rider = async (lat, lng, idleMin = 25) => {
  riders += 1
  const id = await user(`9198111039${String(riders).padStart(2, '0')}`)
  await sql(`update profiles set role = 'rider', full_name = $2 where id = $1`, [id, `Rider ${riders}`])
  await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id, is_online, last_seen_at, last_location, fleet)
             select $1, 'approved', id, true, now(), _point($2, $3), 'own' from stores where code = 'PNQ-BAN-01'
             on conflict (user_id) do update set kyc_status = 'approved', home_store_id = excluded.home_store_id,
               is_online = true, last_seen_at = now(), last_location = excluded.last_location, fleet = 'own'`, [id, lat, lng])
  await sql(`update rider_sessions set started_at = now() - make_interval(mins => $2) where rider_id = $1 and ended_at is null`,
            [id, idleMin])
  return id
}
let customers = 0
const order = async () => {
  customers += 1
  const id = await user(`9198111038${String(customers).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: `${customers}E` } })
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  return { id: o, customer: id }
}
const offeredTo = async (o) => (await sql('select offered_to from deliveries where order_id = $1', [o.id]))[0].offered_to
const score = async (r) => (await sql(`select _rider_score($1, location) as s from stores where code = 'PNQ-BAN-01'`, [r]))[0].s
const reset = () => db.exec(`update rider_profiles set is_online = false;
                         update deliveries set status = 'cancelled', offered_to = null where status in ('pending', 'offered')`)
// Past trips (a day ago, so idle time is unaffected) of the given minutes each, on orders placed while nobody was online.
const pool = []
for (let i = 0; i < 8; i++) pool.push(await order())
await sql(`update deliveries set status = 'cancelled' where status in ('pending', 'offered')`)
const trips = async (r, ...minutes) => {
  for (const m of minutes) {
    const o = pool.pop()
    await sql(`update deliveries set status = 'delivered', rider_id = $2, done_at = now() - interval '1 day',
               picked_at = now() - interval '1 day' - make_interval(mins => $3) where order_id = $1`, [o.id, r, m])
  }
  await sql('update rider_profiles set returning_since = null where user_id = $1', [r]) // back at the store since
}
const lowNotes = async (r) => (await sql(`select title from notifications where user_id = $1 and kind = 'low_battery'`, [r]))
  .map((x) => x.title)

test('route history: a rider faster than the store average is offered first; no history is neutral', async () => {
  await reset()
  const slow = await rider(...STORE)
  const fast = await rider(...STORE)
  const fresh = await rider(...STORE)
  await trips(slow, 30, 30, 30)
  await trips(fast, 10, 10, 10)
  // Store average 20 minutes: fast is 50% quicker on 3 trips (smoothed with 3 at the average: 25% quicker).
  const [s, f, n] = [await score(slow), await score(fast), await score(fresh)]
  assert.ok(f > n && n > s, `fast ${f} > fresh ${n} > slow ${s}`)
  assert.ok(Math.abs((f - n) - 0.10 * 0.25) < 1e-9, 'a quarter of the 10% share')
  assert.equal(await offeredTo(await order()), fast)
  await reset() // slow and fresh back online, fast stays off
  await sql('update rider_profiles set is_online = true, last_seen_at = now() where user_id = any ($1)', [[slow, fresh]])
  assert.equal(await offeredTo(await order()), fresh)
})

test('low battery keeps a rider out of new offers; unknown battery is neutral and never excludes', async () => {
  await reset()
  const low = await rider(...STORE)
  await as(low)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: 10 })
  const o = await order()
  assert.equal(await offeredTo(o), null, 'the only rider is on 10%: nobody is offered it')

  const unknown = await rider(STORE[0] + 0.0010, STORE[1]) // a bit further out
  await sql(`update deliveries set status = 'pending' where order_id = $1`, [o.id])
  await sql('select _dispatch($1)', [o.id])
  assert.equal(await offeredTo(o), unknown)

  // Same place and idle time: unknown scores as 50%, below a full phone, above a 20% one.
  await reset()
  const [a, b, c] = [await rider(...STORE), await rider(...STORE), await rider(...STORE)]
  await sql('update rider_profiles set battery = 50 where user_id = $1', [b])
  await sql('update rider_profiles set battery = 100 where user_id = $1', [c])
  assert.ok(Math.abs(await score(a) - await score(b)) < 1e-9)
  assert.ok(Math.abs(await score(c) - await score(a) - 0.025) < 1e-9)
})

test('rider_ping stores the latest battery; out-of-range or missing is unknown', async () => {
  const r = await rider(...STORE)
  const battery = async () => (await sql('select battery from rider_profiles where user_id = $1', [r]))[0].battery
  await as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: 64 })
  assert.equal(await battery(), 64)
  await as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: 150 })
  assert.equal(await battery(), null)
  await as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: 40 })
  await as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1] }) // an old app
  assert.equal(await battery(), null)
})

test('the low battery notice is sent once per drop, only while online', async () => {
  await reset()
  const r = await rider(...STORE)
  const ping = (b) => as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: b })
  await ping(30)
  await ping(14)
  await ping(13) // above the 12% lock (migration 172)
  await ping(14)
  assert.deepEqual(await lowNotes(r), ['Charge your phone: new orders paused under 15%'])
  await ping(15) // charged back to the threshold: re-armed
  await ping(13)
  assert.equal((await lowNotes(r)).length, 2)

  const off = await rider(...STORE)
  await sql('update rider_profiles set is_online = false where user_id = $1', [off])
  await as(off)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: 5 })
  assert.deepEqual(await lowNotes(off), [])
})

test('rider_min_battery: a whole number 0 to 50 set by ops; 0 turns the rule off', async () => {
  for (const bad of [-1, 51, 7.5, 'low']) {
    await fails(admin('ops_set_config', { p_key: 'rider_min_battery', p_value: bad }), 'BAD_SETTING')
  }
  await reset()
  const r = await rider(...STORE)
  await fails(as(r)('ops_set_config', { p_key: 'rider_min_battery', p_value: 0 }), 'NOT_ALLOWED')
  await admin('ops_set_config', { p_key: 'rider_min_battery', p_value: 0 })
  await as(r)('rider_ping', { p_lat: STORE[0], p_lng: STORE[1], p_battery: 13 })
  assert.equal(await offeredTo(await order()), r)
  assert.deepEqual(await lowNotes(r), [])
  await admin('ops_set_config', { p_key: 'rider_min_battery', p_value: 15 })
})

test('riders on low battery count as neither free nor online for the store load; unknown battery still counts', async () => {
  await reset()
  const load = async () => (await sql(`select _store_load(id) as l, _free_riders(id) as f from stores where code = 'PNQ-BAN-01'`))[0]
  const r = await rider(...STORE)
  await sql('update rider_profiles set battery = null where user_id = $1', [r])
  assert.deepEqual(await load(), { l: { waiting: 0, free_riders: 1, online_riders: 1, load_factor: 0 }, f: 1 })
  await sql('update rider_profiles set battery = 9 where user_id = $1', [r])
  assert.deepEqual(await load(), { l: { waiting: 0, free_riders: 0, online_riders: 0, load_factor: 0 }, f: 0 })
})
