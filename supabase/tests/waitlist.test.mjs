// Service area and waitlist (migration 184): nearby zone outlines and whether a point is served; shoppers join the
// waitlist once per ~200 m where we don't deliver; a zone that starts serving them sends one 'now_serving' each.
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
const aId = await user('919811195001')
const bId = await user('919811195002')
const cId = await user('919811195003')
const [a, b, c] = [as(aId), as(bId), as(cId)]
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const east = async (m) => (await sql(`select _lat(p) as lat, _lng(p) as lng
  from (select st_project(location, $2::float8, radians(90))::geography as p from stores where id = $1) x`, [ban.id, m]))[0]
const near = await east(1000)    // served
const out = await east(6000)     // outside the 5 km outer zone, still within 8 km of the store
const out2 = await east(6100)    // 100 m from out
const out3 = await east(6600)    // 600 m from out
const far = await east(7500)     // outside the zone we'll add
const notes = async (uid) => (await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'now_serving'`,
                                       [uid]))[0].n

test('service area: nearby outlines and whether the point is served', async () => {
  const s = await a('service_area', { p_lat: near.lat, p_lng: near.lng })
  assert.equal(s.served, true)
  assert.ok(s.areas.length >= 2 && s.areas.every((x) => x.store_id === ban.id))
  assert.equal(s.areas[0].area.type, 'Polygon')
  assert.equal(s.areas[0].store_name.length > 0, true)
  const o = await a('service_area', { p_lat: out.lat, p_lng: out.lng })
  assert.equal(o.served, false)
  assert.ok(o.areas.length > 0, 'the Baner outline is still shown nearby')
  assert.deepEqual(await a('service_area', { p_lat: 19.2, p_lng: 72.9 }), { served: false, covered: false, areas: [] })
  await assert.rejects(rpc(db, { role: 'anon' }, 'service_area', { p_lat: near.lat, p_lng: near.lng }))
})

test('the waitlist: customers only, not where we deliver, once per ~200 m', async () => {
  await fails(a('join_waitlist', { p_lat: near.lat, p_lng: near.lng }), 'ALREADY_SERVED')
  await fails(admin('join_waitlist', { p_lat: out.lat, p_lng: out.lng }), 'NOT_ALLOWED')
  assert.deepEqual(await a('join_waitlist', { p_lat: out.lat, p_lng: out.lng }), { joined: true })
  assert.deepEqual(await a('join_waitlist', { p_lat: out2.lat, p_lng: out2.lng }), { joined: false, already: true })
  assert.deepEqual(await a('join_waitlist', { p_lat: out3.lat, p_lng: out3.lng }), { joined: true }, '600 m away: a new point')
  assert.deepEqual(await b('join_waitlist', { p_lat: out2.lat, p_lng: out2.lng }), { joined: true }, 'another shopper')
  assert.deepEqual(await c('join_waitlist', { p_lat: far.lat, p_lng: far.lng }), { joined: true })
  const pts = (await admin('ops_heat_points')).filter((p) => p.kind === 'waitlist')
  assert.equal(pts.reduce((s, p) => s + p.w, 0), 4)
})

test('a zone that starts serving them tells each waitlister once', async () => {
  const d = 0.008  // a square around out and out3, short of far
  const mid = await east(6300)
  const area = { type: 'Polygon', coordinates: [[[mid.lng - d, mid.lat - d], [mid.lng + d, mid.lat - d], [mid.lng + d, mid.lat + d],
                                                  [mid.lng - d, mid.lat + d], [mid.lng - d, mid.lat - d]]] }
  const z = await admin('ops_save_zone_hex', { p: { store_id: ban.id, name: 'East edge', h3: ['8a60145b0c97fff'], area,
                                                    is_active: false } })
  assert.equal(await notes(aId), 0, 'an inactive zone serves nobody')
  await admin('ops_save_zone_hex', { p: { zone_id: z.id, h3: ['8a60145b0c97fff'], area, is_active: true } })
  assert.deepEqual([await notes(aId), await notes(bId), await notes(cId)], [1, 1, 0], 'one each, even with two points')
  const [n] = await sql(`select title, data from notifications where user_id = $1 and kind = 'now_serving'`, [aId])
  assert.equal(n.title, 'Vestra now delivers to your area')
  assert.ok(n.data.lat && n.data.lng)
  await admin('ops_save_zone_hex', { p: { zone_id: z.id, h3: ['8a60145b0c97fff'], area, delivery_fee: 3900 } })
  assert.deepEqual([await notes(aId), await notes(bId)], [1, 1], 'saving again tells nobody twice')
  assert.equal((await admin('ops_heat_points')).filter((p) => p.kind === 'waitlist').reduce((s, p) => s + p.w, 0), 1,
               'only the far point still waits')
})

test('covered points are refused even while closed for now; permanent no-delivery spots can wait but are never told', async () => {
  const sq = (p, d) => ({ type: 'Polygon', coordinates: [[[p.lng - d, p.lat - d], [p.lng + d, p.lat - d], [p.lng + d, p.lat + d],
                                                          [p.lng - d, p.lat + d], [p.lng - d, p.lat - d]]] })
  const iso = (min) => new Date(Date.now() + min * 60000).toISOString()
  // A timed closure: not served right now, but covered.
  await admin('ops_save_special_area', { p: { kind: 'no_delivery', name: 'Match day', area: sq(near, 0.002),
                                              starts_at: iso(-30), ends_at: iso(90) } })
  const s = await a('service_area', { p_lat: near.lat, p_lng: near.lng })
  assert.deepEqual([s.served, s.covered], [false, true])
  await fails(a('join_waitlist', { p_lat: near.lat, p_lng: near.lng }), 'ALREADY_SERVED')
  // A permanent no-delivery spot inside a zone: not covered, so a shopper may wait for it...
  const spot = await east(2000)
  await admin('ops_save_special_area', { p: { kind: 'no_delivery', name: 'Army area', area: sq(spot, 0.002) } })
  assert.equal((await a('service_area', { p_lat: spot.lat, p_lng: spot.lng })).covered, false)
  assert.deepEqual(await c('join_waitlist', { p_lat: spot.lat, p_lng: spot.lng }), { joined: true })
  // ...but a zone saved over it doesn't tell them we deliver there.
  const before = await notes(cId)
  await admin('ops_save_zone_hex', { p: { store_id: ban.id, name: 'Around the army area', h3: ['8a60145b0c87fff'],
                                          area: sq(spot, 0.004) } })
  assert.equal(await notes(cId), before)
})

test('at most 10 waiting places a shopper', async () => {
  const d = as(await user('919811195004'))
  for (let i = 0; i < 10; i++) {
    assert.deepEqual(await d('join_waitlist', { p_lat: 19.0 + i * 0.003, p_lng: 72.85 }), { joined: true })
  }
  await fails(d('join_waitlist', { p_lat: 19.05, p_lng: 72.85 }), 'WAITLIST_FULL')
  assert.deepEqual(await d('join_waitlist', { p_lat: 19.0, p_lng: 72.85 }), { joined: false, already: true },
                   'a point already on the list is still just "already"')
})
