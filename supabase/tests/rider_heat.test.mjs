// Rider busy map and busy alerts (migration 162): an approved rider sees their own store's rider orders of the last
// hour as ~1 km geohash cells (never an address) and the store's busy level; a busy store tells its offline approved
// riders to come online (kind store_busy), at most once per rider per 2 hours, from the minute load check.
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

const [baner] = await sql(`select id, name from stores where code = 'PNQ-BAN-01'`)
const [hinj] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)

const samId = await user('919000000004') // the seeded Baner rider, approved
const sam = as(samId)
const rider = async (phone, store, kyc = 'approved', online = false) => {
  const id = await user(phone)
  await sql(`update profiles set role = 'rider' where id = $1`, [id])
  await sql(`insert into rider_profiles (user_id, home_store_id, kyc_status, is_online, last_seen_at) values ($1, $2, $3, $4, now())`,
    [id, store, kyc, online])
  return id
}
const ravi = await rider('919811103701', baner.id)                   // Baner, offline
const newbie = await rider('919811103702', baner.id, 'pending')      // Baner, documents pending
const hinjRider = await rider('919811103703', hinj.id)               // Hinjewadi, offline
const staff = as(await user('919000000003'))

const SPOTS = [[18.5600, 73.7900], [18.5601, 73.7901], [18.5590, 73.8068], [18.5610, 73.7880], [18.5620, 73.7870], [18.5630, 73.7860]]
let n = 0
const order = async ([lat, lng]) => {
  n += 1
  const who = as(await user(`9198111036${String(n).padStart(2, '0')}`))
  const a = await who('save_address', { p: { lat, lng, flat: `${n}A` } })
  return (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
}
const cell = async ([lat, lng]) => (await sql(`select st_geohash(st_setsrid(st_makepoint($2, $1), 4326), 6) as gh`, [lat, lng]))[0].gh
const busyNotes = async (uid) => sql(`select title, data from notifications where user_id = $1 and kind = 'store_busy'`, [uid])
const allBusy = async () => (await sql(`select count(*)::int as n from notifications where kind = 'store_busy'`))[0].n
// Runs the minute load check; returns how many busy alerts it sent.
const loadCheck = async () => {
  const before = await allBusy()
  await sql('select store_load_check()')
  return { busy_alerts: (await allBusy()) - before }
}

test('a quiet store sends no alert', async () => {
  const r = await loadCheck()
  assert.equal(r.busy_alerts, 0)
  assert.deepEqual(await busyNotes(samId), [])
})

test('the map: own store, last hour, coarse cells only, with the busy level', async () => {
  for (const s of SPOTS.slice(0, 3)) await order(s)
  const old = await order(SPOTS[3])
  await sql(`update orders set placed_at = now() - interval '61 minutes' where id = $1`, [old])
  const cancelled = await order(SPOTS[4])
  await sql(`update orders set status = 'cancelled' where id = $1`, [cancelled])
  const elsewhere = await order(SPOTS[5])
  await sql(`update orders set store_id = $2, status = 'delivered' where id = $1`, [elsewhere, hinj.id])

  const r = await sam('rider_demand_heat', {})
  assert.equal(r.store.id, baner.id)
  assert.equal(r.precision, 6)
  const want = {}
  for (const s of SPOTS.slice(0, 3)) { const g = await cell(s); want[g] = (want[g] ?? 0) + 1 }
  assert.deepEqual(Object.fromEntries(r.cells.map((c) => [c.gh, c.orders])), want, 'only the 3 live Baner orders')
  for (const c of r.cells) {
    assert.equal(c.gh.length, 6)
    assert.deepEqual(Object.keys(c).sort(), ['gh', 'lat', 'lng', 'orders'])
    const [centre] = await sql(`select st_y(p) as lat, st_x(p) as lng from (select st_pointfromgeohash($1) as p) x`, [c.gh])
    assert.deepEqual([c.lat, c.lng], [centre.lat, centre.lng], 'the cell centre, not an address')
    assert.ok(!SPOTS.some(([lat, lng]) => lat === c.lat && lng === c.lng))
  }
  // 4 orders wait for a rider (the old one too, the cancelled and Hinjewadi ones don't), no rider is free
  assert.deepEqual(r.busy, { waiting: 4, free_riders: 0, pressure: 4, busy: true })
})

test('a busy store tells its offline approved riders, once per 2 hours', async () => {
  const online = await rider('919811103704', baner.id, 'approved', true) // free, but 1 rider for 4 orders
  assert.equal((await sam('rider_demand_heat', {})).busy.free_riders, 1)
  const r = await loadCheck()
  assert.equal(r.busy_alerts, 2)
  assert.deepEqual(await busyNotes(samId), [{ title: `Busy at ${baner.name}: come online`, data: { store_id: baner.id } }])
  assert.equal((await busyNotes(ravi)).length, 1)
  for (const uid of [online, newbie, hinjRider]) assert.deepEqual(await busyNotes(uid), [], 'online, pending or another store')

  assert.equal((await loadCheck()).busy_alerts, 0, 'throttled')
  assert.equal((await busyNotes(samId)).length, 1)

  await sql(`update notifications set created_at = now() - interval '121 minutes' where user_id = $1 and kind = 'store_busy'`, [samId])
  assert.equal((await loadCheck()).busy_alerts, 1, 'after 2 hours, again (Ravi was told recently)')
  assert.equal((await busyNotes(samId)).length, 2)
})

test('permissions: approved riders only', async () => {
  await fails(as(newbie)('rider_demand_heat', {}), 'KYC_PENDING')
  await fails(staff('rider_demand_heat', {}), 'NOT_ALLOWED')
  await fails(as(await user('919811103799'))('rider_demand_heat', {}), 'NOT_ALLOWED')
  const h = await as(hinjRider)('rider_demand_heat', {})
  assert.equal(h.store.id, hinj.id)
  assert.equal(h.cells.reduce((s, c) => s + c.orders, 0), 1, 'Hinjewadi sees only its own order')
})
