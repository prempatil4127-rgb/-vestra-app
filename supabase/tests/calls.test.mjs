// Masked calls: only an order's customer and its assigned rider, only while the delivery is under way.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const numbers = (order, caller) => rpc(db, { role: 'service_role' }, 'call_numbers', { p_order: order, p_caller: caller })
const unavailable = (p) => assert.rejects(p, (e) => e.message === 'CALL_UNAVAILABLE')

const customerId = await user('919811100001')
const riderId = await user('919000000004')
const strangerId = await user('919811100002')
const customer = as(customerId)
const rider = as(riderId)

const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9C' } })
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
await rider('rider_set_online', { p_online: true, p_lat: 18.559, p_lng: 73.7868 })
const order = (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: sku.id, qty: 1 }], p_mode: 'rider',
                                               p_try_at_door: false, p_payment: 'pay_at_door' })).order_id

test('no calls until a rider has the order', async () => {
  await unavailable(numbers(order, customerId))
})

test('customer and rider reach each other; nobody else can', async () => {
  await rider('rider_accept', { p_order: order })
  assert.deepEqual(await numbers(order, customerId), { from: '919811100001', to: '919000000004' })
  assert.deepEqual(await numbers(order, riderId), { from: '919000000004', to: '919811100001' })
  await unavailable(numbers(order, strangerId))
  await assert.rejects(customer('call_numbers', { p_order: order, p_caller: customerId }), (e) => e.status === 403,
    'apps can never read the numbers themselves')
})

test('calls stop once the order is delivered', async () => {
  await sql(`update orders set status = 'delivered' where id = $1`, [order])
  await unavailable(numbers(order, customerId))
})
