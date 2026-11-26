// Live zone modes (migrations 174, 175): rain mode (ops or the store's own manager) adds minutes and a fee and, with
// rings, serves only the inner rings; night and peak serve only the inner rings; without rings nothing shrinks.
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

await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)  // night off until its test
const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))  // store manager, Baner
const me = as(await user('919811190201'))
const other = as(await user('919811190202'))
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
const east = async (m) => (await sql(`select _lat(p) as lat, _lng(p) as lng
  from (select st_project(location, $2::float8, radians(90))::geography as p from stores where id = $1) x`, [ban.id, m]))[0]
const circle = async (r) => (await sql(`select st_asgeojson(st_buffer(location, $2::float8)::geometry)::jsonb as g
  from stores where id = $1`, [ban.id, r]))[0].g
const near = await me('save_address', { p: { ...(await east(1000)), flat: 'B1' } })   // 8-minute ring
const mid = await me('save_address', { p: { ...(await east(2000)), flat: 'B2' } })    // 10-minute ring
const edge = await me('save_address', { p: { ...(await east(2800)), flat: 'B3' } })   // outside the rings: 12
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]
const quote = (a) => me('quote_order', { p_address: a.id, p_items: bag })
const addr = (a) => service('_address_json', { p_id: a.id })
const closed = (a, reason) => assert.rejects(quote(a), (e) => {
  assert.equal(e.message, 'NOT_SERVICEABLE', `got ${e.message}`)
  assert.equal(e.details, reason)
  assert.ok(e.hint?.length > 10, 'a plain message')
  return true
})
const setRings = async (on) => admin('ops_save_store_rings', { p_store: ban.id, p_rings: on ? [
  { minutes: 8, area: await circle(1200) }, { minutes: 10, area: await circle(2200) }, { minutes: 12, area: await circle(2600) },
] : [] })
const base = await quote(edge)

test('rain mode: ops for any store, a store manager only for their own', async () => {
  await fails(me('ops_set_rain_mode', { p_store: ban.id, p_on: true }), 'NOT_ALLOWED')
  await fails(manager('ops_set_rain_mode', { p_store: hjw.id, p_on: true }), 'NOT_ALLOWED')
  assert.deepEqual(await manager('ops_set_rain_mode', { p_store: ban.id, p_on: true }), { store_id: ban.id, rain_mode: true })
  await fails(admin('ops_set_rain_mode', { p_store: near.id, p_on: true }), 'STORE_NOT_FOUND')
  const dash = await admin('ops_dashboard')
  assert.equal(dash.stores.find((s) => s.id === ban.id).rain_mode, true)
  assert.equal(dash.stores.find((s) => s.id === hjw.id).rain_mode, false)
})

test('rain without rings: still served, with the rain minutes and fee', async () => {
  const q = await quote(edge)
  assert.equal(q.rain_fee, 1000)
  assert.equal(q.delivery_fee, base.delivery_fee + 1000)
  assert.equal(q.total, base.total + 1000)
  assert.equal(q.eta_min, base.eta_min + 5)
  assert.equal((await addr(edge)).serviceable, true)
})

test('rain with rings: only pins within rain_ring_min (10) are served', async () => {
  await setRings(true)
  const a = await addr(edge)
  assert.equal(a.serviceable, false)
  assert.equal(a.area_reason, 'rain')
  assert.equal(a.area_msg, "It's raining: we're delivering closer to the store for now.")
  await closed(edge, 'rain')
  const s = await me('serviceability', { p_lat: (await east(2800)).lat, p_lng: (await east(2800)).lng })
  assert.deepEqual([s.serviceable, s.area_reason], [false, 'rain'])
  const q = await quote(mid)
  assert.equal(q.ring_min, 10)
  assert.equal(q.rain_fee, 1000)
  assert.equal((await addr(near)).serviceable, true)
  await admin('ops_set_rain_mode', { p_store: ban.id, p_on: false })
  assert.equal((await addr(edge)).serviceable, true, 'rain off: the whole zone again')
  assert.equal((await quote(edge)).rain_fee, 0)
})

