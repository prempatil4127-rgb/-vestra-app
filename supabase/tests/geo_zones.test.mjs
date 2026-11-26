// Hexagon zones and heat points (migration 173): ops save a zone as H3 cells plus their outline; hexagons and painted
// squares never both stay on a zone; demand points come rounded to 3 decimals and counted.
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
const me = as(await user('919811190401'))
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
// A square around (lat, lng), d degrees a side, as GeoJSON.
const square = (lat, lng, d = 0.01) => ({ type: 'Polygon', coordinates: [[
  [lng - d, lat - d], [lng + d, lat - d], [lng + d, lat + d], [lng - d, lat + d], [lng - d, lat - d]]] })
const h3 = ['8a60145b0c97fff', '8a60145b0c9ffff', '8a60145b0c87fff']
const zone = (p) => admin('ops_save_zone_hex', { p: { store_id: ban.id, name: 'Hex test', h3, area: square(18.56, 73.79), ...p } })

let z
test('only ops save hexagon zones; bad ones are refused', async () => {
  await fails(me('ops_save_zone_hex', { p: { store_id: ban.id, name: 'x', h3, area: square(18.56, 73.79) } }), 'NOT_ALLOWED')
  await fails(zone({ h3: [] }), 'NO_CELLS')
  await fails(zone({ h3: ['not-a-cell'] }), 'BAD_CELL')
  await fails(zone({ area: { type: 'Point', coordinates: [73.79, 18.56] } }), 'BAD_AREA')
  await fails(zone({ area: { type: 'MultiPolygon', coordinates: [square(18.56, 73.79).coordinates, square(18.60, 73.85).coordinates] } }),
              'ZONE_NOT_CONNECTED')
  await fails(zone({ store_id: null }), 'STORE_REQUIRED')
  await fails(zone({ name: '' }), 'NAME_REQUIRED')
  await fails(zone({ zone_id: ban.id }), 'ZONE_NOT_FOUND')
  await fails(me('ops_heat_points'), 'NOT_ALLOWED')
})

test('a hexagon zone keeps its cells, and a one-piece MultiPolygon is fine', async () => {
  z = await zone({ area: { type: 'MultiPolygon', coordinates: [square(18.56, 73.79).coordinates] }, delivery_fee: 1900 })
  assert.equal(z.cells, 3)
  assert.equal(z.delivery_fee, 1900)
  assert.equal(z.area.type, 'Polygon')
  const c = await admin('ops_zone_cells', { p_zone: z.id })
  assert.deepEqual(new Set(c.h3), new Set(h3))
  assert.ok(c.cells.length > 0, 'the squares inside are still worked out for the old planner')
  const again = await zone({ zone_id: z.id, h3: [h3[0]] })
  assert.equal(again.cells, 1)
  assert.equal(again.id, z.id)
})

test('painting squares clears the hexagons, and saving hexagons clears the squares', async () => {
  await admin('ops_save_zone_cells', { p: { id: z.id, cells: ['tek3d', 'tek3e'] } })
  let [row] = await sql('select h3_cells, geohashes from zones where id = $1', [z.id])
  assert.equal(row.h3_cells, null)
  assert.deepEqual(row.geohashes.sort(), ['tek3d', 'tek3e'])
  await zone({ zone_id: z.id })
  ;[row] = await sql('select h3_cells, geohashes from zones where id = $1', [z.id])
  assert.equal(row.geohashes, null)
  assert.equal(row.h3_cells.length, 3)
  // Drawing a new shape any other way drops the hexagons; saving the same shape back keeps them.
  const same = (await admin('ops_zones')).find((x) => x.id === z.id).area
  await admin('ops_save_zone', { p: { id: z.id, area: same, is_active: false } })
  assert.equal((await sql('select h3_cells from zones where id = $1', [z.id]))[0].h3_cells.length, 3)
  await admin('ops_save_zone', { p: { id: z.id, area: square(18.57, 73.80) } })
  assert.equal((await sql('select h3_cells from zones where id = $1', [z.id]))[0].h3_cells, null)
  await sql('delete from zones where id = $1', [z.id])
})

test('heat points: addresses (served or outside) and orders, rounded to ~110 m and counted', async () => {
  const a = as(await user('919811190402'))
  const b = as(await user('919811190403'))
  await a('save_address', { p: { lat: 18.56211, lng: 73.79012, flat: '1' } })
  await b('save_address', { p: { lat: 18.56249, lng: 73.78961, flat: '2' } })   // rounds to the same point
  await b('save_address', { p: { lat: 19.2, lng: 72.9, flat: '3' } })           // Mumbai: we don't deliver there
  const pts = await admin('ops_heat_points', { p_days: 30 })
  const at = (lat, lng, kind) => pts.find((p) => p.lat === lat && p.lng === lng && p.kind === kind)
  assert.equal(at(18.562, 73.79, 'address')?.w, 2)
  assert.equal(at(19.2, 72.9, 'outside')?.w, 1)
  for (const p of pts) assert.equal(Math.round(p.lat * 1000) / 1000, p.lat, 'three decimals at most')
  assert.ok(!pts.some((p) => p.kind === 'order'), 'no orders yet')
  const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
  await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
  const home = await me('save_address', { p: { lat: 18.5621, lng: 73.7899, flat: '4' } })
  await me('place_order', { p_address: home.id, p_items: [{ sku_id: sku.id, qty: 1 }], p_mode: 'rider', p_try_at_door: false,
                            p_payment: 'pay_at_door' })
  const orders = (await admin('ops_heat_points')).filter((p) => p.kind === 'order')
  assert.deepEqual(orders, [{ lat: 18.562, lng: 73.79, kind: 'order', w: 1 }])
})
