// Societies, ops side (migrations 176, 177): draw, approve and reject; gates and towers; suggestions from saved
// addresses and from an OpenStreetMap file; ops only.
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
const me = as(await user('919811191001'))
// A square around (lat, lng), d degrees from the centre to each side (0.001 is about 110 m).
const square = (lat, lng, d = 0.001) => ({ type: 'Polygon', coordinates: [[
  [lng - d, lat - d], [lng + d, lat - d], [lng + d, lat + d], [lng - d, lat + d], [lng - d, lat - d]]] })
const c = { lat: 18.565, lng: 73.795 }  // Baner
// Seed addresses already inside the test square.
const [{ seeded }] = await sql(`select count(*)::int as seeded from addresses
  where st_covers(st_setsrid(st_geomfromgeojson($1), 4326)::geography, location)`, [JSON.stringify(square(c.lat, c.lng))])

let soc
test('only ops draw societies; bad ones are refused', async () => {
  await fails(me('ops_save_society', { p: { name: 'X', area: square(c.lat, c.lng) } }), 'NOT_ALLOWED')
  await fails(me('ops_societies'), 'NOT_ALLOWED')
  await fails(admin('ops_save_society', { p: { name: ' ', area: square(c.lat, c.lng) } }), 'NAME_REQUIRED')
  await fails(admin('ops_save_society', { p: { name: 'X', area: { type: 'Point', coordinates: [c.lng, c.lat] } } }), 'BAD_AREA')
  await fails(admin('ops_save_society', { p: { name: 'X', area: square(c.lat, c.lng), rules: 'nope' } }), 'BAD_RULES')
  await fails(admin('ops_save_society', { p: { name: 'X', area: square(c.lat, c.lng), rules_note: 'x'.repeat(201) } }), 'NOTE_TOO_LONG')
  await fails(admin('ops_save_society', { p: { name: 'X', area: square(c.lat, c.lng), status: 'maybe' } }), 'BAD_STATUS')
  soc = await admin('ops_save_society', { p: { name: 'Sunrise Heights', aliases: ['Sunrise', ' ', 'Sunrise'],
                                               area: square(c.lat, c.lng), rules: 'meet_at_gate',
                                               rules_note: 'Security keeps parcels at the gate.' } })
  assert.equal(soc.status, 'approved', 'ops-drawn societies start approved')
  assert.equal(soc.source, 'ops')
  assert.deepEqual(soc.aliases, ['Sunrise'])
  assert.equal(soc.rules, 'meet_at_gate')
  assert.equal(soc.area.type, 'Polygon')
  assert.deepEqual([soc.gates, soc.towers, soc.addresses], [[], [], seeded])
})

test('gates and towers: inside or on the edge; one main gate; tower names unique', async () => {
  await fails(me('ops_save_gate', { p: { society_id: soc.id, name: 'G', lat: c.lat, lng: c.lng } }), 'NOT_ALLOWED')
  await fails(admin('ops_save_gate', { p: { society_id: me.id, name: 'G', lat: c.lat, lng: c.lng } }), 'SOCIETY_NOT_FOUND')
  await fails(admin('ops_save_gate', { p: { society_id: soc.id, name: '', lat: c.lat, lng: c.lng } }), 'NAME_REQUIRED')
  await fails(admin('ops_save_gate', { p: { society_id: soc.id, name: 'G' } }), 'BAD_POINT')
  await fails(admin('ops_save_gate', { p: { society_id: soc.id, name: 'G', lat: c.lat + 0.01, lng: c.lng } }), 'GATE_FAR')
  let s = await admin('ops_save_gate', { p: { society_id: soc.id, name: 'Gate 1', lat: c.lat - 0.001, lng: c.lng, is_main: true } })
  s = await admin('ops_save_gate', { p: { society_id: soc.id, name: 'Gate 2', lat: c.lat + 0.001, lng: c.lng, is_main: true,
                                          note: 'Night gate' } })
  assert.deepEqual(s.gates.map((g) => [g.name, g.is_main]), [['Gate 2', true], ['Gate 1', false]], 'one main gate')
  const g1 = s.gates.find((g) => g.name === 'Gate 1')
  s = await admin('ops_delete_gate', { p_id: g1.id })
  assert.equal(s.gates.length, 1)
  await fails(admin('ops_delete_gate', { p_id: g1.id }), 'NOT_FOUND')

  s = await admin('ops_save_tower', { p: { society_id: soc.id, name: 'A Wing' } })
  s = await admin('ops_save_tower', { p: { society_id: soc.id, name: 'B Wing', lat: c.lat, lng: c.lng } })
  await fails(admin('ops_save_tower', { p: { society_id: soc.id, name: 'a wing' } }), 'TOWER_EXISTS')
  await fails(admin('ops_save_tower', { p: { society_id: soc.id, name: 'C Wing', lat: c.lat + 0.01, lng: c.lng } }), 'TOWER_FAR')
  assert.deepEqual(s.towers.map((t) => t.name), ['A Wing', 'B Wing'])
  const b = s.towers.find((t) => t.name === 'B Wing')
  s = await admin('ops_save_tower', { p: { id: b.id, name: 'B Block' } })
  assert.deepEqual(s.towers.map((t) => t.name), ['A Wing', 'B Block'])
  assert.equal((await admin('ops_delete_tower', { p_id: b.id })).towers.length, 1)
})

