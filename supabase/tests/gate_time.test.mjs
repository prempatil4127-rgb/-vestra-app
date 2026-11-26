// Gate-to-door time (migration 181): _society_inside_min = the median minutes from gate_at to arrived (or delivered)
// over the society's last 30 days (deliveries.society_id, set with gate_at), rounded up, capped at 15; 0 with fewer
// than 3 samples.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const DROP = [18.5590, 73.8068]
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])
const [soc] = await sql(`insert into societies (name, area, status)
  values ('Green Acres', st_buffer(_point($1, $2)::geography, 160)::geography, 'approved') returning id`, DROP)
const [other] = await sql(`insert into societies (name, area, status)
  values ('Elsewhere', st_buffer(_point($1, $2)::geography, 100)::geography, 'approved') returning id`, [18.57, 73.78])
const customerId = await user('919811107001')
const customer = as(customerId)
const address = await customer('save_address', { p: { lat: DROP[0], lng: DROP[1], flat: '9H' } })
await sql('update addresses set society_id = $2 where id = $1', [address.id, soc.id])
const otherAddress = await customer('save_address', { p: { lat: 18.57, lng: 73.78, flat: '1H' } })
await sql('update addresses set society_id = $2 where id = $1', [otherAddress.id, other.id])

// A delivery that reached the gate `ago` days back and the door `min` minutes later (arrived, or only delivered).
const sample = async (min, { ago = 1, arrived = true, addr = address.id } = {}) => {
  const o = (await customer('place_order', { p_address: addr, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  await sql(`update deliveries set status = 'cancelled', offered_to = null,
               society_id = (select a.society_id from orders o join addresses a on a.id = o.address_id where o.id = $1),
               gate_at = now() - make_interval(days => $2),
               arrived_at = case when $4 then now() - make_interval(days => $2) + make_interval(secs => $3::float8 * 60) end,
               done_at = now() - make_interval(days => $2) + make_interval(secs => $3::float8 * 60 + 30)
             where order_id = $1`, [o, ago, min, arrived])
}
const inside = async (s = soc.id) => (await sql('select _society_inside_min($1) as m', [s]))[0].m

test('fewer than 3 samples: 0', async () => {
  assert.equal(await inside(), 0)
  await sample(2)
  await sample(4)
  assert.equal(await inside(), 0)
})

test('the median of 3 or more, rounded up; delivered counts when there is no arrived', async () => {
  await sample(10, { arrived: false }) // 10.5 min to delivered
  assert.equal(await inside(), 4) // 2, 4, 10.5
  await sample(4.5)
  assert.equal(await inside(), 5) // 2, 4, 4.5, 10.5: 4.25 rounds up
})

test('only the last 30 days, and only this society', async () => {
  for (let i = 0; i < 3; i++) await sample(1, { ago: 31 })
  assert.equal(await inside(), 5)
  for (let i = 0; i < 3; i++) await sample(3, { addr: otherAddress.id })
  assert.equal(await inside(other.id), 3)
  assert.equal(await inside(), 5)
})

test('capped at 15 minutes', async () => {
  for (let i = 0; i < 5; i++) await sample(40)
  assert.equal(await inside(), 15)
})

test('an internal helper: not callable from the apps', async () => {
  await assert.rejects(customer('_society_inside_min', { p_society: soc.id }), (e) => e.status === 403)
})
