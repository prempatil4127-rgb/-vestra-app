// Societies, customer side (migrations 178, 179): society_at shows approved societies only; save_address snaps an
// address to its society and takes a tower of it; the address JSON shows the society and its main gate; ETAs add the
// society's gate-to-door minutes.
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
const me = as(await user('919811192001'))
const square = (lat, lng, d = 0.001) => ({ type: 'Polygon', coordinates: [[
  [lng - d, lat - d], [lng + d, lat - d], [lng + d, lat + d], [lng - d, lat + d], [lng - d, lat - d]]] })
const c = { lat: 18.5675, lng: 73.7975 }
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]

let soc
test('society_at shows approved societies only, with gates and towers', async () => {
  soc = await admin('ops_save_society', { p: { name: 'Palm Grove', area: square(c.lat, c.lng), status: 'suggested',
                                               rules: 'security_call', rules_note: 'Security calls you at the gate.' } })
  assert.equal(await me('society_at', { p_lat: c.lat, p_lng: c.lng }), null, 'suggested: not shown')
  await admin('ops_save_society', { p: { id: soc.id, status: 'approved' } })
  await admin('ops_save_gate', { p: { society_id: soc.id, name: 'Side gate', lat: c.lat + 0.001, lng: c.lng } })
  await admin('ops_save_gate', { p: { society_id: soc.id, name: 'Main gate', lat: c.lat - 0.001, lng: c.lng, is_main: true } })
  soc = await admin('ops_save_tower', { p: { society_id: soc.id, name: 'Tower 1', lat: c.lat, lng: c.lng } })
  await admin('ops_save_tower', { p: { society_id: soc.id, name: 'Tower 2' } })
  const s = await me('society_at', { p_lat: c.lat, p_lng: c.lng })
  assert.deepEqual([s.id, s.name, s.rules, s.rules_note], [soc.id, 'Palm Grove', 'security_call', 'Security calls you at the gate.'])
  assert.equal(s.area.type, 'Polygon')
  assert.deepEqual(s.gates.map((g) => g.name), ['Main gate', 'Side gate'])
  assert.deepEqual(s.towers.map((t) => t.name), ['Tower 1', 'Tower 2'])
  assert.deepEqual(Object.keys(s.towers[0]).sort(), ['id', 'name'], 'tower pins stay with ops')
  assert.equal(await me('society_at', { p_lat: c.lat + 0.01, p_lng: c.lng }), null, 'outside')
})

test('save_address snaps to the society, fills an empty society name, and takes one of its towers', async () => {
  const tower1 = soc.towers.find((t) => t.name === 'Tower 1')
  const a = await me('save_address', { p: { lat: c.lat, lng: c.lng, flat: '1203' }, p_tower_id: tower1.id })
  assert.equal(a.society_id, soc.id)
  assert.equal(a.society, 'Palm Grove', 'empty name filled')
  assert.equal(a.tower_id, tower1.id)
  assert.equal(a.tower, 'Tower 1', 'empty tower filled')
  assert.deepEqual(a.society_info, { id: soc.id, name: 'Palm Grove', rules: 'security_call',
                                     rules_note: 'Security calls you at the gate.' })
  assert.equal(a.main_gate.name, 'Main gate')
  assert.ok(Math.abs(a.main_gate.lat - (c.lat - 0.001)) < 1e-9)
  // The shopper's own words stay; an update without a tower keeps it while the text still names it; typing another
  // tower lets go of the link; another society's tower is refused.
  const kept = await me('save_address', { p: { id: a.id, lat: c.lat, lng: c.lng + 0.0002, flat: '1203', society: 'Palm Grove Ph 2',
                                               tower: 'tower 1' } })
  assert.deepEqual([kept.society, kept.tower, kept.tower_id], ['Palm Grove Ph 2', 'tower 1', tower1.id])
  const typed = await me('save_address', { p: { id: a.id, lat: c.lat, lng: c.lng + 0.0002, flat: '1203', tower: 'T1' } })
  assert.deepEqual([typed.tower, typed.tower_id], ['T1', null])
  assert.equal((await me('save_address', { p: { id: a.id, lat: c.lat, lng: c.lng, flat: '1203' }, p_tower_id: tower1.id })).tower_id,
               tower1.id, 'picked again')
  const other = await admin('ops_save_society', { p: { name: 'Other', area: square(c.lat + 0.01, c.lng) } })
  const t9 = (await admin('ops_save_tower', { p: { society_id: other.id, name: 'T9' } })).towers[0]
  await fails(me('save_address', { p: { id: a.id, lat: c.lat, lng: c.lng, flat: '1203' }, p_tower_id: t9.id }), 'BAD_TOWER')
  // Moving out of the society lets go of both.
  const out = await me('save_address', { p: { id: a.id, lat: c.lat + 0.005, lng: c.lng, flat: '1203' } })
  assert.deepEqual([out.society_id, out.tower_id, out.society_info, out.main_gate], [null, null, null, null])
})

