// Vestra Pass (migrations 189, 190): bought online (Razorpay, captured by the webhook) or from the wallet, stacking
// when renewed early; while active, rider orders pay no delivery, surge, rain or try-at-door fee and the order keeps
// what was waived; Pass holders join sale drops early; ops see Passes and set the price.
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

const admin = as(await user('919000000001'))
const holderId = await user('919811200001')
const holder = as(holderId)
const plain = as(await user('919811200002'))
const [ban] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [sku] = await sql(`select s.id, s.price from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 100, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]
const hHome = await holder('save_address', { p: { lat: 18.562, lng: 73.79, flat: 'P1' } })
const pHome = await plain('save_address', { p: { lat: 18.562, lng: 73.79, flat: 'P2' } })
const ends = async () => (await sql('select ends_at from pass_members where user_id = $1', [holderId]))[0]?.ends_at
const DAY = 86400000

test('only customers buy; PASS_OFF when switched off; a new shopper has no Pass', async () => {
  await fails(admin('pass_buy'), 'NOT_ALLOWED')
  const mine = await holder('my_pass')
  assert.deepEqual([mine.active, mine.ends_at, mine.price, mine.days, mine.saved_total], [false, null, 14900, 30, 0])
  assert.equal(mine.benefits.length, 4)
  assert.match(mine.benefits[3], /30 minutes early/)
  await admin('ops_set_config', { p_key: 'pass_enabled', p_value: false })
  await fails(holder('pass_buy'), 'PASS_OFF')
  await admin('ops_set_config', { p_key: 'pass_enabled', p_value: true })
})

let first
test('bought online: Razorpay order, webhook capture, the Pass is on for 30 days', async () => {
  const buy = await holder('pass_buy')
  assert.deepEqual([buy.amount, buy.days, buy.paid], [14900, 30, false])
  await fails(plain('begin_pass_payment', { p_purchase: buy.pass_purchase_id }), 'NOTHING_TO_PAY')
  const pay = await holder('begin_pass_payment', { p_purchase: buy.pass_purchase_id })
  assert.deepEqual([pay.amount, pay.currency], [14900, 'INR'])
  await assert.rejects(holder('register_pass_payment', { p_purchase: buy.pass_purchase_id, p_provider_order: 'order_x' }),
                       (e) => e.status === 403, 'service only')
  await service('register_pass_payment', { p_purchase: buy.pass_purchase_id, p_provider_order: 'order_pass1' })
  const captured = { event: 'payment.captured', payload: { payment: { entity: { id: 'pay_pass1', order_id: 'order_pass1',
                                                                              method: 'upi', amount: 14900 } } } }
  assert.equal(await send(captured), 200)
  first = await ends()
  assert.ok(Math.abs(new Date(first) - Date.now() - 30 * DAY) < 60000)
  assert.equal(await send(captured), 200)
  assert.equal(String(await ends()), String(first), 'a repeated webhook adds nothing')
  const mine = await holder('my_pass')
  assert.equal(mine.active, true)
  await fails(holder('begin_pass_payment', { p_purchase: buy.pass_purchase_id }), 'NOTHING_TO_PAY')
  const [n] = await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'pass_active'`, [holderId])
  assert.equal(n.n, 1)
})

test('wallet: refused without enough money; paid at once with it, and renewing early stacks', async () => {
  await fails(holder('pass_buy', { p_use_wallet: true }), 'WALLET_LOW')
  await sql(`select _wallet_add($1, 20000, 'ops', 'test')`, [holderId])
  const buy = await holder('pass_buy', { p_use_wallet: true })
  assert.equal(buy.paid, true)
  assert.equal(buy.pass.active, true)
  assert.equal(Number((await sql('select _wallet_balance($1) as b', [holderId]))[0].b), 5100)
  assert.ok(Math.abs(new Date(await ends()) - new Date(first) - 30 * DAY) < 1000, '30 more days from the old end')
})

