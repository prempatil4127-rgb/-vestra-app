// Live delivery time: the rider time shown to customers grows while every rider is busy, and a store paused because
// no rider is online refuses rider orders with NO_RIDERS (drone orders still go). Surge stays as it was.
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
const sku = async (title) => (await sql(`select s.id from skus s join products p on p.id = s.product_id
                                         where p.title = $1 order by s.size, s.colour limit 1`, [title]))[0]

const BANER_STORE = { lat: 18.5590, lng: 73.7868 }
const MEGAPOLIS = { lat: 18.5800, lng: 73.6930 }
const admin = as(await user('919000000001'))
const samId = await user('919000000004')
const sam = as(samId)
const asha = as(await user('919811100301'))
const ravi = as(await user('919811100302'))
const kajal = await sku('Smudge-proof Kajal') // on the Express shelf
const bag = [{ sku_id: kajal.id, qty: 1 }]
// Open all day, whatever time the tests run.
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update app_config set value = 'true' where key = 'surge_enabled'`)
const ashaHome = await asha('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '1A' } })
const raviHome = await ravi('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '2B' } })
const quote = (who, address, mode = 'rider') => who('quote_order', { p_address: address.id, p_items: bag, p_mode: mode })
const order = (who, address, extra = {}) => who('place_order', {
  p_address: address.id, p_items: bag, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door', ...extra })
const home = async (who) => (await who('my_addresses'))[0]
const minutes = async (orderId) => Number((await sql(
  `select round(extract(epoch from eta_at - placed_at) / 60) as m from orders where id = $1`, [orderId]))[0].m)

test('a free rider: the zone time with no wait', async () => {
  await sam('rider_set_online', { p_online: true, p_lat: BANER_STORE.lat, p_lng: BANER_STORE.lng })
  const a = await home(asha)
  assert.deepEqual([a.eta_min, a.rider_wait_min, a.no_riders, a.store_open], [12, 0, false, true])
  const q = await quote(asha, ashaHome)
  assert.deepEqual([q.eta_min, q.express_eta_min, q.rider_wait_min, q.no_riders, q.store_open], [12, 12, 0, false, true])
  const s = await asha('serviceability', { p_lat: 18.5620, p_lng: 73.7900 })
  assert.deepEqual([s.eta_min, s.rider_wait_min, s.no_riders, s.open], [12, 0, false, true])
})

test('the only rider busy with nothing waiting: one delivery round more (12 + 20)', async () => {
  const first = await order(asha, ashaHome)
  assert.equal(await minutes(first.order_id), 12)
  await sql(`update deliveries set status = 'assigned', rider_id = $1, offered_to = null where order_id = $2`, [samId, first.order_id])
  const a = await home(ravi)
  assert.deepEqual([a.eta_min, a.rider_wait_min, a.catalog_eta_min >= 32], [32, 20, true])
  const q = await quote(ravi, raviHome)
  assert.deepEqual([q.eta_min, q.express_eta_min, q.rider_wait_min], [32, 32, 20])
  assert.equal(q.surge_fee, 1500, 'surge as before: no free rider for the next order')

  const second = await order(ravi, raviHome, { p_expected_total: q.total })
  assert.equal(await minutes(second.order_id), 32, 'the order promises what home and the bag showed')
})

test('one busy rider and one order already waiting: two rounds (12 + 40); a shorter round is a config change', async () => {
  const a = await home(asha)
  assert.deepEqual([a.eta_min, a.rider_wait_min], [52, 40])
  await admin('ops_set_config', { p_key: 'rider_cycle_min', p_value: 15 })
  assert.equal((await home(asha)).eta_min, 12 + 30)
  await admin('ops_set_config', { p_key: 'rider_cycle_min', p_value: 20 })
})

test('rider_cycle_min only takes whole minutes from 5 to 120, and only from ops', async () => {
  for (const bad of [4, 121, 12.5, '20', true]) {
    await fails(admin('ops_set_config', { p_key: 'rider_cycle_min', p_value: bad }), 'BAD_SETTING')
  }
  await assert.rejects(asha('ops_set_config', { p_key: 'rider_cycle_min', p_value: 1 }))
  await assert.rejects(sam('ops_set_config', { p_key: 'rider_cycle_min', p_value: 1 }))
  assert.equal((await sql(`select value from app_config where key = 'rider_cycle_min'`))[0].value, 20)
})

test('no rider online: the store pauses for no riders, says so, and refuses rider orders (not drone ones)', async () => {
  await sql(`update rider_profiles set last_seen_at = now() - interval '5 minutes'`)
  await sql(`update app_config set value = '0' where key = 'load_hold_seconds'`)
  await sql(`update app_config set value = 'true' where key = 'load_pause_no_riders'`)
  await service('store_load_check')

  const a = await home(asha)
  assert.deepEqual([a.store_open, a.no_riders, a.next_open_at, a.eta_min, a.rider_wait_min], [false, true, null, 12, 0])
  const s = await asha('serviceability', { p_lat: 18.5620, p_lng: 73.7900 })
  assert.deepEqual([s.open, s.no_riders], [false, true])
  const store = (await sql(`select _search_store($1) as s`, [ashaHome.store_id]))[0].s
  assert.deepEqual([store.open, store.no_riders], [false, true])

  const q = await quote(asha, ashaHome)
  assert.deepEqual([q.store_open, q.no_riders], [false, true])
  assert.equal(q.surge_fee, 1500, 'surge unchanged')
  await fails(order(asha, ashaHome), 'NO_RIDERS')
  await fails(order(asha, ashaHome, { p_when_open: true }), 'NO_RIDERS')
  await assert.rejects(order(asha, ashaHome), (e) => e.hint === 'No riders are free right now. Try again in a few minutes.')

  // A drone needs no rider: the Hinjewadi store (paused for no riders too) still takes drone orders.
  const pad = await asha('save_address', { p: { ...MEGAPOLIS, flat: 'C-9' } })
  assert.equal(pad.no_riders, true)
  const dq = await quote(asha, pad, 'drone')
  assert.deepEqual([dq.store_open, dq.no_riders, dq.drone_available], [true, true, true])
  assert.equal((await quote(asha, pad)).store_open, false, 'rider delivery from there is closed')
  const drone = await asha('place_order', { p_address: pad.id, p_items: bag, p_mode: 'drone', p_try_at_door: false,
                                            p_payment: 'online' })
  assert.ok(drone.order_id)

  // A rider comes back: the store reopens and the no-riders flag clears.
  await sam('rider_set_online', { p_online: true, p_lat: BANER_STORE.lat, p_lng: BANER_STORE.lng })
  await service('store_load_check')
  const back = await home(ravi)
  assert.deepEqual([back.store_open, back.no_riders], [true, false])
})
