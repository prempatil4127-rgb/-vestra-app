// Order invoice, and ordering while the store is closed (booked for opening time).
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

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const raj = as(await user('919811101601'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const sku = async (title, size) => (await sql(`select s.id, s.barcode, s.price from skus s join products p on p.id = s.product_id
  where p.title = $1 and s.size = $2`, [title, size]))[0]
let address

test('a delivered order has a tax invoice per seller, plus Vestra\'s services, adding up to the bill', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  await raj('update_profile', { p_full_name: 'Raj', p_language: 'en' })
  address = await raj('save_address', { p: { lat: 18.562, lng: 73.79, flat: '8H', society: 'Green Park' } })
  const dress = await sku('Satin Slip Dress', 'S'), kajal = await sku('Smudge-proof Kajal', 'Free')
  const o = (await raj('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_coupon: 'WELCOME100', p_items: [{ sku_id: dress.id, qty: 1 }, { sku_id: kajal.id, qty: 1 }] })).order_id
  await fails(raj('order_invoice', { p_order: o }), 'NOT_DELIVERED')

  await rider('rider_accept', { p_order: o })
  await staff('floor_start', { p_order: o })
  await staff('floor_pack', { p_order: o, p_scanned: [dress.barcode, kajal.barcode], p_bag: 'B-1601' })
  await rider('rider_pickup', { p_order: o, p_code: 'B-1601' })
  await rider('rider_arrived', { p_order: o, ...DROP })
  await rider('rider_finalize', { p_order: o, p_returned: [] })
  await rider('dev_pay_door', { p_order: o })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [o])
  await rider('rider_complete', { p_order: o, p_otp: otp })

  const inv = await raj('order_invoice', { p_order: o })
  assert.equal(inv.buyer.name, 'Raj')
  assert.match(inv.buyer.address, /8H.*Green Park/)
  assert.equal(inv.sellers.length, 2, 'one invoice per brand')
  const fy = /^\d{4}\/\d{6}$/ // financial year / running number, one series per seller
  for (const s of inv.sellers) {
    assert.match(s.invoice_no, fy)
    for (const i of s.items) assert.ok(i.taxable > 0 && i.tax >= 0 && i.rate > 0)
  }
  const goods = inv.sellers.reduce((n, s) => n + s.total, 0)
  const services = inv.services.items.reduce((n, i) => n + i.amount, 0)
  assert.equal(goods + services, inv.total, 'sellers and services add up to the bill')
  const [{ final_total, discount }] = await sql('select final_total, discount from orders where id = $1', [o])
  assert.equal(inv.total, Number(final_total))
  assert.equal(inv.sellers.flatMap((s) => s.items).reduce((n, i) => n + i.discount, 0), Number(discount), 'the coupon is shared out')
  if (inv.services.items.length) assert.match(inv.services.invoice_no, fy)
  assert.deepEqual(await raj('order_invoice', { p_order: o }), inv, 'numbers stay the same on every view')
  await fails(as(await user('919811101602'))('order_invoice', { p_order: o }), 'ORDER_NOT_FOUND')

  // A second order from the same brands takes the next number in each brand's own series.
  const o2 = (await raj('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: dress.id, qty: 1 }] })).order_id
  await rider('rider_back_at_store', STORE)
  await rider('rider_accept', { p_order: o2 })
  await staff('floor_start', { p_order: o2 })
  await staff('floor_pack', { p_order: o2, p_scanned: [dress.barcode], p_bag: 'B-1602' })
  await rider('rider_pickup', { p_order: o2, p_code: 'B-1602' })
  await rider('rider_arrived', { p_order: o2, ...DROP })
  await rider('rider_finalize', { p_order: o2, p_returned: [] })
  await rider('dev_pay_door', { p_order: o2 })
  const [{ otp: otp2 }] = await sql('select otp from deliveries where order_id = $1', [o2])
  await rider('rider_complete', { p_order: o2, p_otp: otp2 })
  const next = (await raj('order_invoice', { p_order: o2 })).sellers[0]
  const first = inv.sellers.find((s) => s.brand === next.brand)
  const num = (x) => Number(x.invoice_no.split('/')[1])
  assert.equal(num(next), num(first) + 1, 'the same brand counts on')
})

test('while the store is closed an order is booked for opening time, then goes to the store when it opens', async () => {
  await sql(`update stores set opens_at = ((now() at time zone 'Asia/Kolkata') + interval '2 hours')::time,
                               closes_at = ((now() at time zone 'Asia/Kolkata') + interval '3 hours')::time where id = $1`, [baner.id])
  const kajal = await sku('Smudge-proof Kajal', 'Free')
  const args = { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_items: [{ sku_id: kajal.id, qty: 1 }] }
  await fails(raj('place_order', { ...args, p_payment: 'pay_at_door' }), 'STORE_CLOSED')
  await fails(raj('place_order', { ...args, p_payment: 'online', p_mode: 'drone', p_when_open: true }), 'DRONE_WHEN_OPEN')

  const booked = await raj('place_order', { ...args, p_payment: 'pay_at_door', p_when_open: true })
  assert.equal(booked.status, 'placed', 'waits for opening time')
  const detail = await raj('order_detail', { p_order: booked.order_id })
  assert.ok(new Date(detail.scheduled_for) > new Date(), 'booked for later')
  assert.equal((await sql('select count(*)::int as n from deliveries where order_id = $1 and status <> $2', [booked.order_id, 'pending']))[0].n, 0,
    'no rider asked yet')

  const online = await raj('place_order', { ...args, p_payment: 'online', p_when_open: true })
  await raj('dev_pay', { p_order: online.order_id })
  await sql(`update orders set placed_at = now() - interval '1 hour' where id = $1`, [online.order_id])
  await service('expire_unpaid_orders', {})
  assert.equal((await raj('order_detail', { p_order: online.order_id })).status, 'placed', 'a paid booking is not cancelled as unpaid')

  assert.equal(await service('release_scheduled_orders', {}), 0, 'nothing before opening')
  await sql(`update orders set scheduled_for = now() - interval '1 minute' where id = any($1)`, [[booked.order_id, online.order_id]])
  await sql(`update stores set opens_at = '00:00', closes_at = '23:59' where id = $1`, [baner.id])
  assert.equal(await service('release_scheduled_orders', {}), 2)
  assert.equal((await raj('order_detail', { p_order: booked.order_id })).status, 'confirmed')
  await fails(raj('release_scheduled_orders', {}), 'permission denied for function release_scheduled_orders')
})
