// Ride-time rings (migrations 174, 175): ops replace a store's rings; a pin's ring is the smallest holding it (outside
// every ring: the largest); rider delivery pays the ring's fee and minutes; no rings: everything as before.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

// No night window and no peak shrink here (geo_modes tests those): the time of day must not matter.
await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)
await sql(`update app_config set value = '50' where key = 'peak_shrink_pressure'`)
const admin = as(await user('919000000001'))
const me = as(await user('919811190101'))
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
// A point p metres east of the Baner store, and a circle of r metres around the store, as GeoJSON.
const east = async (m) => (await sql(`select _lat(p) as lat, _lng(p) as lng
  from (select st_project(location, $2::float8, radians(90))::geography as p from stores where id = $1) x`, [ban.id, m]))[0]
const circle = async (r) => (await sql(`select st_asgeojson(st_buffer(location, $2::float8)::geometry)::jsonb as g
  from stores where id = $1`, [ban.id, r]))[0].g
const home = async (m, flat) => me('save_address', { p: { ...(await east(m)), flat } })
const near = await home(1000, 'A1')    // inside the 8-minute ring
const mid = await home(2000, 'A2')     // inside the 10-minute ring
const edge = await home(2800, 'A3')    // in the zone, outside every ring: counts as the largest (12)
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]
const quote = (a) => me('quote_order', { p_address: a.id, p_items: bag })
const rings = async () => [
  { minutes: 8, area: await circle(1200), fee_add: 0, eta_add: 0 },
  { minutes: 10, area: await circle(2200), fee_add: 1000, eta_add: 2 },
  { minutes: 12, area: await circle(2600), fee_add: 2000, eta_add: 4 },
]

let before
let midBefore
test('with no rings, quotes and addresses are as before (new keys say nothing)', async () => {
  before = await quote(edge)
  midBefore = await service('_address_json', { p_id: mid.id })
  assert.equal(before.ring_min, null)
  assert.equal(before.area_fee, 0)
  assert.equal(before.rain_fee, 0)
  assert.equal(before.cod_allowed, true)
  assert.equal(before.area_reason, null)
  assert.equal(before.delivery_fee, 2900)
  const a = await service('_address_json', { p_id: edge.id })
  assert.equal(a.serviceable, true)
  assert.equal(a.ring_min, null)
  assert.equal(a.area_reason, null)
})

test('only ops read and replace rings; bad rings are refused', async () => {
  const good = await rings()
  await fails(me('ops_save_store_rings', { p_store: ban.id, p_rings: good }), 'NOT_ALLOWED')
  await fails(me('ops_store_rings', { p_store: ban.id }), 'NOT_ALLOWED')
  await fails(admin('ops_save_store_rings', { p_store: ban.id, p_rings: [{ ...good[0], minutes: 4 }] }), 'BAD_RING')
  await fails(admin('ops_save_store_rings', { p_store: ban.id, p_rings: [{ ...good[0], minutes: 8.5 }] }), 'BAD_RING')
  await fails(admin('ops_save_store_rings', { p_store: ban.id, p_rings: [good[0], good[0]] }), 'BAD_RING')
  await fails(admin('ops_save_store_rings', { p_store: ban.id, p_rings: [{ ...good[1], fee_add: -1 }] }), 'BAD_RING')
  await fails(admin('ops_save_store_rings', { p_store: ban.id, p_rings: [{ ...good[0], area: { type: 'Point', coordinates: [73.7, 18.5] } }] }), 'BAD_AREA')
  await fails(admin('ops_save_store_rings', { p_store: near.id, p_rings: good }), 'STORE_NOT_FOUND')
  const saved = await admin('ops_save_store_rings', { p_store: ban.id, p_rings: [good[2], good[0], good[1]] })
  assert.deepEqual(saved.map((r) => r.minutes), [8, 10, 12], 'smallest first')
  assert.equal(saved[1].fee_add, 1000)
  assert.equal(saved[0].area.type, 'Polygon')
  const replaced = await admin('ops_save_store_rings', { p_store: ban.id, p_rings: [good[0]] })
  assert.equal(replaced.length, 1, 'a save replaces every ring')
  await admin('ops_save_store_rings', { p_store: ban.id, p_rings: good })
})

test('a pin pays its ring: the smallest ring holding it, or the largest when outside every ring', async () => {
  const q8 = await quote(near)
  const q10 = await quote(mid)
  const q12 = await quote(edge)
  assert.deepEqual([q8.ring_min, q10.ring_min, q12.ring_min], [8, 10, 12])
  assert.deepEqual([q8.area_fee, q10.area_fee, q12.area_fee], [0, 1000, 2000])
  assert.equal(q10.delivery_fee, 2900 + 1000)
  assert.equal(q12.delivery_fee, 2900 + 2000)
  assert.equal(q12.total, before.total + 2000)
  assert.equal(q12.eta_min, before.eta_min + 4, 'the ring adds its minutes')
  assert.equal(q12.express_eta_min, before.express_eta_min + 4)
  const a = await service('_address_json', { p_id: mid.id })
  assert.equal(a.ring_min, 10)
  assert.equal(a.eta_min, midBefore.eta_min + 2, 'address ETA counts the ring too')
  const p = await east(2000)
  const s = await me('serviceability', { p_lat: p.lat, p_lng: p.lng })
  assert.equal(s.ring_min, 10)
  assert.equal(s.area_fee, 1000)
})

test('the ring fee is charged when delivery is free, and the order keeps it', async () => {
  await sql(`update zones set free_delivery_above = 0 where store_id = $1`, [ban.id])
  const q = await quote(mid)
  assert.equal(q.delivery_fee, 1000, 'free delivery, ring fee still due')
  const o = await me('place_order', { p_address: mid.id, p_items: bag, p_mode: 'rider', p_try_at_door: false,
                                      p_payment: 'pay_at_door', p_expected_total: q.total })
  assert.equal(o.total, q.total)
  const [{ delivery_fee }] = await sql('select delivery_fee from orders where id = $1', [o.order_id])
  assert.equal(Number(delivery_fee), 1000)
  await sql(`update zones set free_delivery_above = 99900 where store_id = $1`, [ban.id])
})

test('removing every ring brings the old quote back', async () => {
  assert.deepEqual(await admin('ops_save_store_rings', { p_store: ban.id, p_rings: [] }), [])
  const q = await quote(edge)
  assert.equal(q.total, before.total)
  assert.equal(q.eta_min, before.eta_min)
  assert.equal(q.ring_min, null)
})
