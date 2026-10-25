// Wallet, gift cards and refer and earn, run as one story: Asha buys Bela a gift card and invites her; Bela redeems
// it, uses the code, and pays part of her first order from the wallet; the delivery rewards them both.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const ashaId = await user('919811100701')
const belaId = await user('919811100702')
const asha = as(ashaId)
const bela = as(belaId)
await sql(`update profiles set full_name = 'Asha', phone = '919811100701' where id = $1`, [ashaId])
await sql(`update profiles set phone = '919811100702' where id = $1`, [belaId])
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const notes = async (uid, kind) => sql('select title, body from notifications where user_id = $1 and kind = $2', [uid, kind])
const balance = async (who) => (await who('my_wallet', {})).balance
const order = (who, address, payment, wallet) => who('place_order', { p_address: address.id, p_mode: 'rider',
  p_try_at_door: false, p_payment: payment, p_use_wallet: wallet, p_items: [{ sku_id: item.id, qty: 1 }] })

let code
test('a gift card gets a code once paid, reaches the friend, and redeems into their wallet once', async () => {
  await fails(asha('buy_gift_card', { p_amount: 5000, p_phone: '9811100702' }), 'BAD_AMOUNT')
  await fails(asha('buy_gift_card', { p_amount: 20000, p_phone: '12345' }), 'BAD_PHONE')
  const { gift_card_id } = await asha('buy_gift_card', { p_amount: 20000, p_phone: '98111 00702', p_message: 'Have fun!' })
  assert.deepEqual(await asha('my_gift_cards', {}), [], 'an unpaid card is not listed')

  const [card] = await asha('dev_pay_gift_card', { p_card: gift_card_id })
  assert.equal(card.status, 'active')
  code = card.code
  assert.match(code, /^VG-[0-9A-F]{4}-[0-9A-F]{4}$/)
  assert.match((await notes(ashaId, 'gift_card_ready'))[0].body, new RegExp(code))
  const [got] = await notes(belaId, 'gift_card_received')
  assert.equal(got.title, 'Asha sent you a gift card')
  assert.match(got.body, /Have fun!/)

  await fails(bela('redeem_gift_card', { p_code: 'VG-0000-0000' }), 'GIFT_CARD_NOT_FOUND')
  assert.equal((await bela('redeem_gift_card', { p_code: code.toLowerCase() })).balance, 20000)
  await fails(asha('redeem_gift_card', { p_code: code }), 'GIFT_CARD_USED')
})

test('a friend\'s code works once, before the first order, and never your own', async () => {
  const mine = await asha('my_referral', {})
  assert.match(mine.code, /^[0-9A-F]{6}$/)
  assert.equal((await asha('my_referral', {})).code, mine.code, 'the code stays the same')
  await fails(asha('use_referral_code', { p_code: mine.code }), 'OWN_CODE')
  await fails(bela('use_referral_code', { p_code: 'NOPE42' }), 'CODE_NOT_FOUND')
  const after = await bela('use_referral_code', { p_code: mine.code.toLowerCase() })
  assert.deepEqual([after.used_code, after.can_use_code], [true, false])
  await fails(bela('use_referral_code', { p_code: mine.code }), 'ALREADY_USED')
  await fails(asha('use_referral_code', { p_code: (await bela('my_referral', {})).code }), 'OWN_CODE')
  assert.equal((await asha('my_referral', {})).joined, 1)
})

const job = async (o) => (await rider('rider_jobs', {})).active.find((j) => j.order_id === o)
const deliverAtDoor = async (o, bag, returned = []) => {
  await rider('rider_accept', { p_order: o })
  await staff('floor_start', { p_order: o })
  await staff('floor_pack', { p_order: o, p_scanned: [item.barcode], p_bag: bag })
  await rider('rider_pickup', { p_order: o, p_code: bag })
  await rider('rider_arrived', { p_order: o, ...DROP })
  if (returned.length) await rider('rider_start_tryon', { p_order: o })
  return rider('rider_finalize', { p_order: o, p_returned: returned })
}
const complete = async (o) => {
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [o])
  assert.equal((await rider('rider_complete', { p_order: o, p_otp: otp })).ok, true)
  await rider('rider_back_at_store', STORE)
}
// The hourly job that closes the return window, run as if 25 hours had passed.
const windowCloses = async (o) => {
  await sql(`update orders set delivered_at = now() - interval '25 hours' where id = $1`, [o])
  await sql('select complete_old_orders()')
}

test('the wallet pays first, the rider collects only the rest, and the kept first order rewards both friends', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  const address = await bela('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4B' } })
  const placed = await order(bela, address, 'pay_at_door', true)
  assert.equal(placed.wallet_used, 20000)
  assert.equal(placed.to_pay, placed.total - 20000)
  assert.equal(await balance(bela), 0)
  assert.equal((await bela('order_detail', { p_order: placed.order_id })).amount_due, placed.total - 20000)

  const o = placed.order_id
  assert.equal((await deliverAtDoor(o, 'B-701')).amount_due, placed.total - 20000)
  assert.equal((await job(o)).amount_due, placed.total - 20000, 'the rider app asks for what is left, not the full bill')
  const [due] = await sql(`select amount from payments where order_id = $1 and purpose = 'at_door'`, [o])
  assert.equal(Number(due.amount), placed.total - 20000)
  await rider('dev_pay_door', { p_order: o })
  await complete(o)

  assert.equal(await balance(asha), 0, 'no reward at the door: the order could still come back')
  await windowCloses(o)
  assert.equal(await balance(asha), 10000, 'Asha earns for inviting')
  assert.equal(await balance(bela), 10000, 'Bela earns for joining')
  assert.equal((await notes(ashaId, 'referral_reward')).length, 1)
})

