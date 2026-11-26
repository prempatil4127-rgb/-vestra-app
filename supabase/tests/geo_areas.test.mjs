// Special areas (migrations 174, 175): no_delivery (with a time window: an event closure), no_cod, drone_no_fly (pin
// or pad) and extra_fee, for every store or one; where two stores cover a pin, one the area closes gives way.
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

await sql(`update app_config set value = '"00:00"' where key in ('night_from', 'night_to')`)
const admin = as(await user('919000000001'))
const me = as(await user('919811190301'))
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
const circle = async (lat, lng, r) => (await sql(`select st_asgeojson(st_buffer(st_setsrid(st_makepoint($2::float8, $1::float8), 4326)::geography,
                                                   $3::float8)::geometry)::jsonb as g`, [lat, lng, r]))[0].g
const iso = (min) => new Date(Date.now() + min * 60000).toISOString()
const pin = { lat: 18.562, lng: 73.79 }                                  // Baner
const home = await me('save_address', { p: { ...pin, flat: 'D1' } })
const padPin = { lat: 18.5802, lng: 73.6932 }                            // next to the Megapolis drone pad (Hinjewadi)
const tower = await me('save_address', { p: { ...padPin, society: 'Megapolis Sparklet', flat: 'D2' } })
const [pad] = await sql(`select _lat(location) as lat, _lng(location) as lng from drone_pads where partner_pad_ref = 'DEV-PAD-01'`)
const both = { lat: 18.5735, lng: 73.7499 }                              // inside both stores' outer zones
const shared = await me('save_address', { p: { ...both, flat: 'D3' } })
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]
const quote = (a, mode = 'rider') => me('quote_order', { p_address: a.id, p_items: bag, p_mode: mode })
const addr = (a) => service('_address_json', { p_id: a.id })
const place = (a, extra) => me('place_order', { p_address: a.id, p_items: bag, p_mode: 'rider', p_try_at_door: false,
                                                p_payment: 'pay_at_door', ...extra })
const save = async (p) => admin('ops_save_special_area', { p: { name: 'Test area', ...p } })
const clear = () => sql('delete from special_areas')
const base = await quote(home)

test('only ops list, save and delete special areas; bad ones are refused', async () => {
  const area = await circle(pin.lat, pin.lng, 200)
  await fails(me('ops_save_special_area', { p: { kind: 'no_cod', name: 'x', area } }), 'NOT_ALLOWED')
  await fails(me('ops_special_areas'), 'NOT_ALLOWED')
  await fails(save({ kind: 'nope', area }), 'BAD_KIND')
  await fails(save({ kind: 'no_cod', name: ' ', area }), 'NAME_REQUIRED')
  await fails(save({ kind: 'no_cod', area: { type: 'Point', coordinates: [73.79, 18.562] } }), 'BAD_AREA')
  await fails(save({ kind: 'no_cod', area, starts_at: iso(60), ends_at: iso(30) }), 'BAD_TIMES')
  await fails(save({ kind: 'no_cod', area, starts_at: 'soon' }), 'BAD_TIMES')
  await fails(save({ kind: 'extra_fee', area, fee_add: -5 }), 'BAD_FEE')
  await fails(save({ kind: 'no_cod', area, store_id: home.id }), 'STORE_NOT_FOUND')
  const list = await save({ kind: 'no_cod', area })
  assert.equal(list.length, 1)
  assert.equal(list[0].active_now, true)
  assert.equal(list[0].area.type, 'Polygon')
  const edited = await save({ id: list[0].id, kind: 'no_cod', area, is_active: false })
  assert.equal(edited[0].active_now, false)
  await fails(me('ops_delete_special_area', { p_id: list[0].id }), 'NOT_ALLOWED')
  assert.deepEqual(await admin('ops_delete_special_area', { p_id: list[0].id }), [])
  await fails(admin('ops_delete_special_area', { p_id: list[0].id }), 'NOT_FOUND')
})

