// Rider fences (migrations 180-182): at the store (2 pings, every delivery of a batch, "Rider is here" on the store
// board and the picker's order), at the society gate (2 pings, the trip's next drop only, the customer told once),
// left the zone (carrying an order; ops told once per delivery), wrong spot at completion (ops told; never blocks; not
// on a stale ping or an ops override), and a new rider starts afresh.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const STORE = [18.5590, 73.7868]
const NEAR_STORE = [18.5593, 73.7868] // about 33 m from the store
const PAST_STORE = [18.5600, 73.7868] // about 110 m
const DROP = [18.5590, 73.8068] // about 2.1 km east, in a society
const GATE = [18.5590, 73.8058] // the society's gate, about 105 m before the door
const BY_GATE = [18.5592, 73.8058] // about 22 m from the gate
const DROP2 = [18.5590, 73.7968] // about 1 km east: nearer the store, no society
const FAR_OUT = [18.5590, 73.8668] // about 8.4 km east: well outside Baner's zones
const samId = await user('919000000004')
const sam = as(samId)
const adminId = await user('919000000001')
const managerId = await user('919000000002')
const manager = as(managerId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])
// A society around DROP (about 330 m across) with one gate.
const [soc] = await sql(`insert into societies (name, area, status)
  values ('Green Acres', st_buffer(_point($1, $2)::geography, 160)::geography, 'approved') returning id`, DROP)
await sql(`insert into society_gates (society_id, name, location, is_main) values ($1, 'Gate 2', _point($2, $3), true)`,
          [soc.id, ...GATE])

