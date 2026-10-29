// Refunds on cash paid at the door: Razorpay can't send them, so the shopper picks the Vestra wallet (instant) or a
// UPI ID that ops pay by hand and mark paid in Console. Failed refunds can be marked paid too.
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

const admin = as(await user('919000000001'))
const meeraId = await user('919811102101')
const meera = as(meeraId)
const [item] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await meera('save_address', { p: { lat: 18.562, lng: 73.79, flat: '6F' } })

// An order the shopper paid for in cash at the door (the payment row rider_take_cash saves), then a refund on it.
async function cashRefund(amount) {
  const order = (await meera('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }], p_mode: 'rider',
                                              p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  await sql(`insert into payments (order_id, purpose, method, amount, status, paid_at)
             values ($1, 'at_door', 'cash', $2, 'captured', now())`, [order, amount])
  const [{ id }] = await sql(`select _refund($1, $2, 'Returned: did not fit') as id`, [order, amount])
  return id
}
const mine = async (id) => (await meera('my_refunds', {})).find((r) => r.id === id)
const balance = async () => (await meera('my_wallet', {})).balance

test('a cash refund skips Razorpay and asks the shopper to pick', async () => {
  const id = await cashRefund(5000)
  assert.equal((await service('refunds_to_process', {})).some((r) => r.refund_id === id), false, 'never sent to Razorpay')
  assert.equal((await mine(id)).needs_choice, true)
  const [note] = await sql(`select body from notifications where user_id = $1 and kind = 'refund_choice'`, [meeraId])
  assert.match(note.body, /Account › Refunds/)
})

test('picking the wallet pays it straight away, once', async () => {
  const id = await cashRefund(4000)
  const before = await balance()
  await meera('choose_refund', { p_refund: id })
  assert.equal(await balance(), before + 4000)
  assert.deepEqual([(await mine(id)).status, (await mine(id)).needs_choice], ['processed', false])
  await fails(meera('choose_refund', { p_refund: id }), 'REFUND_CHOSEN')
})

test('a UPI pick waits in Console until ops pay it and add the reference', async () => {
  const id = await cashRefund(3000)
  await fails(meera('choose_refund', { p_refund: id, p_upi: 'not a upi' }), 'BAD_UPI')
  await meera('choose_refund', { p_refund: id, p_upi: 'meera@okaxis' })
  assert.deepEqual([(await mine(id)).status, (await mine(id)).upi], ['processing', 'meera@okaxis'])

  const row = (await admin('ops_refunds', { p_status: 'processing' })).find((r) => r.id === id)
  assert.deepEqual([row.cash, row.upi], [true, 'meera@okaxis'])
  await fails(meera('ops_mark_refund_paid', { p_refund: id, p_ref: 'UTR123456' }), 'NOT_ALLOWED')
  await fails(admin('ops_mark_refund_paid', { p_refund: id, p_ref: 'x' }), 'BAD_REF')
  await admin('ops_mark_refund_paid', { p_refund: id, p_ref: 'UTR123456' })
  assert.equal((await mine(id)).status, 'processed')
  const [{ payout_ref }] = await sql('select payout_ref from refunds where id = $1', [id])
  assert.equal(payout_ref, 'UTR123456')
})

test('ops can close a failed refund by hand, but not one still going through', async () => {
  const id = await cashRefund(2000)
  await fails(admin('ops_mark_refund_paid', { p_refund: id, p_ref: 'UTR999999' }), 'REFUND_NOT_PAYABLE') // no pick yet
  await sql(`update refunds set status = 'failed' where id = $1`, [id])
  await admin('ops_mark_refund_paid', { p_refund: id, p_ref: 'UTR999999' })
  assert.equal((await mine(id)).status, 'processed')
})