test('night: between night_from and night_to (IST) only pins within night_ring_min (8)', async () => {
  const [{ from, to }] = await sql(`select to_char(_ist(now()) - interval '1 hour', 'HH24:MI') as from,
                                           to_char(_ist(now()) + interval '1 hour', 'HH24:MI') as to`)
  await fails(admin('ops_set_config', { p_key: 'night_from', p_value: '25:00' }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'night_from', p_value: from })
  await admin('ops_set_config', { p_key: 'night_to', p_value: to })
  const a = await addr(mid)
  assert.equal(a.area_reason, 'night')
  assert.match(a.area_msg, /^We'll be back here at \d{1,2}(:\d\d)? (AM|PM)\.$/)
  await closed(edge, 'night')
  assert.equal((await addr(near)).serviceable, true, 'the inner ring is still served')
  // Outside the window: everything is served again.
  const [{ later, after }] = await sql(`select to_char(_ist(now()) + interval '2 hours', 'HH24:MI') as later,
                                               to_char(_ist(now()) + interval '3 hours', 'HH24:MI') as after`)
  await admin('ops_set_config', { p_key: 'night_from', p_value: later })
  await admin('ops_set_config', { p_key: 'night_to', p_value: after })
  assert.equal((await addr(mid)).serviceable, true)
  await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)
})

test('peak: at peak_shrink_pressure only pins within peak_ring_min (10) are served', async () => {
  assert.equal((await addr(edge)).serviceable, true, 'quiet: the whole zone')
  // One order waiting for a rider and none free: pressure 2 for the next order.
  const home = await other('save_address', { p: { ...(await east(900)), flat: 'C1' } })
  await other('place_order', { p_address: home.id, p_items: bag, p_mode: 'rider', p_try_at_door: false,
                               p_payment: 'pay_at_door' })
  const a = await addr(edge)
  assert.equal(a.area_reason, 'busy_edge')
  assert.equal(a.serviceable, false)
  await closed(edge, 'busy_edge')
  assert.equal((await addr(mid)).serviceable, true)
  await admin('ops_set_config', { p_key: 'peak_shrink_pressure', p_value: 3 })
  assert.equal((await addr(edge)).serviceable, true, 'a higher bar: not busy enough')
})

test('without rings nothing shrinks, at night or at peak', async () => {
  await setRings(false)
  await admin('ops_set_config', { p_key: 'peak_shrink_pressure', p_value: 1 })
  const [{ from, to }] = await sql(`select to_char(_ist(now()) - interval '1 hour', 'HH24:MI') as from,
                                           to_char(_ist(now()) + interval '1 hour', 'HH24:MI') as to`)
  await admin('ops_set_config', { p_key: 'night_from', p_value: from })
  await admin('ops_set_config', { p_key: 'night_to', p_value: to })
  const a = await addr(edge)
  assert.equal(a.serviceable, true)
  assert.equal(a.area_reason, null)
})

test('only ops change the mode settings, within range', async () => {
  await fails(me('ops_set_config', { p_key: 'rain_ring_min', p_value: 8 }), 'NOT_ALLOWED')
  await fails(admin('ops_set_config', { p_key: 'rain_ring_min', p_value: 40 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'rain_fee', p_value: -1 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'peak_shrink_pressure', p_value: 0 }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'rain_ring_min', p_value: 8 })
})