test('while active: no delivery, surge, rain or try-at-door fee, and the order keeps what was waived', async () => {
  await admin('ops_set_config', { p_key: 'surge_enabled', p_value: true })
  await admin('ops_set_rain_mode', { p_store: ban.id, p_on: true })
  const normal = await plain('quote_order', { p_address: pHome.id, p_items: bag })
  assert.deepEqual([normal.pass_active, normal.pass_saved, normal.surge_fee, normal.rain_fee], [false, 0, 1500, 1000])
  assert.equal(normal.delivery_fee, 2900 + 1500 + 1000)
  const q = await holder('quote_order', { p_address: hHome.id, p_items: bag })
  assert.deepEqual([q.pass_active, q.delivery_fee, q.surge_fee, q.rain_fee], [true, 0, 0, 0])
  assert.equal(q.pass_saved, 2900 + 1500 + 1000)
  assert.equal(q.total, normal.total - (2900 + 1500 + 1000))
  const withTry = await holder('quote_order', { p_address: hHome.id, p_items: bag, p_try_at_door: true })
  assert.equal(withTry.pass_saved, 2900 + 1500 + 1000 + 5000, 'try at the door chosen: one number for every fee waived')
  assert.equal(withTry.total, q.total)
  assert.equal((await plain('quote_order', { p_address: pHome.id, p_items: bag, p_try_at_door: true })).pass_saved, 0)
  const o = await holder('place_order', { p_address: hHome.id, p_items: bag, p_mode: 'rider', p_try_at_door: true,
                                          p_payment: 'pay_at_door', p_expected_total: q.total })
  assert.deepEqual([o.try_fee, o.pass_active, o.pass_saved], [0, true, withTry.pass_saved])
  assert.equal(o.total, q.total, 'no try-at-door fee added')
  const [row] = await sql('select delivery_fee, surge_fee, try_fee, pass_saved from orders where id = $1', [o.order_id])
  assert.deepEqual([row.delivery_fee, row.surge_fee, row.try_fee, row.pass_saved].map(Number), [0, 0, 0, 10400])
  assert.equal((await holder('my_pass')).saved_total, 10400)
  const p = await plain('place_order', { p_address: pHome.id, p_items: bag, p_mode: 'rider', p_try_at_door: true,
                                         p_payment: 'pay_at_door' })
  assert.deepEqual([p.try_fee, p.pass_saved], [5000, 0], 'no Pass: everything as before')
  await admin('ops_set_rain_mode', { p_store: ban.id, p_on: false })
  await admin('ops_set_config', { p_key: 'surge_enabled', p_value: false })
})

test('an expired Pass changes nothing', async () => {
  const saved = await ends()
  await sql(`update pass_members set ends_at = now() - interval '1 minute' where user_id = $1`, [holderId])
  const q = await holder('quote_order', { p_address: hHome.id, p_items: bag })
  assert.deepEqual([q.pass_active, q.pass_saved, q.delivery_fee], [false, 0, 2900])
  assert.equal((await holder('my_pass')).active, false)
  // Buying again after it ended starts from now, not from the old end.
  await sql(`select _wallet_add($1, 14900, 'ops', 'test')`, [holderId])
  await holder('pass_buy', { p_use_wallet: true })
  assert.ok(Math.abs(new Date(await ends()) - Date.now() - 30 * DAY) < 60000)
  await sql('update pass_members set ends_at = $2 where user_id = $1', [holderId, saved])
})

