// Bags: the picker scans the bag at pack, the rider is told at once and can pick up by the bag, and a bag can't be on
// two open orders but is free again after delivery.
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
const riderId = await user('919000000004')
const rider = as(riderId)
const customer = as(await user('919811100176'))
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9K' } })
const place = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const pickToBag = async (order, bag) => {
  await staff('floor_start', { p_order: order })
  return staff('floor_pack', { p_order: order, p_scanned: [item.barcode], p_bag: bag })
}

let first
test('the bag is saved at pack and the rider hears straight away', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  first = await place()
  await rider('rider_accept', { p_order: first })
  const r = await pickToBag(first, ' b-101 ')
  assert.deepEqual([r.bag, r.rider_told], ['B-101', true])
  const notes = await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'order_packed'`, [riderId])
  assert.equal(notes[0].n, 1, 'one buzz for the rider, not two')
})

test('a bag on an open order can\'t be used again', async () => {
  const second = await place()
  await staff('floor_start', { p_order: second })
  await fails(staff('floor_pack', { p_order: second, p_scanned: [item.barcode], p_bag: 'B-101' }), 'BAG_IN_USE')
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1`, [second])
  await sql(`update deliveries set status = 'cancelled' where order_id = $1`, [second]) // as _cancel does; it rode with the first
})

test('the rider picks up by the bag, and after delivery the bag is free', async () => {
  await fails(rider('rider_pickup', { p_order: first, p_code: 'B-999' }), 'WRONG_BAG')
  await rider('rider_pickup', { p_order: first, p_code: 'b-101' })
  await rider('rider_arrived', { p_order: first, ...DROP })
  await rider('rider_finalize', { p_order: first, p_returned: [] })
  await rider('dev_pay_door', { p_order: first })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [first])
  await rider('rider_complete', { p_order: first, p_otp: otp })
  await rider('rider_back_at_store', STORE)
  const third = await place()
  await rider('rider_accept', { p_order: third })
  assert.equal((await pickToBag(third, 'B-101')).bag, 'B-101', 'delivered, so the bag is reused')
})
