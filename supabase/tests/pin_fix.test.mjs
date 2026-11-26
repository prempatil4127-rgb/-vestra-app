// Pin fixes (migration 179): when 2 or more of an address's last 5 deliveries ended 100 m or more from its pin and
// within 40 m of each other, the owner is offered their centre; accepting moves the pin and snaps its society again.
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
const me = as(await user('919811193001'))
const stranger = as(await user('919811193002'))
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 500, reserved = 0 where sku_id = $1', [sku.id])
const P = { lat: 18.562, lng: 73.79 }
// A point m metres from (lat, lng) towards bearing deg.
const move = async (pt, m, deg) => (await sql(`select _lat(g) as lat, _lng(g) as lng from (select st_project(
  st_setsrid(st_makepoint($2::float8, $1::float8), 4326)::geography, $3::float8, radians($4::float8))::geography as g) x`,
  [pt.lat, pt.lng, m, deg]))[0]
let flat = 0
const home = () => me('save_address', { p: { ...P, flat: `F${++flat}` } })
// A delivered order to the address, finished at (lat, lng), minsAgo minutes ago.
const delivered = async (a, at, minsAgo) => {
  const o = await me('place_order', { p_address: a.id, p_items: [{ sku_id: sku.id, qty: 1 }], p_mode: 'rider',
                                      p_try_at_door: false, p_payment: 'pay_at_door' })
  await sql(`update orders set status = 'delivered', delivered_at = now() - make_interval(mins => $2) where id = $1`,
            [o.order_id, minsAgo])
  await sql(`update deliveries set done_location = _point($2, $3) where order_id = $1`, [o.order_id, at.lat, at.lng])
}
const hint = async (a) => (await me('save_address', { p: { id: a.id, ...P, flat: a.flat } })).pin_hint

test('no suggestion without two far deliveries close together', async () => {
  const a = await home()
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null, 'no deliveries')
  const q = await move(P, 200, 90)
  await delivered(a, q, 30)
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null, 'one far delivery')
  await delivered(a, await move(P, 50, 90), 20)
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null, 'one within 100 m does not count')
  await delivered(a, await move(P, 200, 0), 10)
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null, 'two far ones, but 280 m apart')
  assert.equal(await hint(a), false)
})

test('two far deliveries within 40 m of each other: their centre is offered', async () => {
  const a = await home()
  const q = await move(P, 200, 90)
  await delivered(a, q, 30)
  await delivered(a, await move(q, 20, 90), 20)
  const s = await me('pin_suggestion', { p_address: a.id })
  assert.equal(s.deliveries, 2)
  const centre = await move(q, 10, 90)
  assert.ok(Math.abs(s.lat - centre.lat) < 2e-5 && Math.abs(s.lng - centre.lng) < 2e-5, JSON.stringify(s))
  assert.equal(await hint(a), true)
})

test('only the last 5 deliveries count', async () => {
  const a = await home()
  const q = await move(P, 200, 90)
  await delivered(a, q, 100)
  await delivered(a, await move(q, 10, 90), 90)
  for (let i = 0; i < 5; i++) await delivered(a, P, 50 - i)
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null, 'the far ones are older than the last 5')
})

test('only the owner sees or takes it; taking it moves the pin and snaps the society', async () => {
  const a = await home()
  const q = await move(P, 300, 180)
  await delivered(a, q, 30)
  await delivered(a, await move(q, 15, 90), 20)
  await fails(stranger('pin_suggestion', { p_address: a.id }), 'ADDRESS_NOT_FOUND')
  await fails(stranger('accept_pin_suggestion', { p_address: a.id }), 'ADDRESS_NOT_FOUND')
  const s = await me('pin_suggestion', { p_address: a.id })
  const d = 0.001
  const soc = await admin('ops_save_society', { p: { name: 'River Bend', area: { type: 'Polygon', coordinates: [[
    [s.lng - d, s.lat - d], [s.lng + d, s.lat - d], [s.lng + d, s.lat + d], [s.lng - d, s.lat + d], [s.lng - d, s.lat - d]]] } } })
  const moved = await me('accept_pin_suggestion', { p_address: a.id })
  assert.ok(Math.abs(moved.lat - s.lat) < 1e-6 && Math.abs(moved.lng - s.lng) < 1e-6)
  assert.equal(moved.society_id, soc.id, 'the new pin is in River Bend')
  assert.equal(moved.society, 'River Bend')
  assert.equal(moved.pin_hint, false)
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null)
  await fails(me('accept_pin_suggestion', { p_address: a.id }), 'NO_SUGGESTION')
})

test('two orders delivered together count as one trip', async () => {
  const a = await home()
  const q = await move(P, 250, 45)
  await delivered(a, q, 30)
  await delivered(a, q, 30)
  const [first, second] = (await sql(`select id from orders where address_id = $1 order by placed_at`, [a.id])).map((r) => r.id)
  await sql('update deliveries set combined_with = $1 where order_id = $2', [first, second])
  assert.equal(await me('pin_suggestion', { p_address: a.id }), null, 'one trip, one door')
  await delivered(a, await move(q, 15, 90), 10)
  assert.equal((await me('pin_suggestion', { p_address: a.id })).deliveries, 2, 'a second trip to the same spot')
})