let n = 0
const order = async ([lat, lng], society = null) => {
  n += 1
  const id = await user(`9198111060${String(n).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat, lng, flat: `${n}G` } })
  await sql('update addresses set society_id = $2 where id = $1', [a.id, society])
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  return { id: o, customer: id }
}
const assign = (o) => sql(`update deliveries set status = 'assigned', rider_id = $2, assigned_at = now(), offered_to = null
                           where order_id = $1`, [o.id, samId])
const pickUp = async (o) => {
  await sql(`update orders set status = 'out_for_delivery' where id = $1`, [o.id])
  await sql(`update deliveries set status = 'picked_up', picked_at = now(), rider_id = $2, offered_to = null
             where order_id = $1`, [o.id, samId])
}
const col = async (o, c) => (await sql(`select ${c} as v from deliveries where order_id = $1`, [o.id]))[0].v
const notes = async (uid, kind) => (await sql(`select title, body, data from notifications where user_id = $1 and kind = $2
                                               order by created_at`, [uid, kind]))
const ping = (lat, lng) => sam('rider_ping', { p_lat: lat, p_lng: lng })
const pings = async (k, at) => { for (let i = 0; i < k; i++) await ping(...at) }
const clear = () => sql(`update deliveries set status = 'cancelled', offered_to = null
                         where status in ('pending', 'offered', 'assigned', 'picked_up', 'arrived')`)

test('at the store: 2 pings in a row mark every assigned delivery of the trip, once; passing by does nothing', async () => {
  await sam('rider_set_online', { p_online: true, p_lat: STORE[0], p_lng: STORE[1] })
  await clear()
  const a = await order(DROP2)
  const b = await order(DROP2)
  await assign(a)
  await assign(b)
  await ping(...NEAR_STORE)
  await ping(...PAST_STORE) // drove past: the count starts again
  await ping(...NEAR_STORE)
  assert.equal(await col(a, 'at_store_at'), null)
  await sql('delete from live_events')
  await ping(...NEAR_STORE)
  const at = await col(a, 'at_store_at')
  assert.ok(at && await col(b, 'at_store_at'), 'both deliveries of the trip')
  assert.ok((await sql(`select 1 from live_events where topic = 'order' and ref = $1 and user_id = $2`, [a.id, managerId])).length)
  await pings(2, NEAR_STORE)
  assert.equal((await col(a, 'at_store_at')).getTime(), at.getTime(), 'set once')

  const board = await manager('store_board')
  assert.equal(new Date(board.orders.find((o) => o.id === a.id).rider_at_store_at).getTime(), at.getTime())
  await pickUp(a)
  const after = await manager('store_board')
  assert.equal(after.orders.find((o) => o.id === a.id).rider_at_store_at, null, 'picked up: no more "Rider is here"')
  await fails(sam('store_board'), 'NOT_ALLOWED')
})

test('the picker sees "Rider is here" on the order being picked', async () => {
  await clear()
  await sql(`update orders set status = 'cancelled' where status in ('confirmed', 'picking')`) // nothing else to pick
  await as(adminId)('ops_store_add_person', { p_store: baner.id, p_phone: '9811406001', p_role: 'store_staff', p_name: 'Anu' })
  const anuId = await user('919811406001')
  await as(anuId)('picker_clock', { p_action: 'in' })
  const o = await order(DROP2)
  assert.equal((await sql('select picker_id from orders where id = $1', [o.id]))[0].picker_id, anuId)
  await assign(o)
  assert.equal((await as(anuId)('floor_me')).order.rider_at_store_at, null)
  await pings(2, NEAR_STORE)
  assert.ok((await as(anuId)('floor_me')).order.rider_at_store_at)
  await as(anuId)('picker_clock', { p_action: 'out' }).catch(() => {})
})

test('at the gate: 2 pings within gate_m of a gate, for the next drop only; the customer is told once', async () => {
  await clear()
  const next = await order(DROP2) // nearer the store: the trip's next drop
  const gated = await order(DROP, soc.id)
  await pickUp(next)
  await pickUp(gated)
  await pings(3, BY_GATE) // the society drop isn't next yet
  assert.equal(await col(gated, 'gate_at'), null)
  await sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [next.id])
  await ping(...BY_GATE)
  await ping(...DROP2) // passing the gate once doesn't count
  await ping(...BY_GATE)
  assert.equal(await col(gated, 'gate_at'), null)
  await sql('delete from live_events')
  await ping(...BY_GATE)
  assert.ok(await col(gated, 'gate_at'))
  assert.deepEqual(await notes(gated.customer, 'rider_at_gate'),
                   [{ title: 'Your rider is at Gate 2', body: 'They\'ll be at your door soon.', data: { order_id: gated.id, gate: 'Gate 2' } }])
  assert.deepEqual((await sql(`select user_id from live_events where topic = 'delivery' and ref = $1`, [gated.id]))
    .map((r) => r.user_id), [gated.customer])
  await pings(3, GATE)
  assert.equal((await notes(gated.customer, 'rider_at_gate')).length, 1, 'once')
})

test('an address with no society, or a society with no gate, never fires the gate', async () => {
  await clear()
  // No society on the address, even right by Green Acres' gate.
  const plain = await order(BY_GATE)
  await pickUp(plain)
  await pings(2, BY_GATE)
  assert.equal(await col(plain, 'gate_at'), null)
  await sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [plain.id])
  // A society with no gate.
  const [bare] = await sql(`insert into societies (name, area, status)
    values ('No Gates', st_buffer(_point($1, $2)::geography, 100)::geography, 'approved') returning id`, DROP2)
  const o = await order(DROP2, bare.id)
  await pickUp(o)
  await pings(2, DROP2)
  assert.equal(await col(o, 'gate_at'), null)
  assert.equal((await notes(plain.customer, 'rider_at_gate')).length + (await notes(o.customer, 'rider_at_gate')).length, 0)
})

test('left the zone: carrying an order (not before pickup), ops are told once per delivery, with the distance', async () => {
  await clear()
  const waiting = await order(DROP)
  await assign(waiting)
  await ping(...FAR_OUT) // the bag is still at the store
  assert.equal(await col(waiting, 'left_zone_at'), null)
  assert.deepEqual(await notes(adminId, 'rider_left_zone'), [])
  await clear()
  const o = await order(DROP)
  await pickUp(o)
  await ping(...DROP) // inside the zone
  assert.equal(await col(o, 'left_zone_at'), null)
  await ping(...FAR_OUT)
  await ping(...FAR_OUT)
  const [{ m }] = await sql(`select round(min(st_distance(area, _point($1, $2))))::int as m from zones
                             where store_id = $3 and is_active`, [...FAR_OUT, baner.id])
  assert.ok(m > 1500, `${m} m outside`)
  const sent = await notes(adminId, 'rider_left_zone')
  assert.equal(sent.length, 1)
  assert.deepEqual(sent[0].data, { order_id: o.id, rider_id: samId, metres: m })
  assert.ok(await col(o, 'left_zone_at'))
  assert.deepEqual(await notes(managerId, 'rider_left_zone'), [], 'ops and admins only')
})

test('wrong spot: finished far from the pin and outside the society, ops are told; it never blocks', async () => {
  await clear()
  const done = (o) => sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [o.id])
  // At the door: fine.
  const ok = await order(DROP2)
  await pickUp(ok)
  await ping(...DROP2)
  await done(ok)
  assert.equal(await col(ok, 'wrong_spot_m'), null)
  assert.ok(await col(ok, 'done_location'))
  // Inside the society but 105 m away at the gate, with a 50 m limit: still fine (it's the society).
  await sql(`update app_config set value = '50' where key = 'wrong_spot_m'`)
  const soc1 = await order(DROP, soc.id)
  await pickUp(soc1)
  await ping(...GATE)
  await done(soc1)
  assert.equal(await col(soc1, 'wrong_spot_m'), null)
  await sql(`update app_config set value = '150' where key = 'wrong_spot_m'`)
  // 1 km away, no society: recorded and reported.
  const far = await order(DROP)
  await pickUp(far)
  await ping(...DROP2)
  await done(far)
  const metres = await col(far, 'wrong_spot_m')
  assert.ok(metres > 1000 && metres < 1100, `${metres}`)
  const sent = await notes(adminId, 'wrong_spot')
  assert.deepEqual(sent.at(-1).data, { order_id: far.id, rider_id: samId, metres })
  assert.deepEqual(await notes(samId, 'wrong_spot'), [])
  // A last ping older than 2 minutes: neither recorded nor judged.
  const stale = await order(DROP)
  await pickUp(stale)
  await ping(...DROP2)
  await sql(`update rider_profiles set last_seen_at = now() - interval '3 minutes' where user_id = $1`, [samId])
  await done(stale)
  assert.deepEqual([await col(stale, 'done_location'), await col(stale, 'wrong_spot_m')], [null, null])
  assert.equal((await notes(adminId, 'wrong_spot')).length, sent.length)
  // A broken setting never blocks completion.
  await sql(`update app_config set value = '"far"' where key = 'wrong_spot_m'`)
  const odd = await order(DROP)
  await pickUp(odd)
  await done(odd)
  assert.equal(await col(odd, 'status'), 'delivered')
  await sql(`update app_config set value = '150' where key = 'wrong_spot_m'`)
})

test('0 turns a fence off', async () => {
  await clear()
  await sql(`update app_config set value = '0' where key in ('arrive_store_m', 'gate_m', 'left_zone_m')`)
  const a = await order(DROP2)
  await assign(a)
  await pings(3, NEAR_STORE)
  assert.equal(await col(a, 'at_store_at'), null)
  await pickUp(a)
  await ping(...FAR_OUT)
  assert.equal(await col(a, 'left_zone_at'), null)
  const g = await order(DROP, soc.id)
  await clear()
  await pickUp(g)
  await pings(3, BY_GATE)
  assert.equal(await col(g, 'gate_at'), null)
  await sql(`update app_config set value = case key when 'arrive_store_m' then '60' when 'gate_m' then '50' else '1500' end::jsonb
             where key in ('arrive_store_m', 'gate_m', 'left_zone_m')`)
})

test('rider_jobs shows each drop\'s society rules, main gate and gate_at; order_detail shows the gate reached', async () => {
  await clear()
  await sql(`insert into society_gates (society_id, name, location, is_main) values ($1, 'Back gate', _point($2, $3), false)`,
            [soc.id, DROP[0] + 0.001, DROP[1]])
  const plain = await order(DROP2)
  const gated = await order(DROP, soc.id)
  await pickUp(plain)
  await pickUp(gated)
  const drop = async (o) => (await sam('rider_jobs')).active.find((j) => j.order_id === o.id)
  assert.deepEqual([(await drop(plain)).society_info, (await drop(plain)).main_gate], [null, null])
  const g = await drop(gated)
  assert.deepEqual(g.society_info, { id: soc.id, name: 'Green Acres', rules: 'riders_inside', rules_note: null })
  assert.equal(g.main_gate.name, 'Gate 2', 'the main gate first')
  assert.ok(Math.abs(g.main_gate.lat - GATE[0]) < 1e-6 && Math.abs(g.main_gate.lng - GATE[1]) < 1e-6)
  assert.equal(g.gate_at, null)
  const detail = () => as(gated.customer)('order_detail', { p_order: gated.id })
  assert.deepEqual([(await detail()).delivery.gate_at, (await detail()).delivery.gate_name], [null, null])

  await sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [plain.id])
  await pings(2, BY_GATE)
  assert.ok((await drop(gated)).gate_at)
  const d = (await detail()).delivery
  assert.ok(d.gate_at)
  assert.equal(d.gate_name, 'Gate 2')
})

test('an ops override records no spot and raises no alarm, wherever the rider is', async () => {
  await clear()
  for (const at of [STORE, FAR_OUT]) {
    const o = await order(DROP)
    await pickUp(o)
    await ping(...at)
    const before = (await notes(adminId, 'wrong_spot')).length
    await as(adminId)('ops_order_action', { p_order: o.id, p_action: 'delivered', p_reason: 'Rider forgot the code',
                                            p: { paid: 'cash' } })
    assert.equal(await col(o, 'status'), 'delivered')
    assert.deepEqual([await col(o, 'done_location'), await col(o, 'wrong_spot_m')], [null, null])
    assert.equal((await notes(adminId, 'wrong_spot')).length, before)
  }
})

test('a new rider on the delivery starts the fences afresh', async () => {
  await clear()
  const o = await order(DROP, soc.id)
  await assign(o)
  await pings(2, NEAR_STORE)
  await pickUp(o)
  await pings(2, BY_GATE)
  await sql(`update deliveries set left_zone_at = now() where order_id = $1`, [o.id])
  const [before] = await sql(`select at_store_at, gate_at, gate_name, society_id from deliveries where order_id = $1`, [o.id])
  assert.ok(before.at_store_at && before.gate_at && before.gate_name === 'Gate 2' && before.society_id === soc.id)
  const other = await user('919811106099')
  await sql(`update deliveries set status = 'assigned', rider_id = $2, assigned_at = now() where order_id = $1`, [o.id, other])
  const [after] = await sql(`select at_store_at, store_pings, gate_at, gate_name, gate_pings, society_id, left_zone_at, drop_pings
                             from deliveries where order_id = $1`, [o.id])
  assert.deepEqual(after, { at_store_at: null, store_pings: 0, gate_at: null, gate_name: null, gate_pings: 0, society_id: null,
                            left_zone_at: null, drop_pings: 0 })
  assert.equal((await manager('store_board')).orders.find((x) => x.id === o.id).rider_at_store_at, null)
})
