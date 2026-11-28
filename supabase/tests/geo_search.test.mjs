// Society search and geocode caps (migration 187): approved societies by name or alias, nearest first with a point,
// at most 8; map_quota_take('geocode') is capped per person and overall like directions.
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
const me = as(await user('919811198001'))
const square = (lat, lng, d = 0.0008) => ({ type: 'Polygon', coordinates: [[[lng - d, lat - d], [lng + d, lat - d], [lng + d, lat + d],
                                                                             [lng - d, lat + d], [lng - d, lat - d]]] })
const society = (name, lat, lng, extra = {}) => admin('ops_save_society', { p: { name, area: square(lat, lng), ...extra } })
const search = (q, pt = {}) => me('society_search', { p_q: q, ...pt })

await society('Sunrise Heights', 18.540, 73.770, { aliases: ['SH Baner'] })
await society('Sunrise Park', 18.600, 73.850)
await society('Sunrise Valley', 18.560, 73.800, { status: 'suggested' })
await society('Moonlight Residency', 18.545, 73.775)

test('approved societies by name or alias; short words find nothing', async () => {
  const r = await search('sunrise')
  assert.deepEqual(r.map((s) => s.name).sort(), ['Sunrise Heights', 'Sunrise Park'], 'the suggested one is left out')
  assert.deepEqual(Object.keys(r[0]).sort(), ['id', 'lat', 'lng', 'name'])
  assert.ok(Math.abs(r.find((s) => s.name === 'Sunrise Heights').lat - 18.540) < 1e-4, 'the centre')
  assert.deepEqual((await search('sh baner')).map((s) => s.name), ['Sunrise Heights'], 'by alias')
  assert.deepEqual((await search('Sunrize Heigts')).map((s) => s.name)[0], 'Sunrise Heights', 'close spelling')
  assert.deepEqual(await search('s'), [])
  assert.deepEqual(await search('  '), [])
  await assert.rejects(rpc(db, { role: 'anon' }, 'society_search', { p_q: 'sunrise' }), (e) => e.status === 403)
})

test('nearest first when the map sends a point; best match first without one', async () => {
  assert.deepEqual((await search('sunrise', { p_lat: 18.599, p_lng: 73.849 })).map((s) => s.name), ['Sunrise Park', 'Sunrise Heights'])
  assert.deepEqual((await search('sunrise', { p_lat: 18.541, p_lng: 73.771 })).map((s) => s.name), ['Sunrise Heights', 'Sunrise Park'])
  const exact = await search('moonlight residency')
  assert.equal(exact[0].name, 'Moonlight Residency')
})

test('at most 8', async () => {
  for (let i = 0; i < 10; i++) await society(`Green Meadows ${i}`, 18.50 + i * 0.01, 73.90)
  assert.equal((await search('green meadows')).length, 8)
})

test('geocode is capped per person and overall; refused calls are not counted', async () => {
  await fails(me('ops_set_config', { p_key: 'mapbox_daily_geocode', p_value: 3 }), 'NOT_ALLOWED')
  await fails(admin('ops_set_config', { p_key: 'mapbox_daily_geocode', p_value: -1 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'mapbox_user_daily_geocode', p_value: 1.5 }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'mapbox_daily_geocode', p_value: 3 })
  await admin('ops_set_config', { p_key: 'mapbox_user_daily_geocode', p_value: 2 })
  const take = (who) => who('map_quota_take', { p_kind: 'geocode' })
  const b = as(await user('919811198002'))
  const c = as(await user('919811198003'))
  assert.deepEqual([await take(me), await take(me), await take(me)], [true, true, false], '2 a person')
  assert.equal(await take(b), true)
  assert.equal(await take(c), false, '3 overall')
  const [{ n }] = await sql(`select coalesce(sum(calls), 0)::int as n from map_usage_user u join profiles p on p.id = u.user_id
                             where p.phone like '%9811198003' and kind = 'geocode'`)
  assert.equal(n, 0, 'refused overall: not counted for the person')
  const [today] = await admin('ops_map_usage')
  assert.deepEqual([today.geocode, today.directions, today.isochrone], [3, 0, 0])
  await fails(me('map_quota_take', { p_kind: 'places' }), 'BAD_KIND')
})

test('a name holding the words always beats a close spelling, even one sorting first or lying nearer', async () => {
  await society('Oakwood Enclave', 18.620, 73.700)
  await society('Oakwod Annexe', 18.500, 73.900)  // a close spelling that sorts before it by name
  const plain = (await search('oakwood')).map((s) => s.name)
  assert.equal(plain[0], 'Oakwood Enclave')
  assert.ok(plain.includes('Oakwod Annexe'), 'the close spelling is still offered, lower down')
  // Eight close spellings next to the map's point, the real match far away: the real match still comes first.
  for (let i = 0; i < 8; i++) await society(`Oakwod Annexe ${i}`, 18.5005 + i * 0.002, 73.9005)
  const near = (await search('oakwood', { p_lat: 18.501, p_lng: 73.901 })).map((s) => s.name)
  assert.equal(near.length, 8)
  assert.equal(near[0], 'Oakwood Enclave')
})