test('no_delivery: the pin is not served, by rider or drone', async () => {
  await clear()
  await save({ kind: 'no_delivery', area: await circle(pin.lat, pin.lng, 200) })
  const a = await addr(home)
  assert.deepEqual([a.serviceable, a.area_reason, a.area_msg], [false, 'no_delivery', "We don't deliver to this spot."])
  await assert.rejects(quote(home), (e) => e.message === 'NOT_SERVICEABLE' && e.details === 'no_delivery'
                                           && e.hint === "We don't deliver to this spot.")
  await assert.rejects(place(home), (e) => e.message === 'NOT_SERVICEABLE')
  await clear()
  await save({ kind: 'no_delivery', area: await circle(padPin.lat, padPin.lng, 200) })
  await assert.rejects(quote(tower, 'drone'), (e) => e.message === 'NOT_SERVICEABLE', 'a closure stops drones too')
})

test('event closure: a no_delivery window closes the pin only while it runs', async () => {
  await clear()
  const area = await circle(pin.lat, pin.lng, 200)
  await save({ kind: 'no_delivery', area, starts_at: iso(-60), ends_at: iso(120) })
  const a = await addr(home)
  assert.equal(a.area_reason, 'closed_area')
  assert.match(a.area_msg, /^This area is closed until (\d{1,2} \w{3}, )?\d{1,2}(:\d\d)? (AM|PM)\.$/)
  await assert.rejects(quote(home), (e) => e.details === 'closed_area')
  await clear()
  await save({ kind: 'no_delivery', area, starts_at: iso(60), ends_at: iso(120) })
  assert.equal((await addr(home)).serviceable, true, 'not started')
  await clear()
  await save({ kind: 'no_delivery', area, starts_at: iso(-120), ends_at: iso(-60) })
  assert.equal((await addr(home)).serviceable, true, 'over')
  await clear()
  await save({ kind: 'no_delivery', area, is_active: false })
  assert.equal((await addr(home)).serviceable, true, 'switched off')
})

test('no_cod: pay at the door is refused, online is fine', async () => {
  await clear()
  await save({ kind: 'no_cod', area: await circle(pin.lat, pin.lng, 200) })
  assert.equal((await quote(home)).cod_allowed, false)
  assert.equal((await addr(home)).cod_allowed, false)
  await assert.rejects(place(home), (e) => e.message === 'COD_NOT_HERE' && e.hint === 'Pay online for this address.')
  assert.equal((await place(home, { p_payment: 'online' })).status, 'placed')
  await clear()
  assert.equal((await quote(home)).cod_allowed, true)
})

test('extra_fee: adds its fee and minutes; a store-only area leaves other stores alone', async () => {
  await clear()
  await save({ kind: 'extra_fee', area: await circle(pin.lat, pin.lng, 200), fee_add: 1500, eta_add: 3 })
  const q = await quote(home)
  assert.equal(q.area_fee, 1500)
  assert.equal(q.delivery_fee, base.delivery_fee + 1500)
  assert.equal(q.total, base.total + 1500)
  assert.equal(q.eta_min, base.eta_min + 3)
  await clear()
  await save({ kind: 'extra_fee', area: await circle(pin.lat, pin.lng, 200), fee_add: 1500, store_id: hjw.id })
  assert.equal((await quote(home)).area_fee, 0, 'only for Hinjewadi orders')
})

test('drone_no_fly: over the pin or over the pad, no drone', async () => {
  await clear()
  const before = await quote(tower, 'drone')
  assert.equal(before.drone_available, true)
  assert.equal(before.drone_reason, null)
  await save({ kind: 'drone_no_fly', area: await circle(padPin.lat, padPin.lng, 10) })
  const q = await quote(tower, 'drone')
  assert.deepEqual([q.drone_available, q.drone_reason], [false, 'no_fly'])
  const a = await addr(tower)
  assert.deepEqual([a.drone_available, a.drone_reason, a.serviceable], [false, 'no_fly', true], 'riders still come')
  await assert.rejects(me('place_order', { p_address: tower.id, p_items: bag, p_mode: 'drone', p_try_at_door: false,
                                           p_payment: 'online' }), (e) => e.message === 'DRONE_UNAVAILABLE')
  await clear()
  await save({ kind: 'drone_no_fly', area: await circle(pad.lat, pad.lng, 10) })
  assert.equal((await quote(tower, 'drone')).drone_reason, 'no_fly', 'the pad alone')
  await clear()
})

