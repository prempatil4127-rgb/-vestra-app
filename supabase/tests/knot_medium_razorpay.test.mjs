// Gift cards and wallet-part-paid orders through the real Razorpay webhook and refund code (Razorpay faked).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { handleWebhook, hmacSha256, processRefunds } from '../functions/_shared/razorpay.ts'

const SECRET = 'whsec_test'
const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const uid = (await sql(`insert into auth.users (phone) values ('919811100901') returning id`))[0].id
const me = (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const send = async (event) => {
  const body = JSON.stringify(event)
  return handleWebhook(body, await hmacSha256(SECRET, body), SECRET, service)
}
const captured = (order, id, amount) =>
  ({ event: 'payment.captured', payload: { payment: { entity: { id, order_id: order, method: 'upi', amount } } } })

test('a captured gift card payment issues the code once; a wrong amount is refused', async () => {
  const card = await me('buy_gift_card', { p_amount: 50000, p_phone: '9811100902' })
  const pay = await me('begin_gift_card_payment', { p_card: card.gift_card_id })
  assert.equal(pay.amount, 50000)
  await service('register_gift_card_payment', { p_card: card.gift_card_id, p_provider_order: 'order_GIFT' })
  await assert.rejects(send(captured('order_GIFT', 'pay_g0', 49900)), /AMOUNT_MISMATCH/)
  assert.equal(await send(captured('order_GIFT', 'pay_g1', 50000)), 200)
  assert.equal(await send(captured('order_GIFT', 'pay_g1', 50000)), 200, 'a repeat is harmless')
  const [mine] = await me('my_gift_cards', {})
  assert.equal(mine.status, 'active')
  assert.match(mine.code, /^VG-/)
  await assert.rejects(me('begin_gift_card_payment', { p_card: card.gift_card_id }), /NOTHING_TO_PAY/)
})

test('an order part-paid from the wallet: Razorpay charges the rest, and a cancel sends only that back to Razorpay', async () => {
  await sql(`select _wallet_add($1, 10000, 'ops', 'Test credit')`, [uid])
  const address = await me('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9Z' } })
  const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
  const order = await me('place_order', { p_address: address.id, p_items: [{ sku_id: sku.id, qty: 2 }], p_mode: 'rider',
    p_try_at_door: false, p_payment: 'online', p_use_wallet: true })
  assert.equal(order.to_pay, order.total - 10000)
  assert.equal((await me('begin_online_payment', { p_order: order.order_id })).amount, order.to_pay)
  await service('register_payment_order', { p_order: order.order_id, p_provider_order: 'order_WAL' })
  assert.equal(await send(captured('order_WAL', 'pay_w1', order.to_pay)), 200)
  assert.equal((await me('order_detail', { p_order: order.order_id })).payment_status, 'paid')

  await me('cancel_order', { p_order: order.order_id })
  const calls = []
  const fake = { refund: async (paymentId, amount, notes) => (calls.push({ paymentId, amount }), { id: 'rfnd_w', status: 'processed', notes }) }
  assert.equal(await processRefunds(service, fake), 1, 'the wallet share is not sent to Razorpay')
  assert.deepEqual(calls, [{ paymentId: 'pay_w1', amount: order.to_pay }])
  assert.equal((await me('my_wallet', {})).balance, 10000, 'the wallet share is already back')
})
