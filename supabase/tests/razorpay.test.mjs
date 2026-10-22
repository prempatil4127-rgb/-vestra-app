// Checks the Razorpay webhook and refund logic against the real database (PGlite), with Razorpay faked.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { handleWebhook, hmacSha256, processRefunds } from '../functions/_shared/razorpay.ts'

const SECRET = 'whsec_test'
const db = await createDb()
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const uid = (await db.query(`insert into auth.users (phone) values ('919811111111') returning id`)).rows[0].id
const me = (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const send = async (event) => {
  const body = JSON.stringify(event)
  return handleWebhook(body, await hmacSha256(SECRET, body), SECRET, service)
}

const address = await me('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4B' } })
const sku = (await db.query(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)).rows[0].id
const order = await me('place_order', { p_address: address.id, p_items: [{ sku_id: sku, qty: 2 }], p_mode: 'rider',
                                        p_try_at_door: false, p_payment: 'online' })
await service('register_payment_order', { p_order: order.order_id, p_provider_order: 'order_ABC' })

test('rejects webhooks without a valid signature', async () => {
  const body = JSON.stringify({ event: 'payment.captured' })
  assert.equal(await handleWebhook(body, 'bad', SECRET, service), 401)
  assert.equal(await handleWebhook(body, null, SECRET, service), 401)
})

test('payment.captured confirms the order, and a repeat is harmless', async () => {
  const event = { event: 'payment.captured', payload: { payment: { entity: { id: 'pay_1', order_id: 'order_ABC', method: 'upi', amount: order.total } } } }
  assert.equal(await send(event), 200)
  assert.equal(await send(event), 200)
  const d = await me('order_detail', { p_order: order.order_id })
  assert.equal(d.status, 'confirmed')
  assert.equal(d.payment_status, 'paid')
})

test('refunds go to Razorpay and are marked processed by the webhook', async () => {
  await me('cancel_order', { p_order: order.order_id })
  const calls = []
  const fakeRazorpay = { refund: async (paymentId, amount, notes) => (calls.push({ paymentId, amount, notes }), { id: 'rfnd_1', status: 'processed' }) }
  assert.equal(await processRefunds(service, fakeRazorpay), 1)
  assert.equal(calls[0].paymentId, 'pay_1')
  assert.equal(calls[0].amount, order.total)
  assert.equal(await processRefunds(service, fakeRazorpay), 0, 'not sent twice')
  await send({ event: 'refund.processed', payload: { refund: { entity: { id: 'rfnd_1', notes: { refund_id: calls[0].notes.refund_id } } } } })
  assert.equal((await me('order_detail', { p_order: order.order_id })).payment_status, 'refunded')
})

test('unknown events are acknowledged', async () => {
  assert.equal(await send({ event: 'order.paid', payload: {} }), 200)
})

// A refund waiting to go out, on the order paid above (Razorpay is faked, so the amount doesn't matter).
const newRefund = async () => (await db.query(
  `insert into refunds (order_id, payment_id, amount, reason, status)
   select order_id, id, 100, 'test', 'processing' from payments where provider_order_id = 'order_ABC' returning id`)).rows[0].id

test('a refund Razorpay accepted is never sent again, even if recording it fails', async () => {
  const id = await newRefund()
  const calls = []
  const razorpay = { refund: async (_p, _a, notes) => (calls.push(notes.refund_id), { id: 'rfnd_2', status: 'created' }) }
  const failingRecord = (fn, args) => fn === 'mark_refund' ? Promise.reject(new Error('database down')) : service(fn, args)
  assert.equal(await processRefunds(failingRecord, razorpay), 1)
  assert.equal(await processRefunds(service, razorpay), 0, 'the next run does not resend it')
  assert.deepEqual(calls, [id])
  const [{ sent_at }] = (await db.query('select sent_at from refunds where id = $1', [id])).rows
  assert.ok(sent_at, 'stays claimed for a person to check')
})

test('a refund Razorpay turns down is tried again; one with no answer is not', async () => {
  const rejected = await newRefund()
  const reject = { refund: async () => { throw Object.assign(new Error('Razorpay /refund: bad request'), { status: 400 }) } }
  assert.equal(await processRefunds(service, reject), 0)
  const noAnswer = { refund: async () => { throw new TypeError('fetch failed') } }
  const calls = []
  const accept = { refund: async (_p, _a, notes) => (calls.push(notes.refund_id), { id: 'rfnd_3', status: 'created' }) }
  assert.equal(await processRefunds(service, accept), 1, 'the turned-down refund goes out on the next run')
  assert.deepEqual(calls, [rejected])

  const unknown = await newRefund()
  assert.equal(await processRefunds(service, noAnswer), 0)
  assert.equal(await processRefunds(service, accept), 0, 'no answer: never resent automatically')
  assert.ok(!calls.includes(unknown))
})

test('customers cannot release or claim refunds', async () => {
  await assert.rejects(me('refund_not_sent', { p_refund: await newRefund() }))
  await assert.rejects(me('refunds_to_process', {}))
})
