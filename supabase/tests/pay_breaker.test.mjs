// Payment safety switch (migrations 169, 170): failed Razorpay orders trip it at 10 attempts in 5 minutes with half
// or more failed, from at least 5 shoppers; checkout then steers shoppers to pay at the door; it closes by itself; ops
// can force it; webhooks that confirm payments always go through; expiries and shopper-caused failures never count.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { handleWebhook, hmacSha256 } from '../functions/_shared/razorpay.ts'

const SECRET = 'whsec_test'
const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})
const send = async (event) => {
  const body = JSON.stringify(event)
  return handleWebhook(body, await hmacSha256(SECRET, body), SECRET, service)
}

const adminId = await user('919000000001')
const admin = as(adminId)
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 500, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]
const shopper = async (phone) => {
  const id = await user(phone)
  const who = as(id)
  const home = await who('save_address', { p: { lat: 18.562, lng: 73.79, flat: phone.slice(-2) } })
  const order = (extra = {}) => who('place_order', { p_address: home.id, p_items: bag, p_mode: 'rider',
                                                     p_try_at_door: false, p_payment: 'online', ...extra })
  return { id, who, home, order, quote: () => who('quote_order', { p_address: home.id, p_items: bag }) }
}
const me = await shopper('919811170001')
const crowd = []
for (let i = 2; i <= 7; i++) crowd.push(await shopper(`91981117000${i}`))
const state = () => admin('ops_pay_breaker')
const down = async () => (await state()).down
const alerts = async () => (await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'pay_breaker'`,
                                      [adminId]))[0].n
const fresh = async () => {
  await sql('delete from pay_outcomes')
  await admin('ops_pay_breaker', { p_mode: 'auto' })
}

// A shopper's online order with a Razorpay order, and Razorpay's payment.failed for it.
let n = 0
const razorpayOrder = async (p) => {
  n += 1
  const o = await p.order()
  await service('register_payment_order', { p_order: o.order_id, p_provider_order: `order_${n}` })
  return { ...o, rz: `order_${n}` }
}
const failedOn = (rz, extra = {}) => {
  n += 1
  return send({ event: 'payment.failed', payload: { payment: { entity: { id: `pay_${n}`, order_id: rz, ...extra } } } })
}
const failOrder = async (p, extra) => failedOn((await razorpayOrder(p)).rz, extra)
// Captured payments (the trigger on payments logs them, and does nothing else).
const paid = async (count) => {
  for (let i = 0; i < count; i++) {
    n += 1
    const [p] = await sql(`insert into payments (order_id, purpose, amount, provider_order_id)
                           select id, 'order', 100, $1 from orders limit 1 returning id`, [`order_paid_${n}`])
    await sql(`update payments set status = 'captured', paid_at = now() where id = $1`, [p.id])
  }
}

// An order whose Razorpay payment is under way before anything goes wrong.
const live = await razorpayOrder(me)

test('the payment.failed webhook needs a valid signature, and payment_failed is not a customer API', async () => {
  const body = JSON.stringify({ event: 'payment.failed', payload: { payment: { entity: { id: 'pay_x', order_id: live.rz } } } })
  assert.equal(await handleWebhook(body, 'bad', SECRET, service), 401)
  await assert.rejects(me.who('payment_failed', { p_provider_order: live.rz, p_provider_payment: 'pay_x' }))
  assert.equal((await sql('select count(*)::int as n from pay_outcomes'))[0].n, 0)
})

test('one shopper alone never trips it, and failures count once per Razorpay order', async () => {
  await fresh()
  const o = await razorpayOrder(me)
  for (let i = 0; i < 5; i++) assert.equal(await failedOn(o.rz), 200)
  assert.equal((await state()).last_5_min.failed, 1, 'five tries on one order are one failure')
  for (let i = 0; i < 11; i++) await failOrder(me)
  const s = await state()
  assert.equal(s.last_5_min.failed, 12)
  assert.equal(s.last_5_min.shoppers, 1)
  assert.equal(s.down, false, '12 of 12 failed, but all one shopper')
})

test('failures the shopper caused, or on an order already paid, do not count', async () => {
  await fresh()
  await failOrder(crowd[0], { error_source: 'customer', error_reason: 'payment_cancelled' })
  assert.equal((await state()).last_5_min.failed, 0, 'error_source customer is skipped')
  const o = await razorpayOrder(crowd[1])
  await sql(`update payments set status = 'captured' where provider_order_id = $1`, [o.rz])
  await failedOn(o.rz)
  assert.equal((await sql(`select count(*)::int as n from pay_outcomes where outcome = 'failed'`))[0].n, 0)
  // A failure first and a capture later on the same order: the order no longer counts as failed.
  await fresh()
  const later = await razorpayOrder(crowd[2])
  await failedOn(later.rz, { error_source: 'bank', error_reason: 'payment_failed' })
  assert.equal((await state()).last_5_min.failed, 1)
  await sql(`update payments set status = 'captured' where provider_order_id = $1`, [later.rz])
  assert.equal((await state()).last_5_min.failed, 0)
})

test('does not trip below 10 attempts, or below half failed', async () => {
  await fresh()
  for (let i = 0; i < 9; i++) await failOrder(crowd[i % 5])
  assert.equal(await down(), false, '9 failed orders from 5 shoppers are not enough attempts')
  await fresh()
  await paid(6)
  for (let i = 0; i < 5; i++) await failOrder(crowd[i])
  assert.equal(await down(), false, '5 of 11 failed')
  assert.equal((await me.quote()).online_pay_down, false)
})

test('trips at half failed from 5 shoppers, and tells ops once', async () => {
  const more = [await razorpayOrder(crowd[0]), await razorpayOrder(crowd[1]), await razorpayOrder(crowd[2])]
  await failOrder(crowd[5])  // 6 of 12 failed, from 6 shoppers
  const s = await state()
  assert.equal(s.down, true)
  assert.deepEqual([s.last_5_min.attempts, s.last_5_min.failed, s.last_5_min.shoppers], [12, 6, 6])
  assert.equal(await alerts(), 1)
  for (const o of more) await failedOn(o.rz)  // payments started before the trip keep failing
  assert.equal(await alerts(), 1, 'still once per trip')
})

test('while tripped, checkout steers to pay at the door', async () => {
  const q = await me.quote()
  assert.equal(q.online_pay_down, true)
  assert.match(q.online_pay_msg, /Pay at the door, or try again in 2 minutes/)
  await assert.rejects(me.order(), (e) => e.message === 'ONLINE_PAY_DOWN' && /Pay at the door/.test(e.hint))
  await assert.rejects(me.order({ p_payment: 'pay_at_door', p_try_at_door: true }),
                       (e) => e.message === 'ONLINE_PAY_DOWN' && /Turn off try at door/.test(e.hint), 'the try fee is paid online')
  assert.equal((await me.order({ p_payment: 'pay_at_door' })).status, 'confirmed', 'pay at the door still works')
  // Where pay at the door isn't allowed (here: above the limit), the hint only says to try again.
  await sql(`update app_config set value = '1' where key = 'pay_at_door_max'`)
  assert.match((await me.quote()).online_pay_msg, /^Online payment is having trouble\. Try again in 2 minutes\.$/)
  await assert.rejects(me.order(), (e) => e.message === 'ONLINE_PAY_DOWN' && !/door/.test(e.hint))
  await sql(`update app_config set value = '1000000' where key = 'pay_at_door_max'`)
})

test('while tripped, a try-at-door fee the wallet covers still goes through', async () => {
  const rich = crowd[5]
  await sql(`select _wallet_add($1, 100000, 'ops', 'test')`, [rich.id])
  const o = await rich.order({ p_payment: 'pay_at_door', p_try_at_door: true, p_use_wallet: true })
  assert.equal(o.pay_now, 0)
  assert.equal(o.status, 'confirmed')
  const wallet = await rich.order({ p_use_wallet: true })
  assert.equal(wallet.to_pay, 0, 'an online order the wallet pays in full goes through too')
})

test('webhooks confirming payments already under way still go through', async () => {
  const [{ total }] = await sql('select total from orders where id = $1', [live.order_id])
  assert.equal(await send({ event: 'payment.captured',
                            payload: { payment: { entity: { id: 'pay_live', order_id: live.rz, method: 'upi', amount: Number(total) } } } }), 200)
  const d = await me.who('order_detail', { p_order: live.order_id })
  assert.equal(d.status, 'confirmed')
  assert.equal(d.payment_status, 'paid')
})

test('closes by itself after pay_breaker_s, and old failures do not trip it again', async () => {
  // As if 121 seconds passed: the trip's end and every outcome move back.
  await sql(`update app_config set value = jsonb_set(value, '{until}', to_jsonb((value ->> 'until')::timestamptz - interval '121 seconds'))
             where key = 'pay_breaker'`)
  await sql(`update pay_outcomes set at = at - interval '121 seconds'`)
  assert.equal(await down(), false)
  assert.equal((await me.quote()).online_pay_down, false)
  assert.equal((await me.order()).status, 'placed', 'online orders again')
  await failOrder(crowd[4])
  assert.equal(await down(), false, 'the window starts again when it closes')
})

test('expired unpaid orders are shown to ops but never trip it', async () => {
  await sql(`update orders set placed_at = now() - interval '1 hour' where status = 'placed'`)
  await service('expire_unpaid_orders')  // earlier tests' unpaid orders
  await fresh()
  const ids = []
  for (let i = 0; i < 12; i++) ids.push((await razorpayOrder(crowd[i % 6])).order_id)
  const noRazorpay = await me.order()
  await sql(`update orders set placed_at = now() - interval '1 hour' where status = 'placed'`)
  assert.equal(await service('expire_unpaid_orders'), 13)
  const s = await state()
  assert.equal(s.down, false)
  assert.equal(s.last_5_min.expired, 12)
  assert.equal(s.last_5_min.attempts, 0)
  assert.equal((await sql(`select count(*)::int as n from pay_outcomes where ref = $1`, [noRazorpay.order_id]))[0].n, 0,
               'no Razorpay order, nothing logged')
})

test('only ops force it off or on; forced states hold until set back to auto', async () => {
  await fails(me.who('ops_pay_breaker', { p_mode: 'pay_off' }), 'NOT_ALLOWED')
  await fails(admin('ops_pay_breaker', { p_mode: 'on' }), 'BAD_MODE')
  await fails(admin('ops_set_config', { p_key: 'pay_breaker', p_value: { mode: 'pay_off' } }), 'NOT_ALLOWED')
  await fails(admin('ops_set_config', { p_key: 'pay_breaker_s', p_value: 5 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'pay_breaker_min_shoppers', p_value: 0 }), 'BAD_SETTING')
  assert.equal((await admin('ops_pay_breaker', { p_mode: 'pay_off' })).down, true)
  await fails(me.order(), 'ONLINE_PAY_DOWN')
  const on = await admin('ops_pay_breaker', { p_mode: 'pay_on' })
  assert.equal(on.mode, 'pay_on')
  assert.equal(on.down, false)
  for (let i = 0; i < 12; i++) await failOrder(crowd[i % 6])
  assert.equal(await down(), false, 'forced on never trips')
  const auto = await admin('ops_pay_breaker', { p_mode: 'auto' })
  assert.equal(auto.mode, 'auto')
  assert.equal(auto.down, false, 'back to auto starts closed')
  for (let i = 0; i < 10; i++) await failOrder(crowd[i % 6])
  assert.equal(await down(), true, 'and trips again on new failures')
})