test('a pin outside every ring is beyond every mode limit (fees still use the largest ring)', async () => {
  await admin('ops_save_store_rings', { p_store: ban.id, p_rings: [
    { minutes: 8, area: await circle(1200) }, { minutes: 10, area: await circle(2200), fee_add: 700 }] })
  await admin('ops_set_config', { p_key: 'rain_ring_min', p_value: 10 })
  await admin('ops_set_config', { p_key: 'peak_shrink_pressure', p_value: 50 })
  await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)
  assert.equal((await quote(edge)).area_fee, 700, 'outside every ring: the largest ring for fees')
  await admin('ops_set_rain_mode', { p_store: ban.id, p_on: true })
  const a = await addr(edge)
  assert.deepEqual([a.serviceable, a.area_reason], [false, 'rain'])
  assert.equal((await addr(mid)).serviceable, true, 'inside the 10-minute ring')
  await admin('ops_set_rain_mode', { p_store: ban.id, p_on: false })
})

test('night windows that cross midnight', async () => {
  await setRings(true)
  const [{ m1, m2, p1 }] = await sql(`select to_char(_ist(now()) - interval '1 hour', 'HH24:MI') as m1,
                                             to_char(_ist(now()) - interval '2 hours', 'HH24:MI') as m2,
                                             to_char(_ist(now()) + interval '1 hour', 'HH24:MI') as p1`)
  await admin('ops_set_config', { p_key: 'night_from', p_value: m1 })  // now-1h to now-2h: the next 23 hours
  await admin('ops_set_config', { p_key: 'night_to', p_value: m2 })
  assert.equal((await addr(mid)).area_reason, 'night')
  await admin('ops_set_config', { p_key: 'night_from', p_value: p1 })  // now+1h to now-1h: all but these 2 hours
  await admin('ops_set_config', { p_key: 'night_to', p_value: m1 })
  assert.equal((await addr(mid)).serviceable, true)
  await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)
})

test('an order for when the store opens is judged at the opening, not at night now', async () => {
  await setRings(true)
  const [{ from, to, opens, closes }] = await sql(`select to_char(_ist(now()) - interval '1 hour', 'HH24:MI') as from,
      to_char(_ist(now()) + interval '1 hour', 'HH24:MI') as to,
      (_ist(now()) + interval '3 hours')::time as opens, (_ist(now()) + interval '4 hours')::time as closes`)
  await admin('ops_set_config', { p_key: 'night_from', p_value: from })
  await admin('ops_set_config', { p_key: 'night_to', p_value: to })
  await sql('update stores set opens_at = $2, closes_at = $3 where id = $1', [ban.id, opens, closes])
  try {
    const a = await addr(edge)
    assert.equal(a.serviceable, true, 'the store is closed, not the area at night')
    assert.equal(a.area_reason, null)
    assert.equal(a.store_open, false)
    assert.ok(a.next_open_at)
    const o = await me('place_order', { p_address: edge.id, p_items: bag, p_mode: 'rider', p_try_at_door: false,
                                        p_payment: 'online', p_when_open: true })
    assert.equal(o.status, 'placed', 'the outer-ring preorder goes through')
  } finally {
    await sql(`update stores set opens_at = '00:00', closes_at = '24:00' where id = $1`, [ban.id])
    await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)
  }
})

test('rain closes the outer rider ring but a drone to a pad still flies, without rain or ring fees', async () => {
  const tower = await me('save_address', { p: { lat: 18.5802, lng: 73.6932, society: 'Megapolis Sparklet', flat: 'E1' } })
  const ring = (await sql(`select st_asgeojson(st_buffer(location, 500)::geometry)::jsonb as g from stores where id = $1`,
                          [hjw.id]))[0].g
  await admin('ops_save_store_rings', { p_store: hjw.id, p_rings: [{ minutes: 8, area: ring }, ] })
  await admin('ops_set_rain_mode', { p_store: hjw.id, p_on: true })
  try {
    await closed(tower, 'rain')
    const q = await me('quote_order', { p_address: tower.id, p_items: bag, p_mode: 'drone' })
    assert.equal(q.drone_available, true)
    assert.deepEqual([q.rain_fee, q.area_fee], [0, 0])
  } finally {
    await admin('ops_set_rain_mode', { p_store: hjw.id, p_on: false })
    await admin('ops_save_store_rings', { p_store: hjw.id, p_rings: [] })
  }
})