test('approval links the saved addresses inside; rejecting or deleting lets them go', async () => {
  const inside = await me('save_address', { p: { lat: c.lat, lng: c.lng + 0.0005, flat: '101' } })
  assert.equal(inside.society_id, soc.id, 'saved inside an approved society')
  let s = await admin('ops_save_society', { p: { id: soc.id, status: 'rejected' } })
  assert.equal(s.addresses, 0)
  assert.equal((await sql('select society_id from addresses where id = $1', [inside.id]))[0].society_id, null)
  s = await admin('ops_save_society', { p: { id: soc.id, status: 'approved' } })
  assert.equal(s.addresses, seeded + 1, 'approving links them again')
  assert.equal(s.name, 'Sunrise Heights', 'a partial save keeps the rest')
  const list = await admin('ops_delete_society', { p_id: soc.id })
  assert.ok(!list.some((x) => x.id === soc.id))
  assert.equal((await sql('select society_id from addresses where id = $1', [inside.id]))[0].society_id, null)
  await fails(admin('ops_delete_society', { p_id: soc.id }), 'NOT_FOUND')
})

test('suggestions from saved addresses: 3 or more pins with one name, once, never over an approved society', async () => {
  const names = ['Green Valley', 'green valley.', 'Green Valley', 'Blue Ridge', 'Blue Ridge']
  for (const [i, n] of names.entries()) {
    const who = as(await user(`91981119110${i}`))
    await who('save_address', { p: { lat: 18.57 + i * 0.0002, lng: 73.80, flat: String(i), society: n } })
  }
  await fails(me('ops_society_suggest'), 'NOT_ALLOWED')
  assert.equal(await admin('ops_society_suggest'), 1, 'Green Valley (3 pins); Blue Ridge has only 2')
  const [s] = await admin('ops_societies', { p_status: 'suggested' })
  assert.deepEqual([s.name, s.source, s.status], ['Green Valley', 'orders', 'suggested'])
  assert.equal(await admin('ops_society_suggest'), 0, 'not made twice')
  await admin('ops_save_society', { p: { id: s.id, status: 'rejected' } })
  assert.equal(await admin('ops_society_suggest'), 0, 'a rejected one stays rejected')
  // Over an approved society: skipped.
  await admin('ops_save_society', { p: { name: 'Ridge Park', area: square(18.5702, 73.80, 0.002) } })
  await fails(admin('ops_set_config', { p_key: 'society_suggest_min', p_value: 1 }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'society_suggest_min', p_value: 2 })
  assert.equal(await admin('ops_society_suggest'), 0, 'Blue Ridge lies inside approved Ridge Park')
})

