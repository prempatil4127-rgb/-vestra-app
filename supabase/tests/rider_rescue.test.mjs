// Stuck-rider rescue (migration 151): a rider who stops pinging loses their deliveries before pickup (each one back to
// dispatch, that rider on its decline list, rider and ops told); after pickup nothing moves, the delivery is flagged
// once and the customer told, and the flag clears when pings come back. A rider who comes back can't take it again.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const adminId = await user('919000000001')
const samId = await user('919000000004')
const sam = as(samId)
const raviId = await user('919811101799')
const ravi = as(raviId)
await sql(`update profiles set role = 'rider', full_name = 'Ravi' where id = $1`, [raviId])
await sql(`insert into rider_profiles (user_id, kyc_status, home_store_id, is_online, last_seen_at, last_location)
           select $1, 'approved', id, false, now(), location from stores where code = 'PNQ-BAN-01'
           on conflict (user_id) do update set kyc_status = 'approved', home_store_id = excluded.home_store_id`, [raviId])
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])

let n = 0
const customers = {}
const order = async () => {
  n += 1
  const id = await user(`9198111017${String(n).padStart(2, '0')}`)
  const who = as(id)
  const a = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: `${n}A` } })
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  customers[o] = { id, as: who }
  return o
}
const delivery = async (o) => (await sql(`select status, rider_id, offered_to, declined_by, rescued_from, combined_with, silent_alert_at is not null as flagged
                                          from deliveries where order_id = $1`, [o]))[0]
const kinds = async (uid, kind) => (await sql('select data from notifications where user_id = $1 and kind = $2', [uid, kind]))
const silence = (uid) => sql(`update rider_profiles set last_seen_at = now() - interval '3 minutes' where user_id = $1`, [uid])
const online = (uid) => sql(`update rider_profiles set is_online = true, last_seen_at = now(), returning_since = null
                             where user_id = $1`, [uid])
const offline = (uid) => sql(`update rider_profiles set is_online = false where user_id = $1`, [uid])
let a

test('before pickup: a silent rider\'s delivery goes to another rider; the rider and ops are told', async () => {
  await sam('rider_set_online', { p_online: true, ...STORE })
  a = await order()
  await sam('rider_accept', { p_order: a })
  await online(raviId)
  await silence(samId)
  await service('redispatch_all')
  const d = await delivery(a)
  assert.deepEqual([d.status, d.rider_id, d.offered_to], ['offered', null, raviId])
  assert.ok(d.declined_by.includes(samId))
  assert.deepEqual((await kinds(samId, 'delivery_reassigned')).map((x) => x.data.order_ids), [[a]])
  assert.equal((await kinds(adminId, 'rider_silent')).length, 1)
  const [ev] = await sql(`select data from order_events where order_id = $1 and kind = 'rider_passed'`, [a])
  assert.deepEqual(ev.data, { rider_id: samId, reason: 'silent' })
})

test('the rider who comes back can\'t take it again; one rider only', async () => {
  await sam('rider_ping', STORE)
  assert.equal((await delivery(a)).offered_to, raviId, 'not offered back to the silent rider')
  const [{ order_no: no }] = await sql('select order_no from orders where id = $1', [a])
  await fails(sam('rider_pickup', { p_order: a, p_code: no }), 'JOB_NOT_FOUND')
  await fails(sam('rider_accept', { p_order: a }), 'OFFER_EXPIRED')
  await ravi('rider_accept', { p_order: a })
  assert.equal((await delivery(a)).rider_id, raviId)
  assert.equal((await sam('rider_jobs')).active.length, 0)
})

test('a ping that lands before the sweep keeps the order', async () => {
  await silence(raviId)
  await ravi('rider_ping', STORE)
  await service('redispatch_all')
  assert.deepEqual([(await delivery(a)).status, (await delivery(a)).rider_id], ['assigned', raviId])
})

test('after pickup: nothing moves; flagged once, the customer is told kindly; pings clear it', async () => {
  await sql(`update orders set status = 'out_for_delivery' where id = $1`, [a])
  await sql(`update deliveries set status = 'picked_up', picked_at = now() where order_id = $1`, [a])
  const before = (await kinds(adminId, 'rider_silent')).length
  await silence(raviId)
  await service('redispatch_all')
  await service('redispatch_all')
  const d = await delivery(a)
  assert.deepEqual([d.status, d.rider_id, d.flagged], ['picked_up', raviId, true])
  const cust = customers[a]
  assert.deepEqual((await kinds(cust.id, 'rider_signal_lost')).map((x) => x.data.order_id), [a], 'told once')
  assert.equal((await kinds(adminId, 'rider_silent')).length, before + 1, 'ops told once')
  assert.equal((await cust.as('order_detail', { p_order: a })).delivery.signal_lost, true)
  assert.ok((await sql(`select 1 from live_events where user_id = $1 and topic = 'delivery' and ref = $2`, [cust.id, a])).length)

  await ravi('rider_ping', STORE)
  assert.equal((await delivery(a)).flagged, false)
  assert.equal((await cust.as('order_detail', { p_order: a })).delivery.signal_lost, false)
  await sql(`update deliveries set status = 'delivered', done_at = now() where order_id = $1`, [a])
})

