// Size exchange, photo reviews and the appearance setting.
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
const devId = await user('919811100801')
const dev = as(devId)
await sql(`update profiles set full_name = 'Devika Rao' where id = $1`, [devId])
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const sku = async (size) => (await sql(`select s.id, s.barcode, s.price from skus s join products p on p.id = s.product_id
  where p.title = 'Satin Slip Dress' and s.size = $1`, [size]))[0]
const reserved = async (id) => Number((await sql('select reserved from inventory where sku_id = $1 and store_id = $2', [id, baner.id]))[0].reserved)

let bag = 800
// Takes an order from placed to delivered the way the store and rider apps do.
async function deliver(order, barcodes, onAccepted) {
  const code = `B-${++bag}`
  await rider('rider_accept', { p_order: order })
  if (onAccepted) await onAccepted()
  await staff('floor_start', { p_order: order })
  await staff('floor_pack', { p_order: order, p_scanned: barcodes, p_bag: code })
  await rider('rider_pickup', { p_order: order, p_code: code })
  await rider('rider_arrived', { p_order: order, ...DROP })
  const bill = await rider('rider_finalize', { p_order: order, p_returned: [] })
  if (bill.amount_due > 0) await rider('dev_pay_door', { p_order: order })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  assert.equal((await rider('rider_complete', { p_order: order, p_otp: otp })).ok, true)
  await rider('rider_back_at_store', STORE)
  return bill
}

let first, item
test('a delivered dress swaps for another size: the new one goes out free and the old one comes back unrefunded', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  const s = await sku('S'), m = await sku('M')
  const address = await dev('save_address', { p: { lat: 18.562, lng: 73.79, flat: '7E' } })
  first = (await dev('place_order', { p_address: address.id, p_items: [{ sku_id: s.id, qty: 1 }], p_mode: 'rider',
    p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  await deliver(first, [s.barcode])
  ;[item] = await sql('select id from order_items where order_id = $1', [first])

  await fails(dev('request_exchange', { p_order: first, p_order_item: item.id, p_sku: s.id }), 'PICK_ANOTHER_SIZE')
  const [other] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Sequin Party Top' limit 1`)
  await fails(dev('request_exchange', { p_order: first, p_order_item: item.id, p_sku: other.id }), 'PICK_ANOTHER_SIZE')

  const before = await reserved(m.id)
  const swap = await dev('request_exchange', { p_order: first, p_order_item: item.id, p_sku: m.id })
  assert.equal(await reserved(m.id), before + 1)
  const fresh = await dev('order_detail', { p_order: swap.order_id })
  assert.deepEqual([fresh.status, fresh.total, fresh.exchange_of], ['confirmed', 0, (await dev('order_detail', { p_order: first })).order_no])
  assert.equal((await dev('order_detail', { p_order: first })).status, 'return_requested')
  await fails(dev('request_exchange', { p_order: first, p_order_item: item.id, p_sku: m.id }), 'RETURN_CLOSED')

  const told = async () => {
    const job = (await rider('rider_jobs', {})).active.find((j) => j.order_id === swap.order_id)
    assert.equal(job.collect, 'Satin Slip Dress, size S', 'the rider is told to bring the old piece back')
  }
  assert.equal((await deliver(swap.order_id, [m.barcode], told)).amount_due, 0, 'nothing to pay for the new size')
  const [ret] = await sql('select r.id, ri.id as item from returns r join return_items ri on ri.return_id = r.id where r.order_id = $1', [first])
  const got = await staff('store_receive_return', { p_return: ret.id, p_grades: [{ return_item_id: ret.item, grade: 'resell' }] })
  assert.deepEqual([got.status, got.refund], ['closed', 0])
  assert.equal((await sql('select count(*)::int as n from refunds where order_id = $1', [first]))[0].n, 0)
  assert.equal((await dev('order_detail', { p_order: first })).status, 'completed')
})

test('photo reviews: own pieces after delivery, own photos only, one per piece and editable', async () => {
  await fails(dev('write_review', { p_order_item: item.id, p_rating: 6 }), 'BAD_RATING')
  await fails(dev('write_review', { p_order_item: item.id, p_rating: 5, p_photos: ['someone-else/x.jpeg'] }), 'BAD_PHOTO')
  const stranger = as(await user('919811100802'))
  await fails(stranger('write_review', { p_order_item: item.id, p_rating: 5 }), 'CANT_REVIEW')

  await dev('write_review', { p_order_item: item.id, p_rating: 5, p_body: 'Fits beautifully', p_photos: [`${devId}/1.jpeg`] })
  const dress = (await sql(`select id from products where title = 'Satin Slip Dress'`))[0].id
  let page = await stranger('product_reviews', { p_product: dress })
  assert.deepEqual(page.rating, { avg: 5, count: 1 })
  assert.deepEqual([page.items[0].name, page.items[0].size, page.items[0].photos], ['Devika', 'S', [`${devId}/1.jpeg`]])

  await dev('write_review', { p_order_item: item.id, p_rating: 4, p_body: 'Runs a little big' })
  page = await stranger('product_reviews', { p_product: dress })
  assert.deepEqual(page.rating, { avg: 4, count: 1 }, 'a second review of the same piece replaces the first')
  assert.deepEqual((await stranger('product_detail', { p_product: dress, p_store: baner.id })).rating, { avg: 4, count: 1 })
  assert.deepEqual(await dev('my_order_reviews', { p_order: first }), [{ order_item_id: item.id, rating: 4 }])
})

test('appearance is saved on the profile', async () => {
  assert.equal((await dev('me', {})).appearance, 'system')
  await dev('set_appearance', { p_appearance: 'dark' })
  assert.equal((await dev('me', {})).appearance, 'dark')
  await fails(dev('set_appearance', { p_appearance: 'purple' }), 'BAD_APPEARANCE')
})
