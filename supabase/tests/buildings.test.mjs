// What the pin is on (migration 186): an approved society first, else the smallest building holding the point, else
// the nearest building within 15 m, else nothing; OpenStreetMap data carries its credit.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const admin = as(await user('919000000001'))
const me = as(await user('919811197001'))
// A square m metres a side around (lat, lng), as GeoJSON.
const square = (lat, lng, m) => {
  const dLat = m / 2 / 111320
  const dLng = m / 2 / (111320 * Math.cos((lat * Math.PI) / 180))
  return { type: 'Polygon', coordinates: [[[lng - dLng, lat - dLat], [lng + dLng, lat - dLat], [lng + dLng, lat + dLat],
                                           [lng - dLng, lat + dLat], [lng - dLng, lat - dLat]]] }
}
const building = (osm, lat, lng, m, name = null) => sql(
  `insert into buildings (osm_id, name, kind, area) values ($1, $2, 'apartments', st_setsrid(st_geomfromgeojson($3), 4326)::geography)`,
  [osm, name, JSON.stringify(square(lat, lng, m))])
// A point m metres east of (lat, lng).
const east = (lat, lng, m) => ({ lat, lng: lng + m / (111320 * Math.cos((lat * Math.PI) / 180)) })
const at = (p) => me('building_at', { p_lat: p.lat, p_lng: p.lng })

const B = { lat: 18.5480, lng: 73.7760 }
await building('way/1', B.lat, B.lng, 80, 'Big Block')
await building('way/2', B.lat, B.lng, 20, 'Inner Wing')

test('the smallest building holding the pin, with the OpenStreetMap credit', async () => {
  const b = await at(B)
  assert.deepEqual([b.name, b.source, b.credit], ['Inner Wing', 'building', '© OpenStreetMap contributors'])
  assert.equal(b.area.type, 'Polygon')
  assert.equal((await at(east(B.lat, B.lng, 25))).name, 'Big Block', 'outside the inner wing, inside the block')
})

test('the nearest building within 15 m; nothing farther', async () => {
  const b = await at(east(B.lat, B.lng, 40 + 10))  // 10 m past the block's east wall
  assert.equal(b.name, 'Big Block')
  assert.equal(await at(east(B.lat, B.lng, 40 + 30)), null, '30 m away: nothing')
})

test('an approved society comes first; a suggested one does not count', async () => {
  const soc = await admin('ops_save_society', { p: { name: 'Lake Towers', area: square(B.lat, B.lng, 300), status: 'suggested' } })
  assert.equal((await at(B)).source, 'building')
  await admin('ops_save_society', { p: { id: soc.id, status: 'approved' } })
  const s = await at(B)
  assert.deepEqual([s.name, s.source, s.credit], ['Lake Towers', 'society', null])
  // A society imported from OpenStreetMap carries the credit.
  const O = { lat: 18.5440, lng: 73.7700 }
  await admin('ops_import_societies', { p: { type: 'FeatureCollection', features: [
    { type: 'Feature', properties: { osm_id: 'way/99', name: 'Hill View' }, geometry: square(O.lat, O.lng, 200) }] } })
  const [osm] = (await admin('ops_societies', { p_status: 'suggested' })).filter((x) => x.osm_id === 'way/99')
  await admin('ops_save_society', { p: { id: osm.id, status: 'approved' } })
  assert.deepEqual([(await at(O)).source, (await at(O)).credit], ['society', '© OpenStreetMap contributors'])
})

test('signed-in users only; nothing at all far from everything', async () => {
  await assert.rejects(rpc(db, { role: 'anon' }, 'building_at', { p_lat: B.lat, p_lng: B.lng }), (e) => e.status === 403)
  assert.equal(await at({ lat: 19.5, lng: 74.5 }), null)
})

test('within 15 m and no farther; the nearer of two buildings wins', async () => {
  // Its own block, away from the societies drawn above: its east wall is 40 m east of C.
  const C = { lat: 18.5300, lng: 73.7600 }
  await building('way/10', C.lat, C.lng, 80, 'South Block')
  assert.equal((await at(east(C.lat, C.lng, 40 + 14))).name, 'South Block', '14 m away')
  assert.equal(await at(east(C.lat, C.lng, 40 + 16)), null, '16 m away')
  // A hut whose west wall is 12 m east of a point 14 m east of the block: the hut is nearer.
  const p = east(C.lat, C.lng, 40 + 14)
  const hut = east(p.lat, p.lng, 12 + 5)
  await building('way/11', hut.lat, hut.lng, 10, 'East Hut')
  assert.equal((await at(p)).name, 'East Hut')
})
