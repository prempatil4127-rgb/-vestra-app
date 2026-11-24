// Live updates: triggers write one live_events row per person who should refresh; each person reads only their own
// rows; rider pings reach the customer at most once per order every 5 seconds; old rows are purged.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const managerId = await user('919000000002')
const staffId = await user('919000000003')
const staff = as(staffId)
const riderId = await user('919000000004')
const rider = as(riderId)
const ninaId = await user('919811101451')
const nina = as(ninaId)
const otherId = await user('919811101452')
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)

const events = async (topic, ref) => (await sql(
  'select user_id from live_events where topic = $1 and ref = $2 order by id', [topic, ref])).map((r) => r.user_id)
const asUser = (uid, q) => db.transaction(async (tx) => {
  await tx.query(`select set_config('request.jwt.claim.sub', $1, true)`, [uid])
  await tx.exec('set local role authenticated')
  return (await tx.query(q)).rows
})
let orderId

test('placing an order: the picker hears "pick", the offered rider "delivery_offer", the customer "delivery"', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  const home = await nina('save_address', { p: { lat: 18.562, lng: 73.79, flat: '7A' } })
  orderId = (await nina('place_order', { p_address: home.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] })).order_id
  assert.deepEqual(await events('pick', orderId), [staffId])
  assert.deepEqual(await events('delivery_offer', orderId), [riderId])
  assert.ok((await events('delivery', orderId)).includes(ninaId))
})

test('the rider accepting: customer and rider hear "delivery"', async () => {
  await sql('delete from live_events')
  await rider('rider_accept', { p_order: orderId })
  assert.deepEqual((await events('delivery', orderId)).sort(), [ninaId, riderId].sort())
})

test('a status change reaches the customer, picker, rider and store managers, nobody else', async () => {
  await sql('delete from live_events')
  await staff('floor_start', { p_order: orderId })
  const got = await events('order', orderId)
  assert.deepEqual([...got].sort(), [ninaId, staffId, riderId, managerId].sort())
  assert.ok(!got.includes(otherId))
})

test('a floor task given to someone reaches them', async () => {
  const [t] = await sql(`insert into floor_tasks (store_id, kind, ref_id, status, assigned_to)
                         select id, 'count', gen_random_uuid(), 'active', $1 from stores where code = 'PNQ-BAN-01' returning id`, [staffId])
  assert.deepEqual(await events('floor_task', t.id), [staffId])
})

test('people read only their own events and can\'t write any', async () => {
  const mine = await asUser(ninaId, 'select user_id from live_events')
  assert.ok(mine.length > 0)
  assert.ok(mine.every((r) => r.user_id === ninaId))
  assert.deepEqual(await asUser(otherId, 'select * from live_events'), [])
  await assert.rejects(asUser(otherId, `insert into live_events (user_id, topic) values ('${otherId}', 'order')`))
  await assert.rejects(asUser(ninaId, 'delete from live_events'))
  await assert.rejects(asUser(ninaId, `update live_events set topic = 'x'`))
})

test('rider location: once per order every 5 seconds, only while the delivery is active', async () => {
  await sql('delete from live_events')
  const ping = () => sql(`insert into rider_locations (rider_id, order_id, location)
                          values ($1, $2, st_setsrid(st_makepoint(73.787, 18.56), 4326)::geography)`, [riderId, orderId])
  await ping()
  await ping()
  await ping()
  assert.deepEqual(await events('rider_location', orderId), [ninaId], 'three pings, one event')
  await sql(`update live_events set created_at = now() - interval '6 seconds' where topic = 'rider_location'`)
  await ping()
  assert.equal((await events('rider_location', orderId)).length, 2, 'a ping after 5 s is a new event')
  await sql(`update live_events set created_at = now() - interval '6 seconds' where topic = 'rider_location'`)
  await sql(`insert into rider_locations (rider_id, order_id, location)
             values ($1, $2, st_setsrid(st_makepoint(73.787, 18.56), 4326)::geography)`, [otherId, orderId])
  assert.equal((await events('rider_location', orderId)).length, 2, 'not this order\'s rider: no event')
})

test('rows older than a day are purged, by the server only', async () => {
  await sql(`update live_events set created_at = now() - interval '25 hours' where topic = 'rider_location'`)
  const before = (await sql('select count(*)::int as n from live_events'))[0].n
  await assert.rejects(nina('live_events_purge', {}), (e) => e.status === 403)
  assert.equal(await rpc(db, { role: 'service_role' }, 'live_events_purge', {}), 2)
  assert.equal((await sql('select count(*)::int as n from live_events'))[0].n, before - 2)
})