test('suggestions cluster on the map, count shoppers, and stay society-sized', async () => {
  // society_suggest_min is 2 now (set above).
  let n = 0
  const pin = async (lat, lng, name, who) => (who ?? as(await user(`9198111920${String(++n).padStart(2, '0')}`)))(
    'save_address', { p: { lat, lng, flat: `S${n}`, society: name } })
  // The same common name in three parts of the city: no km-wide "society".
  await pin(18.52, 73.85, 'Shanti Kunj')
  await pin(18.55, 73.88, 'Shanti Kunj')
  await pin(18.58, 73.91, 'Shanti Kunj')
  // One shopper's three addresses aren't a society.
  const one = as(await user('919811192099'))
  for (let i = 0; i < 3; i++) await pin(18.53 + i * 0.0003, 73.86, 'Lone Tower', one)
  assert.equal(await admin('ops_society_suggest'), 0)
  // Two more shoppers next to one Shanti Kunj pin: that spot becomes a society, the far pins stay out of it.
  await pin(18.5203, 73.8502, 'Shanti Kunj')
  const made = await admin('ops_society_suggest')
  assert.equal(made, 1)
  const sk = (await admin('ops_societies', { p_status: 'suggested' })).find((x) => x.name === 'Shanti Kunj')
  const [{ km2 }] = await sql(`select st_area(st_setsrid(st_geomfromgeojson($1), 4326)::geography) / 1e6 as km2`,
                              [JSON.stringify(sk.area)])
  assert.ok(km2 < 0.05, `a small area (${km2} km²)`)
  // A grid of pins 250 m apart under one name: connected, but far bigger than a society.
  for (let i = 0; i < 4; i++) for (let j = 0; j < 4; j++) await pin(18.60 + i * 0.00225, 73.95 + j * 0.00237, 'Big Estate')
  assert.equal(await admin('ops_society_suggest'), 0, 'over 0.5 km²: skipped')
})

test('OpenStreetMap import: suggestions by osm_id, once; bad features skipped', async () => {
  const fc = { type: 'FeatureCollection', features: [
    { type: 'Feature', properties: { osm_id: 'way/1', name: 'Lake View' }, geometry: square(18.58, 73.78) },
    { type: 'Feature', properties: { osm_id: 'relation/2', name: 'Hill Top' },
      geometry: { type: 'MultiPolygon', coordinates: [square(18.59, 73.78, 0.002).coordinates, square(18.60, 73.78).coordinates] } },
    { type: 'Feature', properties: { osm_id: 'way/3' }, geometry: square(18.61, 73.78) },
    { type: 'Feature', properties: { osm_id: 'node/4', name: 'Point' }, geometry: { type: 'Point', coordinates: [73.78, 18.62] } },
    { type: 'Feature', properties: { osm_id: 'relation/5', name: 'Whole Suburb' }, geometry: square(18.63, 73.78, 0.01) },
    { type: 'Feature', properties: { osm_id: 'way/6', name: 'Ridge Park (OSM)' }, geometry: square(18.5702, 73.80, 0.0005) },
  ] }
  await fails(me('ops_import_societies', { p: fc }), 'NOT_ALLOWED')
  await fails(admin('ops_import_societies', { p: { type: 'Feature' } }), 'BAD_FILE')
  assert.deepEqual(await admin('ops_import_societies', { p: fc }), { added: 2, skipped: 4 },
                   'no name, a point, over 0.5 km², and one over approved Ridge Park are skipped')
  assert.deepEqual(await admin('ops_import_societies', { p: fc }), { added: 0, skipped: 6 }, 'once per osm_id')
  const osm = (await admin('ops_societies', { p_status: 'suggested' })).filter((x) => x.source === 'osm')
  assert.deepEqual(osm.map((x) => x.name).sort(), ['Hill Top', 'Lake View'])
  const hill = osm.find((x) => x.name === 'Hill Top')
  assert.equal(hill.osm_id, 'relation/2')
  assert.equal(hill.area.type, 'Polygon', 'a MultiPolygon keeps its largest part')
})

test('ops_set_config checks the rider fence settings', async () => {
  for (const [key, bad, good] of [['arrive_store_m', 10, 80], ['gate_m', 300, 40], ['wrong_spot_m', 20, 200],
                                  ['left_zone_m', 100, 2000]]) {
    await fails(admin('ops_set_config', { p_key: key, p_value: bad }), 'BAD_SETTING')
    await admin('ops_set_config', { p_key: key, p_value: good })
    assert.equal((await sql('select value from app_config where key = $1', [key]))[0].value, good)
  }
})