test('a door order the wallet fully paid has nothing to collect', async () => {
  const elanId = await user('919811100704')
  const elan = as(elanId)
  const address = await elan('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3A' } })
  await sql(`select _wallet_add($1, 100000, 'ops', 'Test credit')`, [elanId])
  const placed = await order(elan, address, 'pay_at_door', true)
  assert.equal(placed.to_pay, 0)
  assert.equal((await deliverAtDoor(placed.order_id, 'B-702')).amount_due, 0)
  assert.equal((await job(placed.order_id)).amount_due, 0)
  await complete(placed.order_id)
})

test('a friend who sends their whole first order back earns nothing for either of you', async () => {
  const finnId = await user('919811100705')
  const finn = as(finnId)
  await finn('use_referral_code', { p_code: (await asha('my_referral', {})).code })
  const address = await finn('save_address', { p: { lat: 18.562, lng: 73.79, flat: '1F' } })
  const placed = await finn('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: true,
    p_payment: 'pay_at_door', p_items: [{ sku_id: item.id, qty: 1 }] })
  await finn('dev_pay', { p_order: placed.order_id })
  const [line] = await sql('select id from order_items where order_id = $1', [placed.order_id])
  const bill = await deliverAtDoor(placed.order_id, 'B-703', [{ order_item_id: line.id, qty: 1 }])
  assert.equal(bill.amount_due > 0, true, 'only the delivery fee is left')
  await rider('dev_pay_door', { p_order: placed.order_id })
  await complete(placed.order_id)
  await windowCloses(placed.order_id)
  assert.equal(await balance(finn), 0)
  assert.equal(await balance(asha), 10000, 'still only the reward for Bela')
  assert.equal((await finn('my_referral', {})).used_code, true, 'the referral waits for an order Finn keeps')
})

test('cancelling a pay-at-door order gives the wallet money back', async () => {
  const [address] = await bela('my_addresses', {})
  const placed = await order(bela, address, 'pay_at_door', true)
  assert.equal(placed.wallet_used, 10000)
  assert.equal(await balance(bela), 0)
  await bela('cancel_order', { p_order: placed.order_id })
  assert.equal(await balance(bela), 10000)
  const refunds = await sql('select amount, status from refunds where order_id = $1', [placed.order_id])
  assert.deepEqual(refunds.map((r) => [Number(r.amount), r.status]), [[10000, 'processed']], 'no card refund: nothing else was paid')
  assert.equal((await bela('order_detail', { p_order: placed.order_id })).refunds[0].to_wallet, true)
  assert.equal((await bela('my_refunds', {})).find((r) => r.order_id === placed.order_id).to_wallet, true)
})

test('online: a covered order is paid at once; otherwise Razorpay charges the rest and a cancel splits the refund', async () => {
  const caraId = await user('919811100703')
  const cara = as(caraId)
  const address = await cara('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2C' } })
  await sql(`select _wallet_add($1, 100000, 'ops', 'Test credit')`, [caraId])
  const covered = await order(cara, address, 'online', true)
  assert.equal(covered.to_pay, 0)
  const detail = await cara('order_detail', { p_order: covered.order_id })
  assert.deepEqual([detail.status, detail.payment_status], ['confirmed', 'paid'])
  await fails(cara('begin_online_payment', { p_order: covered.order_id }), 'NOTHING_TO_PAY')
  await cara('cancel_order', { p_order: covered.order_id })

  await sql(`select _wallet_add($1, -(select _wallet_balance($1)) + 10000, 'ops', 'Leave Rs 100')`, [caraId])
  const part = await order(cara, address, 'online', true)
  assert.equal((await cara('begin_online_payment', { p_order: part.order_id })).amount, part.total - 10000)
  await cara('dev_pay', { p_order: part.order_id })
  assert.equal((await cara('order_detail', { p_order: part.order_id })).payment_status, 'paid')
  await cara('cancel_order', { p_order: part.order_id })
  const refunds = await sql('select amount, status from refunds where order_id = $1 order by amount', [part.order_id])
  assert.deepEqual(refunds.map((r) => [Number(r.amount), r.status]).sort((a, b) => a[0] - b[0]),
    [[10000, 'processed'], [part.total - 10000, 'processing']].sort((a, b) => a[0] - b[0]))
  assert.equal(await balance(cara), 10000)
})

test('the wallet never goes below zero', async () => {
  await fails(sql(`select _wallet_add($1, -999999, 'ops', 'Overdraw')`, [belaId]), 'WALLET_LOW')
  assert.equal(await balance(bela), 10000)
})
