// Combined delivery: a second order to the same address joins the rider who hasn't left with the first one yet.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const staff = as(await user('919000000003'))
const riderId = await user('919000000004')
const rider = as(riderId)
const nina = as(await user('919811101401'))
const [kajal] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
const order = (address) => nina('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false,
  p_payment: 'pay_at_door', p_items: [{ sku_id: kajal.id, qty: 1 }] }).then((r) => r.order_id)
const delivery = async (o) => (await sql('select status, rider_id, combined_with from deliveries where order_id = $1', [o]))[0]

test('the second order to the same address goes to the same rider, marked as coming together', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  const home = await nina('save_address', { p: { lat: 18.562, lng: 73.79, flat: '7A' } })
  const first = await order(home)
  await rider('rider_accept', { p_order: first })

  const second = await order(home)
  assert.deepEqual(await delivery(second), { status: 'assigned', rider_id: riderId, combined_with: first })
  const fees = await sql('select delivery_fee, total, subtotal, discount from orders where id = any($1) order by placed_at', [[first, second]])
  assert.ok(Number(fees[0].delivery_fee) > 0, 'the first order pays for the trip')
  assert.deepEqual([Number(fees[1].delivery_fee), Number(fees[1].total)], [0, Number(fees[1].subtotal) - Number(fees[1].discount)],
    'the joining order pays no delivery fee')
  const [firstNo, secondNo] = await Promise.all([first, second].map(async (o) => (await nina('order_detail', { p_order: o })).order_no))
  assert.equal((await nina('order_detail', { p_order: second })).together_with, firstNo)
  assert.equal((await nina('order_detail', { p_order: first })).together_with, secondNo, 'both orders show the link')
  const jobs = (await rider('rider_jobs', {})).active
  assert.deepEqual(jobs.map((j) => j.order_no).sort(), [firstNo, secondNo].sort())
  assert.equal(jobs.find((j) => j.order_id === second).together_with, firstNo)
  const work = await nina('save_address', { p: { lat: 18.5625, lng: 73.7905, flat: '8W' } })
  for (const o of [first, second]) {
    await assert.rejects(nina('order_change_address', { p_order: o, p_address: work.id }), (e) => e.message === 'ORDER_COMBINED')
  }
})

test('no joining once the rider has left the store, or for another address', async () => {
  const home = (await nina('my_addresses', {}))[0]
  await sql(`update deliveries set status = 'picked_up' where rider_id = $1`, [riderId]) // out on the road now
  const late = await order(home)
  assert.equal((await delivery(late)).combined_with, null, 'the rider already left the store')

  await sql(`update deliveries set status = 'assigned', rider_id = $1, offered_to = null where order_id = $2`, [riderId, late])
  const far = await nina('save_address', { p: { lat: 18.5605, lng: 73.7885, flat: '2Z' } })
  assert.equal((await delivery(await order(far))).combined_with, null, 'another address goes out on its own')
  assert.equal((await delivery(await order(home))).combined_with, late, 'the same address still joins')
})

test('a joining order paid online gets its delivery fee back', async () => {
  const home = (await nina('my_addresses', {}))[0]
  const placed = await nina('place_order', { p_address: home.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'online', p_items: [{ sku_id: kajal.id, qty: 1 }] })
  const [before] = await sql('select delivery_fee from orders where id = $1', [placed.order_id])
  await nina('dev_pay', { p_order: placed.order_id })
  assert.ok((await delivery(placed.order_id)).combined_with, 'it joined the trip')
  const refunds = await sql('select amount, reason from refunds where order_id = $1', [placed.order_id])
  assert.deepEqual(refunds.map((r) => Number(r.amount)), [Number(before.delivery_fee)])
  assert.match(refunds[0].reason, /Delivery fee off/)
})