test('two stores cover a pin: one the area closes gives way to the other', async () => {
  await clear()
  const a = await addr(shared)
  assert.equal(a.store_id, ban.id, 'the faster zone first')
  await save({ kind: 'no_delivery', area: await circle(both.lat, both.lng, 200), store_id: ban.id })
  const b = await addr(shared)
  assert.deepEqual([b.store_id, b.serviceable, b.area_reason], [hjw.id, true, null])
  assert.equal((await quote(shared)).store_id, hjw.id)
  await clear()
})

test('changing an order to an address the geofence closes is refused, like the quote', async () => {
  await clear()
  const o = await place(home)
  const other = await me('save_address', { p: { lat: 18.5605, lng: 73.7905, flat: 'D4' } })
  await save({ kind: 'no_delivery', area: await circle(18.5605, 73.7905, 100), starts_at: iso(-30), ends_at: iso(90) })
  await assert.rejects(me('order_change_address', { p_order: o.order_id, p_address: other.id }),
                       (e) => e.message === 'NOT_SERVICEABLE' && e.details === 'closed_area' && /closed until/.test(e.hint))
  await clear()
  await me('order_change_address', { p_order: o.order_id, p_address: other.id })
  assert.equal((await sql('select address_id from orders where id = $1', [o.order_id]))[0].address_id, other.id,
               'allowed once the area opens')
})

test('changing an order: no move into a no-COD area for a pay-at-door order, nor to a costlier ring; the ETA follows', async () => {
  await clear()
  const east = async (m) => (await sql(`select _lat(p) as lat, _lng(p) as lng from (select st_project(location,
    $2::float8, radians(90))::geography as p from stores where id = $1) x`, [ban.id, m]))[0]
  const ring = async (r) => (await sql(`select st_asgeojson(st_buffer(location, $2::float8)::geometry)::jsonb as g
    from stores where id = $1`, [ban.id, r]))[0].g
  const at = async (m, flat) => me('save_address', { p: { ...(await east(m)), flat } })
  await sql(`update app_config set value = '50' where key = 'peak_shrink_pressure'`)  // earlier orders wait for riders
  const near = await at(1000, 'E1')
  const mid = await at(2000, 'E2')
  const far = await at(2500, 'E3')
  await admin('ops_save_store_rings', { p_store: ban.id, p_rings: [
    { minutes: 8, area: await ring(1200) }, { minutes: 10, area: await ring(2200), eta_add: 3 },
    { minutes: 12, area: await ring(2700), fee_add: 2000 }] })
  try {
    const o = await place(near)
    await assert.rejects(me('order_change_address', { p_order: o.order_id, p_address: far.id }),
                         (e) => e.message === 'OTHER_AREA' && /costs more/.test(e.hint), 'the 12-minute ring costs more')
    const midPin = await east(2000)
    await save({ kind: 'no_cod', area: await circle(midPin.lat, midPin.lng, 100) })
    await assert.rejects(me('order_change_address', { p_order: o.order_id, p_address: mid.id }),
                         (e) => e.message === 'COD_NOT_HERE')
    await clear()
    const [before] = await sql('select eta_at from orders where id = $1', [o.order_id])
    await me('order_change_address', { p_order: o.order_id, p_address: mid.id })
    const [after] = await sql('select eta_at, address_id from orders where id = $1', [o.order_id])
    assert.equal(after.address_id, mid.id)
    assert.equal((new Date(after.eta_at) - new Date(before.eta_at)) / 60000, 3, 'the 10-minute ring adds 3 minutes')
  } finally {
    await admin('ops_save_store_rings', { p_store: ban.id, p_rings: [] })
    await clear()
  }
})
