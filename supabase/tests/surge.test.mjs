// Surge: rider orders pay a high-demand fee when a store's free riders can't cover the orders waiting for one.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb({ surge: true })
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const BANER_STORE = { lat: 18.5590, lng: 73.7868 }
const admin = as(await user('919000000001'))
const rider = as(await user('919000000004'))
const asha = as(await user('919811100041'))
const ravi = as(await user('919811100042'))
const [lipTint] = await sql(`select s.id from skus s join products p on p.id = s.product_id
                             where p.title = 'Matte Lip Tint' and s.colour = 'Brick'`)
const bag = [{ sku_id: lipTint.id, qty: 1 }]
const ashaHome = await asha('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '5' } })
const raviHome = await ravi('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '6' } })
const quote = (who, address, mode = 'rider') => who('quote_order', { p_address: address.id, p_items: bag, p_mode: mode })
const order = (who, address, extra = {}) => who('place_order', {
  p_address: address.id, p_items: bag, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door', ...extra })

test('with no rider free, rider delivery carries the surge fee on top of the delivery fee', async () => {
  const q = await quote(asha, ashaHome)
  assert.equal(q.surge_fee, 1500)
  assert.equal(q.delivery_fee, 2900 + 1500)
  assert.equal(q.total, 34900 + 2900 + 1500)
  assert.deepEqual(await asha('store_surge', { p_store: ashaHome.store_id }), { surge_fee: 1500 })
})

test('a free rider at the store ends the surge', async () => {
  await rider('rider_set_online', { p_online: true, p_lat: BANER_STORE.lat, p_lng: BANER_STORE.lng })
  const q = await quote(asha, ashaHome)
  assert.equal(q.surge_fee, 0)
  assert.equal(q.delivery_fee, 2900)
})

test('once that rider has an order waiting on them, the next customer pays the surge, and the order keeps it', async () => {
  const first = await order(asha, ashaHome)
  assert.equal((await asha('order_detail', { p_order: first.order_id })).surge_fee, 0)

  const q = await quote(ravi, raviHome)
  assert.equal(q.surge_fee, 1500)
  const second = await order(ravi, raviHome, { p_expected_total: q.total })
  const detail = await ravi('order_detail', { p_order: second.order_id })
  assert.equal(detail.surge_fee, 1500)
  assert.equal(detail.delivery_fee, 2900 + 1500)
  assert.equal(detail.total, q.total)
  assert.equal(detail.amount_due, q.total, 'pay at the door includes the surge')

  const store = (await admin('ops_dashboard')).stores.find((s) => s.id === ashaHome.store_id)
  assert.equal(store.surge_fee, 1500)
  assert.equal(store.riders_free, 0)
})

test('a total that changed since the customer saw it is refused', async () => {
  const q = await quote(asha, ashaHome)
  await fails(order(asha, ashaHome, { p_expected_total: q.total - q.surge_fee }), 'PRICE_CHANGED')
})

test('drone deliveries never surge', async () => {
  const pad = await asha('save_address', { p: { lat: 18.5802, lng: 73.6932, society: 'Megapolis Sparklet', flat: 'C-1' } })
  assert.equal((await quote(asha, pad, 'drone')).surge_fee, 0)
  assert.equal((await quote(asha, pad)).surge_fee, 1500, 'the same address by rider does')
})

test('ops change the fee or switch surge off in Settings; bad values are refused', async () => {
  await admin('ops_set_config', { p_key: 'surge_fee', p_value: 1000 })
  assert.equal((await quote(ravi, raviHome)).surge_fee, 1000)
  await admin('ops_set_config', { p_key: 'surge_enabled', p_value: false })
  assert.equal((await quote(ravi, raviHome)).surge_fee, 0)
  await fails(admin('ops_set_config', { p_key: 'surge_fee', p_value: -5 }), 'BAD_SURGE_FEE')
  await fails(admin('ops_set_config', { p_key: 'surge_fee', p_value: 10.5 }), 'BAD_SURGE_FEE')
  await fails(admin('ops_set_config', { p_key: 'surge_enabled', p_value: 1 }), 'BAD_SETTING')
  await fails(asha('ops_set_config', { p_key: 'surge_fee', p_value: 0 }), 'NOT_ALLOWED')
})
