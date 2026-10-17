// Rider skips (limit, bonuses, fees, waiving) and the rider profile (PAN, vehicle photo, bio data).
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
const admin = as(await user('919000000001'))
const staff = as(await user('919000000003'))
const riderId = await user('919000000004')
const rider = as(riderId)
const newId = await user('919000000008')
const newRider = as(newId)
const customer = as(await user('919811100080'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '8E' } })
const place = async () => {
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                       p_mode: 'rider', p_try_at_door: false, p_payment: 'online' })
  await customer('dev_pay', { p_order: order_id })
  return order_id
}
const offer = async () => (await rider('rider_ping', STORE), (await rider('rider_jobs')).offer)
const skip = async () => rider('rider_decline', { p_order: (await offer()).order_id })
const deliver = async (order) => {
  const [{ order_no }] = await sql('select order_no from orders where id = $1', [order])
  await rider('rider_accept', { p_order: order })
  await staff('store_start_picking', { p_order: order })
  await staff('store_mark_packed', { p_order: order, p_scanned: [item.barcode] })
  await rider('rider_pickup', { p_order: order, p_code: order_no })
  await rider('rider_arrived', { p_order: order, p_lat: 18.562, p_lng: 73.79 })
  await rider('rider_finalize', { p_order: order, p_returned: [] })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  assert.deepEqual(await rider('rider_complete', { p_order: order, p_otp: otp }), { ok: true })
  await rider('rider_back_at_store', STORE)
}
const bonus = async (order) => (await sql(`select amount from rider_earnings where order_id = $1 and kind = 'incentive'`, [order]))[0]?.amount

let waiting
test('only Skip counts; an offer left to time out doesn\'t', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await admin('ops_save_incentive', { p: { name: 'Lunch rush', kind: 'per_order', store_id: baner.id,
    starts_at: new Date(Date.now() - 3600e3).toISOString(), ends_at: new Date(Date.now() + 3600e3).toISOString(), amount: 2000 } })
  waiting = await place()
  assert.equal((await offer()).order_id, waiting)
  await sql(`update deliveries set offer_expires_at = now() - interval '1 second' where order_id = $1`, [waiting])
  assert.equal(((await offer()) ?? (await offer())).order_id, waiting, 'offered again after it timed out')
  assert.deepEqual((await rider('rider_jobs')).skips, { today: 0, limit: 3, fee: 1000, over: false })
})

test('up to the limit skips are free; the next one stops bonuses and costs the fee', async () => {
  for (let i = 1; i <= 3; i++) assert.equal((await skip()).skips.today, i)
  let jobs = await rider('rider_jobs')
  assert.equal(jobs.skips.over, false)
  assert.equal(jobs.today.earnings, 0)

  jobs = await skip()
  assert.deepEqual(jobs.skips, { today: 4, limit: 3, fee: 1000, over: true })
  assert.equal(jobs.today.earnings, -1000, 'the fee comes off today\'s earnings')
  assert.equal((await rider('my_notifications'))[0].title, 'Over today\'s skip limit')
  const fees = (await rider('rider_earnings_summary')).fees
  assert.equal(fees[0].amount, 1000)
  assert.match(fees[0].note, /^Skip fee: VT-\d+ \(skip 4, 3 allowed a day\)$/)

  await deliver((await offer()).order_id)
  const [last] = await sql(`select order_id from rider_earnings where rider_id = $1 and kind = 'base' order by created_at desc limit 1`, [riderId])
  assert.equal(await bonus(last.order_id), undefined, 'no per-order bonus over the limit')
  const [{ over }] = await sql(`select _over_skips_between($1, now() - interval '1 hour', now() + interval '1 hour') as over`, [riderId])
  assert.equal(over, true, 'a target bonus over this window would be withheld')
})

test('ops see today\'s skips and can waive them: the fee goes and bonuses come back', async () => {
  const me = (await admin('ops_rider_skips')).riders.find((r) => r.user_id === riderId)
  assert.equal(me.skips, 4)
  assert.equal(me.over, true)
  assert.equal(me.fees, 1000)
  assert.equal(me.skipped.length, 4)
  await fails(rider('ops_rider_skips'), 'NOT_ALLOWED')

  assert.deepEqual(await admin('ops_waive_skips', { p_rider: riderId }), { fees_removed: 1 })
  const jobs = await rider('rider_jobs')
  assert.deepEqual(jobs.skips, { today: 0, limit: 3, fee: 1000, over: false })
  assert.equal(jobs.today.earnings, 3500 + 400, 'just the delivery, fee removed')
  const after = (await admin('ops_rider_skips')).riders.find((r) => r.user_id === riderId)
  assert.equal(after.waived, 4)

  const order = await place()
  assert.equal((await offer()).order_id, order)
  await deliver(order)
  assert.equal(await bonus(order), 2000, 'bonus is back')
})

test('ops set the limit and fee in Settings; bad values are refused', async () => {
  await admin('ops_set_config', { p_key: 'rejection_limit', p_value: 0 })
  await admin('ops_set_config', { p_key: 'rejection_fee', p_value: 0 })
  await place()
  const jobs = await skip()
  assert.equal(jobs.skips.over, true, 'a limit of 0 means any skip is over')
  assert.equal(jobs.today.earnings, 3500 + 400 + 3500 + 400 + 2000, 'a fee of 0 takes nothing')
  await fails(admin('ops_set_config', { p_key: 'rejection_limit', p_value: -1 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'rejection_fee', p_value: 10.5 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'rejection_limit', p_value: true }), 'BAD_SETTING')
})

const BIO = { date_of_birth: '1999-01-20', address: '4 Pashan Road, Pune 411021', emergency_name: 'Nasreen Shaikh',
              emergency_phone: '9822098220', blood_group: 'O+' }

test('a new rider uploads PAN and a vehicle photo too, and fills in their bio data', async () => {
  const k = await newRider('rider_kyc')
  assert.deepEqual(k.required, ['selfie', 'aadhaar', 'pan', 'driving_licence', 'vehicle_rc', 'vehicle_photo', 'bank'])
  assert.equal(k.bio.done, false)
  assert.equal(k.phone, '919000000008')
  for (const t of ['pan', 'vehicle_photo']) {
    assert.equal((await newRider('rider_save_kyc_doc', { p_type: t, p_path: `${newId}/${t}.jpg` })).documents[t].status, 'pending')
  }
  await fails(newRider('rider_save_bio', { p: { ...BIO, date_of_birth: '2012-01-01' } }), 'BAD_DOB')
  await fails(newRider('rider_save_bio', { p: { ...BIO, date_of_birth: 'soon' } }), 'BAD_DOB')
  await fails(newRider('rider_save_bio', { p: { ...BIO, address: 'Pune' } }), 'BAD_ADDRESS')
  await fails(newRider('rider_save_bio', { p: { ...BIO, emergency_phone: '12345' } }), 'BAD_EMERGENCY_PHONE')
  await fails(newRider('rider_save_bio', { p: { ...BIO, emergency_phone: '9000000008' } }), 'BAD_EMERGENCY_PHONE')
  await fails(newRider('rider_save_bio', { p: { ...BIO, blood_group: 'C+' } }), 'BAD_BLOOD_GROUP')
  const saved = await newRider('rider_save_bio', { p: BIO })
  assert.equal(saved.bio.done, true)
  assert.equal(saved.bio.blood_group, 'O+')
  const ops = (await admin('ops_riders')).find((r) => r.user_id === newId)
  assert.equal(ops.bio.emergency_phone, '9822098220')
  assert.equal(ops.documents.vehicle_photo.status, 'pending')
})