test('a batched trip: each delivery is handled on its own', async () => {
  await offline(raviId)
  await offline(samId)
  const b = await order()
  const c = await order()
  const p = await order()
  // Sam holds three: two still at the store, one picked up.
  await sql(`update deliveries set status = 'assigned', rider_id = $1, assigned_at = now(), offered_to = null
             where order_id = any ($2)`, [samId, [b, c, p]])
  await sql(`update deliveries set status = 'picked_up' where order_id = $1`, [p])
  await sql(`update orders set status = 'out_for_delivery' where id = $1`, [p])
  await online(samId)
  await silence(samId)
  await service('redispatch_all')
  for (const o of [b, c]) {
    const d = await delivery(o)
    assert.equal(d.rider_id, null)
    assert.ok(['pending', 'offered'].includes(d.status))
    assert.notEqual(d.offered_to, samId)
  }
  const pd = await delivery(p)
  assert.deepEqual([pd.status, pd.rider_id, pd.flagged], ['picked_up', samId, true])
  const [note] = (await kinds(samId, 'delivery_reassigned')).slice(-1)
  assert.deepEqual(note.data.order_ids.sort(), [b, c].sort())
  await sql(`update deliveries set status = 'cancelled', rider_id = null, offered_to = null where order_id = any ($1)`, [[b, c, p]])
})

test('a rider switched offline (e.g. KYC rejected) while holding an order loses it; going offline by choice is refused',
  async () => {
    await sam('rider_ping', STORE)
    await sql(`update deliveries set status = 'cancelled' where status in ('pending', 'offered')`)
    const o = await order()
    assert.equal((await delivery(o)).offered_to, samId)
    await sam('rider_accept', { p_order: o })
    await fails(sam('rider_set_online', { p_online: false }), 'FINISH_ACTIVE')
    await offline(samId)
    await service('redispatch_all')
    const d = await delivery(o)
    assert.deepEqual([d.rider_id, d.status], [null, 'pending'], 'nobody else is free, so it waits for the next round')
    assert.deepEqual([d.declined_by, d.rescued_from], [[], [samId]], 'the decline list was cleared; the rescue is kept')
    const [ev] = await sql(`select data from order_events where order_id = $1 and kind = 'rider_passed'`, [o])
    assert.deepEqual(ev.data, { rider_id: samId, reason: 'silent' })
    const [note] = await sql(`select body, data from notifications where user_id = $1 and kind = 'delivery_reassigned'
                              order by created_at desc limit 1`, [samId])
    assert.deepEqual(note.data.order_ids, [o])
    assert.match(note.body, /^You went offline/)

    // Back online and pinging, with nobody else free: still never offered it again.
    await sam('rider_set_online', { p_online: true, ...STORE })
    await sam('rider_ping', STORE)
    await service('redispatch_all')
    const again = await delivery(o)
    assert.deepEqual([again.status, again.offered_to, again.rider_id], ['pending', null, null])
    assert.deepEqual(again.rescued_from, [samId])
    await sql(`update deliveries set status = 'cancelled' where order_id = $1`, [o])
  })

test('a combined pair stays together: the joined order waits, then re-joins whoever takes the first', async () => {
  n += 1
  const who = as(await user(`9198111017${String(n).padStart(2, '0')}`))
  const home = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: `${n}A` } })
  const place = async () => (await who('place_order', { p_address: home.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  const first = await place()
  await sam('rider_accept', { p_order: first })
  const second = await place()
  assert.deepEqual([(await delivery(second)).rider_id, (await delivery(second)).combined_with], [samId, first])

  await online(raviId)
  await silence(samId)
  await service('redispatch_all')
  assert.equal((await delivery(first)).offered_to, raviId)
  const waiting = await delivery(second)
  assert.deepEqual([waiting.status, waiting.offered_to, waiting.combined_with], ['pending', null, first])
  await service('redispatch_all')
  assert.equal((await delivery(second)).offered_to, null, 'no second rider while the first order looks for one')

  await ravi('rider_accept', { p_order: first })
  await service('redispatch_all')
  for (const o of [first, second]) assert.equal((await delivery(o)).rider_id, raviId)
  assert.equal((await delivery(second)).combined_with, first)
  await sql(`update deliveries set status = 'cancelled' where order_id = any ($1)`, [[first, second]])
})

test('the sweep uses rider_silent_s as set', async () => {
  const admin = as(adminId)
  await sql(`update deliveries set status = 'cancelled' where status in ('pending', 'offered')`)
  await offline(raviId)
  await sam('rider_set_online', { p_online: true, ...STORE })
  const o = await order()
  await sam('rider_accept', { p_order: o })
  await admin('ops_set_config', { p_key: 'rider_silent_s', p_value: 300 })
  await silence(samId) // 3 minutes
  await service('redispatch_all')
  assert.equal((await delivery(o)).rider_id, samId, 'under 5 minutes: kept')
  await admin('ops_set_config', { p_key: 'rider_silent_s', p_value: 120 })
  await service('redispatch_all')
  assert.equal((await delivery(o)).rider_id, null, 'over 2 minutes: moved')
})

test('rider_silent_s is a whole number of seconds from 120 to 900, set by ops only', async () => {
  const admin = as(adminId)
  for (const bad of [30, 60, 119, 901, 150.5, '120']) {
    await fails(admin('ops_set_config', { p_key: 'rider_silent_s', p_value: bad }), 'BAD_SETTING')
  }
  await admin('ops_set_config', { p_key: 'rider_silent_s', p_value: 180 })
  await fails(sam('ops_set_config', { p_key: 'rider_silent_s', p_value: 120 }), 'NOT_ALLOWED')
  for (const fn of ['_rider_rescue', 'redispatch_all']) {
    await assert.rejects(sam(fn, {}), (e) => e.status === 403 && /permission denied/.test(e.message))
  }
})