test('Pass holders join a sale drop pass_early_min minutes early and are let in first', async () => {
  const iso = (min) => new Date(Date.now() + min * 60000).toISOString()
  const drop = await admin('ops_drop_save', { p_name: 'Early drop', p_starts_at: iso(20), p_ends_at: iso(80),
                                               p_store_ids: [ban.id], p_items: [{ sku_id: sku.id, drop_price: 100, units: 5 }],
                                               p_limit: 1, p_batch_size: 1 })
  await fails(plain('drop_join', { p_drop: drop.id }), 'DROP_NOT_STARTED')
  assert.equal((await holder('drop_join', { p_drop: drop.id })).status, 'waiting', '20 minutes early: in')
  const later = await admin('ops_drop_save', { p_name: 'Later drop', p_starts_at: iso(45), p_ends_at: iso(90),
                                                p_store_ids: [ban.id], p_items: [{ sku_id: sku.id, drop_price: 100, units: 5 }],
                                                p_limit: 1, p_batch_size: 1 })
  await assert.rejects(holder('drop_join', { p_drop: later.id }),
                       (e) => e.message === 'DROP_NOT_STARTED' && /30 minutes before/.test(e.hint))
  // It starts: the shopper without a Pass joins now, behind. The first batch (one shopper) lets the Pass holder in.
  await sql(`update drops set starts_at = now() - interval '1 second' where id = $1`, [drop.id])
  assert.equal((await plain('drop_join', { p_drop: drop.id })).status, 'waiting')
  assert.equal((await holder('drop_status', { p_drop: drop.id })).status, 'admitted')
  assert.equal((await plain('drop_status', { p_drop: drop.id })).status, 'waiting')
})

test('ops see Passes (no phone numbers) and set the Pass settings', async () => {
  await fails(holder('ops_passes'), 'NOT_ALLOWED')
  const o = await admin('ops_passes')
  assert.equal(o.active, 1)
  assert.equal(o.revenue_30d, 14900 * 3)
  assert.equal(o.purchases.length, 3)
  assert.deepEqual(new Set(o.purchases.map((p) => p.method)), new Set(['online', 'wallet']))
  assert.ok(!JSON.stringify(o).includes('9811200001'), 'no phone numbers')
  for (const [key, bad] of [['pass_price', 50], ['pass_days', 0], ['pass_early_min', -1], ['pass_enabled', 'yes'],
                            ['pass_price', 149.5]]) {
    await fails(admin('ops_set_config', { p_key: key, p_value: bad }), 'BAD_SETTING')
  }
  await fails(holder('ops_set_config', { p_key: 'pass_price', p_value: 9900 }), 'NOT_ALLOWED')
  await admin('ops_set_config', { p_key: 'pass_price', p_value: 9900 })
  await admin('ops_set_config', { p_key: 'pass_early_min', p_value: 0 })
  const mine = await holder('my_pass')
  assert.equal(mine.price, 9900)
  assert.equal(mine.benefits.length, 3, 'no early access line at 0')
})

test('audit: one Razorpay order per purchase, a wrong amount is refused, and stale or switched-off purchases stop', async () => {
  const buy = await plain('pass_buy')
  assert.equal((await plain('pass_buy')).pass_purchase_id, buy.pass_purchase_id, 'a second tap reuses the pending purchase')
  await service('register_pass_payment', { p_purchase: buy.pass_purchase_id, p_provider_order: 'order_A' })
  await fails(service('register_pass_payment', { p_purchase: buy.pass_purchase_id, p_provider_order: 'order_B' }), 'NOTHING_TO_PAY')
  await service('register_pass_payment', { p_purchase: buy.pass_purchase_id, p_provider_order: 'order_A' })
  assert.equal((await plain('begin_pass_payment', { p_purchase: buy.pass_purchase_id })).provider_order_id, 'order_A',
               'starting again hands back the same Razorpay order')
  await fails(service('confirm_payment', { p_provider_order: 'order_A', p_provider_payment: 'pay_bad', p_method: 'upi',
                                           p_amount: buy.amount - 100 }), 'AMOUNT_MISMATCH')
  await admin('ops_set_config', { p_key: 'pass_enabled', p_value: false })
  await fails(plain('begin_pass_payment', { p_purchase: buy.pass_purchase_id }), 'PASS_OFF')
  await admin('ops_set_config', { p_key: 'pass_enabled', p_value: true })
  await sql(`update pass_purchases set created_at = now() - interval '31 minutes' where id = $1`, [buy.pass_purchase_id])
  await fails(plain('begin_pass_payment', { p_purchase: buy.pass_purchase_id }), 'PASS_STALE')
  const fresh = await plain('pass_buy')
  assert.notEqual(fresh.pass_purchase_id, buy.pass_purchase_id, 'an old pending purchase is not reused')
  await admin('ops_set_config', { p_key: 'pass_price', p_value: 12900 })
  await fails(plain('begin_pass_payment', { p_purchase: fresh.pass_purchase_id }), 'PASS_STALE')
  // A capture Razorpay already took is still honoured, even on a stale purchase.
  assert.equal(await send({ event: 'payment.captured', payload: { payment: { entity: { id: 'pay_A', order_id: 'order_A',
                                                                                      method: 'upi', amount: buy.amount } } } }), 200)
  assert.equal((await plain('my_pass')).active, true)
  assert.ok(!(await admin('ops_passes')).purchases.some((p) => p.status !== 'paid'), 'ops list paid ones only')
  await fails(admin('ops_set_config', { p_key: 'env', p_value: 'prod' }), 'NOT_ALLOWED')
})

