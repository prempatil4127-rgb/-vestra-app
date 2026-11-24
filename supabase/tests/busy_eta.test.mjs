// Honest busy-time estimate (migration 154): next to each delivery time the customer reads, eta_max and busy. Quiet:
// eta + 3. Short of riders (measured like surge): eta + 3 + 5 a waiting order, at most + 20. Old keys stay as they were.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const samId = await user('919000000004')
const sam = as(samId)
const asha = as(await user('919811102101'))
const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [kajal.id])
const ashaHome = await asha('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '1A' } })
const bag = [{ sku_id: kajal.id, qty: 1 }]
const quote = () => asha('quote_order', { p_address: ashaHome.id, p_items: bag, p_mode: 'rider' })
const home = async () => (await asha('my_addresses'))[0]
const here = () => asha('serviceability', { p_lat: 18.5620, p_lng: 73.7900 })
const store = async () => (await sql('select _search_store($1) as s', [ashaHome.store_id]))[0].s
let n = 0
const order = async () => {
  n += 1
  const who = as(await user(`9198111021${String(n + 10).padStart(2, '0')}`))
  const a = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: `${n}D` } })
  const o = (await who('place_order', { p_address: a.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: bag })).order_id
  return { id: o, as: who }
}
const range = (x) => [x.eta_max - x.eta_min, x.busy]
const all = async () => [range(await home()), range(await quote()), range(await here()), range(await store())]

test('quiet: a narrow range, not busy, and every old key as it was', async () => {
  await sam('rider_set_online', { p_online: true, ...STORE })
  assert.deepEqual(await all(), Array(4).fill([3, false]))
  const a = await home()
  const q = await quote()
  const s = await here()
  assert.deepEqual([a.eta_min, a.rider_wait_min, a.no_riders, a.store_open], [12, 0, false, true])
  assert.deepEqual([q.eta_min, q.express_eta_min, q.rider_wait_min, q.no_riders, q.store_open, q.surge_fee],
                   [12, 12, 0, false, true, 0])
  assert.deepEqual([s.eta_min, s.rider_wait_min, s.no_riders, s.open], [12, 0, false, true])
  for (const [obj, keys] of [
    [a, ['id', 'serviceable', 'store_id', 'store_name', 'eta_min', 'catalog_eta_min', 'rider_wait_min', 'no_riders',
         'store_open', 'next_open_at', 'drone_available', 'drone_eta_min']],
    [q, ['ok', 'store_id', 'zone_id', 'lines', 'subtotal', 'delivery_fee', 'surge_fee', 'discount', 'total', 'eta_min',
         'express', 'express_eta_min', 'catalog_eta_min', 'rider_wait_min', 'no_riders', 'mode', 'store_open',
         'pay_at_door_max']],
    [s, ['serviceable', 'open', 'no_riders', 'rider_wait_min', 'store_id', 'eta_min', 'catalog_eta_min', 'delivery_fee']],
    [await store(), ['id', 'name', 'eta_min', 'express_eta_min', 'rider_wait_min', 'no_riders', 'serviceable', 'open']]]) {
    for (const k of keys) assert.ok(k in obj, `${k} kept`)
  }
})

let first
test('short of riders: busy, and the range widens with each waiting order, capped', async () => {
  first = await order()
  await sql(`update deliveries set status = 'assigned', rider_id = $1, offered_to = null where order_id = $2`,
            [samId, first.id])
  assert.deepEqual(await all(), Array(4).fill([8, true]), 'no free rider for the next order')
  const q = await quote()
  assert.equal(q.eta_min, 12 + 20, 'eta itself is unchanged: the queue (rider_wait_min) was already in it')

  const waiting = await order()
  assert.deepEqual(range(await quote()), [13, true])
  const detail = await waiting.as('order_detail', { p_order: waiting.id })
  assert.equal(detail.busy, true, 'still waiting for a rider while the store is short')
  assert.equal((Date.parse(detail.eta_max_at) - Date.parse(detail.eta_at)) / 60000, 8, 'its own wait is not counted twice')

  for (let i = 0; i < 3; i++) await order()
  assert.deepEqual(range(await quote()), [20, true], 'never more than 20 minutes wide')
})

test('an order with a rider is not "busy"; its eta_at is unchanged', async () => {
  const detail = await first.as('order_detail', { p_order: first.id })
  assert.equal(detail.busy, false)
  assert.equal((Date.parse(detail.eta_max_at) - Date.parse(detail.eta_at)) / 60000, 3)
  const [{ eta_at: etaAt }] = await sql('select eta_at from orders where id = $1', [first.id])
  assert.equal(Date.parse(detail.eta_at), etaAt.getTime())
  assert.equal(detail.delivery.signal_lost, false)
})