test('addresses outside societies are as before', async () => {
  const a = await me('save_address', { p: { lat: 18.5600, lng: 73.7880, flat: 'X1' } })
  assert.deepEqual([a.society_id, a.society_info, a.main_gate, a.pin_hint, a.society], [null, null, null, false, null])
})

test('ETAs inside a society add its gate-to-door minutes', async () => {
  const a = await me('save_address', { p: { lat: c.lat, lng: c.lng, flat: '9' } })
  const before = await me('quote_order', { p_address: a.id, p_items: bag })
  const addrBefore = (await me('save_address', { p: { id: a.id, lat: c.lat, lng: c.lng, flat: '9' } })).eta_min
  const outside = await me('save_address', { p: { lat: 18.5600, lng: 73.7880, flat: 'X2' } })
  const outsideBefore = await me('quote_order', { p_address: outside.id, p_items: bag })
  // What migration 180 will learn; a stand-in of 4 minutes here.
  await db.exec(`create or replace function public._society_inside_min(p_society uuid) returns int
                 language sql stable as $$ select 4 $$`)
  const after = await me('quote_order', { p_address: a.id, p_items: bag })
  assert.equal(after.eta_min, before.eta_min + 4)
  assert.equal(after.express_eta_min, before.express_eta_min + 4)
  assert.equal((await me('save_address', { p: { id: a.id, lat: c.lat, lng: c.lng, flat: '9' } })).eta_min, addrBefore + 4)
  const q = await me('quote_order', { p_address: outside.id, p_items: bag })
  assert.equal(q.eta_min, outsideBefore.eta_min, 'outside a society: unchanged')
  await db.exec(`create or replace function public._society_inside_min(p_society uuid) returns int
                 language sql stable as $$ select 0 $$`)
})

test('a society from OpenStreetMap carries its credit; one drawn by ops does not', async () => {
  const lat = 18.5725
  const lng = 73.8025
  const d = 0.0008
  const sq = { type: 'Polygon', coordinates: [[[lng - d, lat - d], [lng + d, lat - d], [lng + d, lat + d], [lng - d, lat + d], [lng - d, lat - d]]] }
  await admin('ops_import_societies', { p: { type: 'FeatureCollection', features: [
    { type: 'Feature', properties: { osm_id: 'way/777', name: 'Mapped Meadows' }, geometry: sq }] } })
  const [osm] = (await admin('ops_societies', { p_status: 'suggested' })).filter((x) => x.osm_id === 'way/777')
  await admin('ops_save_society', { p: { id: osm.id, status: 'approved' } })
  const s = await me('society_at', { p_lat: lat, p_lng: lng })
  assert.equal(s.name, 'Mapped Meadows')
  assert.equal(s.credit, '© OpenStreetMap contributors')
  assert.equal((await me('society_at', { p_lat: c.lat, p_lng: c.lng })).credit, undefined)
})