test('audit: the try-at-door fee is in the quote total, so a Pass ending before the order is caught', async () => {
  await sql(`update zones set free_delivery_above = 0 where store_id = $1`, [ban.id])  // delivery free for everyone
  const q = await holder('quote_order', { p_address: hHome.id, p_items: bag, p_try_at_door: true })
  assert.deepEqual([q.pass_active, q.try_fee], [true, 0])
  const none = as(await user('919811200003'))  // no Pass ("plain" got one in the test above)
  const nHome = await none('save_address', { p: { lat: 18.562, lng: 73.79, flat: 'P3' } })
  const n = await none('quote_order', { p_address: nHome.id, p_items: bag, p_try_at_door: true })
  const bare = await none('quote_order', { p_address: nHome.id, p_items: bag })
  assert.deepEqual([n.try_fee, n.total, bare.try_fee], [5000, bare.total + 5000, 0])
  assert.equal((await none('place_order', { p_address: nHome.id, p_items: bag, p_mode: 'rider', p_try_at_door: true,
                                            p_payment: 'pay_at_door', p_expected_total: n.total })).total, n.total)
  // The Pass ends between the quote and the order. While apps up to v5 may send the total without the fee, that total
  // looks like an old app's and the order goes through with the ₹50 (known gap; closes when min_app_build >= 6 and
  // the bare-total form is removed from place_order).
  const saved = await ends()
  await sql(`update pass_members set ends_at = now() - interval '1 second' where user_id = $1`, [holderId])
  const late = await holder('place_order', { p_address: hHome.id, p_items: bag, p_mode: 'rider', p_try_at_door: true,
                                             p_payment: 'pay_at_door', p_expected_total: q.total })
  assert.deepEqual([late.try_fee, late.total], [5000, q.total + 5000])
  await sql('update pass_members set ends_at = $2 where user_id = $1', [holderId, saved])
  await sql(`update zones set free_delivery_above = 99900 where store_id = $1`, [ban.id])
})

test('try at the door: the expected total may include the fee (new apps) or leave it out (apps up to v5)', async () => {
  const v = as(await user('919811200004'))
  const home = await v('save_address', { p: { lat: 18.562, lng: 73.79, flat: 'P4' } })
  const order = (expected) => v('place_order', { p_address: home.id, p_items: bag, p_mode: 'rider', p_try_at_door: true,
                                                 p_payment: 'pay_at_door', p_expected_total: expected })
  const withFee = await v('quote_order', { p_address: home.id, p_items: bag, p_try_at_door: true })
  const old = await v('quote_order', { p_address: home.id, p_items: bag })  // how v5 quotes
  assert.equal(withFee.total, old.total + 5000)
  assert.equal((await order(withFee.total)).total, withFee.total, 'new apps: total with the fee')
  assert.equal((await order(old.total)).total, old.total + 5000, 'v5: total without the fee, still accepted')
  await fails(order(old.total + 1), 'PRICE_CHANGED')
})
