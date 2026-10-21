// Back to store: after a delivery a rider gets no new offers until they confirm they're back at their store.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message}`)
  return true
})

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const admin = as(await user('919000000001'))
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const customer = as(await user('919811100078'))
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3A' } })
const place = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id

let first
test('an active order carries its promised time and keeps the rider online', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  first = await place()
  const jobs = await rider('rider_jobs')
  assert.equal(jobs.offer.order_id, first)
  assert.equal(jobs.returning, false)
  assert.equal(jobs.back_at_store_m, 150, 'the picker plan\'s cash radius (20261021000067)')
  await rider('rider_accept', { p_order: first })
  assert.ok((await rider('rider_jobs')).active[0].eta_at)
  await fails(rider('rider_set_online', { p_online: false }), 'FINISH_ACTIVE')
})

test('after delivering, the rider is returning and gets no offers until back at the store', async () => {
  const [{ order_no }] = await sql('select order_no from orders where id = $1', [first])
  await staff('store_start_picking', { p_order: first })
  await staff('store_mark_packed', { p_order: first, p_scanned: [item.barcode] })
  await rider('rider_pickup', { p_order: first, p_code: order_no })
  await rider('rider_arrived', { p_order: first, ...DROP })
  await rider('rider_finalize', { p_order: first, p_returned: [] })
  await rider('dev_pay_door', { p_order: first })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [first])
  assert.deepEqual(await rider('rider_complete', { p_order: first, p_otp: otp }), { ok: true })

  const second = await place()
  let jobs = await rider('rider_ping', DROP).then(() => rider('rider_jobs'))
  assert.equal(jobs.returning, true)
  assert.equal(jobs.offer, null, 'no offer while returning')
  assert.equal((await admin('ops_fleet')).riders.find((r) => r.name === 'Sameer Shaikh').state, 'returning')

  await fails(rider('rider_back_at_store', DROP), 'NOT_AT_STORE')
  jobs = await rider('rider_back_at_store', STORE)
  assert.equal(jobs.returning, false)
  assert.equal(jobs.offer.order_id, second, 'waiting order offered once back')
})

test('ops can widen the back-at-store radius in Settings', async () => {
  await sql(`update rider_profiles set returning_since = now() where user_id = (select id from profiles where phone like '%9000000004')`)
  await admin('ops_set_config', { p_key: 'back_at_store_m', p_value: 1000 })
  assert.equal((await rider('rider_back_at_store', DROP)).returning, false)
})
