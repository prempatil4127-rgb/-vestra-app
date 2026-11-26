// Coverage planner: demand per geohash cell, a zone's cells, and saving painted cells as a zone.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => e.message === code)

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const customer = as(await user('919811100031'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const ghAt = async (lat, lng, p = 7) =>
  (await sql(`select st_geohash(st_setsrid(st_makepoint($2, $1), 4326), $3) as g`, [lat, lng, p]))[0].g
// The 3x3 block of precision 7 cells around a point.
const block = async (lat, lng) => {
  const step = 180 / 131072
  const out = []
  for (const dy of [-1, 0, 1]) for (const dx of [-1, 0, 1]) out.push(await ghAt(lat + dy * step, lng + dx * step))
  return [...new Set(out)]
}

test('the heatmap counts customers per cell, including where we don\'t deliver yet', async () => {
  await customer('save_address', { p: { lat: 18.5679, lng: 73.9143, flat: '7' } })  // Viman Nagar: not served
  const heat = await admin('ops_coverage_heat', { p_precision: 6 })
  assert.equal(heat.precision, 6)
  assert.ok(heat.cells.every((c) => c.gh.length === 6))
  const vimanGh = await ghAt(18.5679, 73.9143, 6)
  const v = heat.cells.find((c) => c.gh === vimanGh)
  assert.ok(v.customers >= 1)
  assert.equal(v.unserved, v.customers, 'nobody there is inside a zone')
  const banerGh = await ghAt(18.5590, 73.7868, 6)
  assert.equal(heat.cells.find((c) => c.gh === banerGh).unserved, 0)
  await fails(manager('ops_coverage_heat'), 'NOT_ALLOWED')
})

test('a circle zone lists the cells inside it', async () => {
  const zone = (await admin('ops_zones')).find((z) => z.store === 'PNQ-BAN-01' && z.rider_eta_min === 12)
  const cells = (await admin('ops_zone_cells', { p_zone: zone.id })).cells
  // A 3 km circle is about 28 km², and a precision 7 cell about 0.022 km².
  assert.ok(cells.length > 1100 && cells.length < 1400, `${cells.length} cells`)
  assert.ok(cells.includes(await ghAt(18.5590, 73.7868)))
})

test('painted cells save as one zone, and customers there become served', async () => {
  const cells = await block(18.5679, 73.9143)
  const saved = await admin('ops_save_zone_cells', {
    p: { store_id: baner.id, name: 'Viman Nagar pilot', cells, rider_eta_min: 20, catalog_eta_min: 50 } })
  assert.equal(saved.cells, cells.length)
  assert.equal(saved.rider_eta_min, 20)
  assert.ok(saved.area_km2 > 0.15 && saved.area_km2 < 0.25, `${saved.area_km2} km²`)
  const s = await customer('serviceability', { p_lat: 18.5679, p_lng: 73.9143 })
  assert.equal(s.serviceable, true)
  assert.deepEqual((await admin('ops_zone_cells', { p_zone: saved.id })).cells.sort(), [...cells].sort())

  // Repainting replaces the area; switching the zone off keeps the cells; drawing it any other way drops them.
  const smaller = await admin('ops_save_zone_cells', { p: { id: saved.id, cells: cells.slice(0, 3) } })
  assert.equal(smaller.cells, 3)
  await admin('ops_save_zone', { p: { ...smaller, is_active: false } })
  assert.equal((await admin('ops_zone_cells', { p_zone: saved.id })).cells.length, 3)
  await sql(`update zones set area = st_buffer(area, 50) where id = $1`, [saved.id])
  assert.equal((await sql('select geohashes from zones where id = $1', [saved.id]))[0].geohashes, null)
})

test('the painted area must be one piece of valid cells', async () => {
  const a = await ghAt(18.5679, 73.9143)
  const far = await ghAt(18.5100, 73.9500)
  await fails(admin('ops_save_zone_cells', { p: { store_id: baner.id, name: 'Split', cells: [a, far] } }), 'ZONE_NOT_CONNECTED')
  await fails(admin('ops_save_zone_cells', { p: { store_id: baner.id, name: 'Bad', cells: ['te7u!!x'] } }), 'BAD_CELL')
  await fails(admin('ops_save_zone_cells', { p: { store_id: baner.id, name: 'Empty', cells: [] } }), 'NO_CELLS')
  await fails(manager('ops_save_zone_cells', { p: { store_id: baner.id, name: 'X', cells: [a] } }), 'NOT_ALLOWED')
})
