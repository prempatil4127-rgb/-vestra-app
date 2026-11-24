// Fair rider choice and rating the rider (migration 152): within the hard priorities (on shift, own fleet first) free
// riders are ranked by one score: distance, idle time, 7-day acceptance and rating; new riders are not penalised.
// Customers rate the rider of their own delivered rider orders once; riders and ops see the average.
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
const adminId = await user('919000000001')

let riders = 0
// A free rider at (lat, lng), online for idleMin minutes with no offers yet.
const rider = async (lat, lng, idleMin = 0, fleet = 'own') => {
  riders += 1
  const id = await user(`9198111019${String(riders).padStart(2, '0')}`)
  await sql(`update profiles set role = 'rider', full_name = $2 where id = $1`, [id, `Rider ${riders}`])
  await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id, is_online, last_seen_at, last_location, fleet, partner)
             select $1, 'approved', id, true, now(), _point($2, $3), $4, case when $4 = '3pl' then 'Porter' end
             from stores where code = 'PNQ-BAN-01'
             on conflict (user_id) do update set kyc_status = 'approved', home_store_id = excluded.home_store_id,
               is_online = true, last_seen_at = now(), last_location = excluded.last_location, fleet = excluded.fleet,
               partner = excluded.partner`, [id, lat, lng, fleet])
  await sql(`update rider_sessions set started_at = now() - make_interval(mins => $2) where rider_id = $1 and ended_at is null`,
            [id, idleMin])
  return id
}
let customers = 0
const order = async () => {
  customers += 1
  const id = await user(`9198111018${String(customers).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: `${customers}B` } })
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  return { id: o, customer: id, as: who }
}
const offeredTo = async (o) => (await sql('select offered_to from deliveries where order_id = $1', [o.id]))[0].offered_to
const score = async (r) => (await sql(`select _rider_score($1, location) as s from stores where code = 'PNQ-BAN-01'`, [r]))[0].s
// Each test starts with nobody else free and nothing waiting.
const reset = () => db.exec(`update rider_profiles set is_online = false;
                         update deliveries set status = 'cancelled', offered_to = null where status in ('pending', 'offered')`)
const history = async (r, offered, passed) => {
  const [{ id }] = await sql('select id from orders limit 1')
  for (let i = 0; i < offered; i++) {
    await sql(`insert into order_events (order_id, at, kind, data) values ($1, now() - interval '1 day', 'rider_offered', $2)`,
              [id, { rider_id: r }])
  }
  for (let i = 0; i < passed; i++) {
    await sql(`insert into order_events (order_id, at, kind, data) values ($1, now() - interval '1 day', 'rider_passed', $2)`,
              [id, { rider_id: r, reason: 'declined' }])
  }
}
// Orders to hang ratings on, placed while no rider is online (so no offer touches the riders under test).
const pool = []
for (let i = 0; i < 9; i++) pool.push(await order())
await sql(`update deliveries set status = 'cancelled' where status in ('pending', 'offered')`)
const stars = async (r, ...ratings) => {
  for (const s of ratings) {
    const o = pool.pop()
    await sql('insert into rider_ratings (order_id, rider_id, customer_id, rating) values ($1, $2, $3, $4)', [o.id, r, o.customer, s])
  }
}

test('all else equal, the closer rider gets the offer', async () => {
  await reset()
  const far = await rider(STORE[0] + 0.0045, STORE[1], 5)
  const near = await rider(STORE[0] + 0.0010, STORE[1], 5)
  assert.equal(await offeredTo(await order()), near)
  assert.ok(await score(near) > await score(far))
})

test('a rider idle for 20 minutes beats one slightly closer who just started', async () => {
  await reset()
  const fresh = await rider(...STORE, 0)
  const idle = await rider(STORE[0] + 0.0018, STORE[1], 20)
  assert.ok(await score(idle) > await score(fresh))
  assert.equal(await offeredTo(await order()), idle)
  assert.ok(await score(idle) < await score(fresh), 'an offer resets idle time, so the next one goes round')
})

test('a low acceptance rate or a low rating demotes; a new rider is not penalised', async () => {
  await reset()
  const skipper = await rider(...STORE, 5)
  const fresh = await rider(...STORE, 5)
  await history(skipper, 6, 5)
  assert.equal(await offeredTo(await order()), fresh)

  await reset()
  const lowRated = await rider(...STORE, 5)
  const fresh2 = await rider(...STORE, 5)
  await stars(lowRated, 1, 2, 1)
  assert.equal(await offeredTo(await order()), fresh2)

  // Same place and idle time: no data scores the same as a perfect record, and above an average one.
  await reset()
  const newbie = await rider(...STORE, 25) // idle past the 20-minute cap, so idle time can't differ
  const star = await rider(...STORE, 25)
  const average = await rider(...STORE, 25)
  await history(star, 5, 0)
  await stars(star, 5, 5, 5)
  await history(average, 10, 2)
  await stars(average, 4, 4, 5)
  assert.ok(Math.abs(await score(newbie) - await score(star)) < 1e-9)
  assert.ok(await score(newbie) > await score(average))
})

test('the hard priorities still come first: an own rider before a closer, idler 3PL rider', async () => {
  await reset()
  const partner = await rider(...STORE, 20, '3pl')
  const own = await rider(STORE[0] + 0.0045, STORE[1], 0)
  assert.equal(await offeredTo(await order()), own)
  assert.ok(await score(partner) > await score(own))
})

let delivered
let riderId
test('the customer rates the rider of a delivered order once; riders and ops see the average', async () => {
  await reset()
  riderId = await rider(...STORE, 5)
  delivered = await order()
  await as(riderId)('rider_accept', { p_order: delivered.id })
  assert.equal((await delivered.as('order_detail', { p_order: delivered.id })).can_rate_rider, false)
  await fails(delivered.as('rate_rider', { p_order: delivered.id, p_rating: 5 }), 'NOT_DELIVERED')
  await sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [delivered.id])
  await sql(`update orders set status = 'delivered', delivered_at = now() where id = $1`, [delivered.id])
  assert.equal((await delivered.as('order_detail', { p_order: delivered.id })).can_rate_rider, true)

  for (const bad of [0, 6, null]) {
    await fails(delivered.as('rate_rider', { p_order: delivered.id, p_rating: bad }), 'BAD_RATING')
  }
  await fails(delivered.as('rate_rider', { p_order: delivered.id, p_rating: 4, p_note: 'x'.repeat(201) }), 'NOTE_TOO_LONG')
  const saved = await delivered.as('rate_rider', { p_order: delivered.id, p_rating: 4, p_note: '  Polite and quick  ' })
  assert.deepEqual(saved, { order_id: delivered.id, rating: 4, note: 'Polite and quick' })
  await fails(delivered.as('rate_rider', { p_order: delivered.id, p_rating: 5 }), 'ALREADY_RATED')
  const detail = await delivered.as('order_detail', { p_order: delivered.id })
  assert.deepEqual([detail.rider_rating, detail.can_rate_rider], [4, false])

  assert.deepEqual((await as(riderId)('rider_jobs')).rating, { avg: 4, count: 1 })
  const ops = await as(adminId)('ops_riders')
  assert.deepEqual(ops.find((r) => r.user_id === riderId).rating, { avg: 4, count: 1 })
  assert.ok(ops.some((r) => r.rating === null), 'no ratings yet: null')
})

test('only the order\'s customer can rate, and drone orders have no rider', async () => {
  const stranger = await order()
  await fails(stranger.as('rate_rider', { p_order: delivered.id, p_rating: 1 }), 'ORDER_NOT_FOUND')
  await fails(as(riderId)('rate_rider', { p_order: delivered.id, p_rating: 5 }), 'ORDER_NOT_FOUND')
  await fails(as(riderId)('ops_riders'), 'NOT_ALLOWED')

  const drone = await order()
  await sql(`update deliveries set mode = 'drone', status = 'delivered', rider_id = $2 where order_id = $1`, [drone.id, riderId])
  await fails(drone.as('rate_rider', { p_order: drone.id, p_rating: 5 }), 'NO_RIDER')
  assert.equal((await drone.as('order_detail', { p_order: drone.id })).can_rate_rider, false)
  assert.equal((await sql('select count(*)::int as n from rider_ratings where rider_id = $1', [riderId]))[0].n, 1)
})
