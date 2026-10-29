// Change an order before packing: address in the same delivery area, size at the same price.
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
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const mira = as(await user('919811101301'))
const ola = as(await user('919811101302'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const sku = async (size) => (await sql(`select s.id, s.barcode, s.price from skus s join products p on p.id = s.product_id
  where p.title = 'Satin Slip Dress' and s.size = $1`, [size]))[0]
const reserved = async (id) => Number((await sql('select reserved from inventory where sku_id = $1 and store_id = $2', [id, baner.id]))[0].reserved)

let order, item, home
test('change the size before packing: same price only, the reservation moves', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  const s = await sku('S'), m = await sku('M'), l = await sku('L')
  home = await mira('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2B' } })
  order = (await mira('place_order', { p_address: home.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: s.id, qty: 1 }] })).order_id
  ;[item] = await sql('select id from order_items where order_id = $1', [order])
  const [rs, rm] = [await reserved(s.id), await reserved(m.id)]

  const after = await mira('order_change_size', { p_order: order, p_item: item.id, p_sku: m.id })
  assert.equal(after.items[0].size, 'M')
  assert.deepEqual([await reserved(s.id), await reserved(m.id)], [rs - 1, rm + 1])

  await fails(mira('order_change_size', { p_order: order, p_item: item.id, p_sku: m.id }), 'PICK_ANOTHER_SIZE')
  await sql('update skus set price = price + 10000 where id = $1', [l.id])
  await fails(mira('order_change_size', { p_order: order, p_item: item.id, p_sku: l.id }), 'SIZE_PRICE_DIFFERS')
  await sql('update skus set price = price - 10000 where id = $1', [l.id])
  const [other] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Sequin Party Top' limit 1`)
  await fails(mira('order_change_size', { p_order: order, p_item: item.id, p_sku: other.id }), 'PICK_ANOTHER_SIZE')
  await fails(ola('order_change_size', { p_order: order, p_item: item.id, p_sku: s.id }), 'ORDER_NOT_FOUND')
})

test('change the address: same delivery area only, your own address', async () => {
  const near = await mira('save_address', { p: { lat: 18.5625, lng: 73.7905, flat: '9C', label: 'Work' } })
  await sql(`update orders set address_snapshot = address_snapshot || '{"name": "Mira", "phone": "919811101301"}' where id = $1`, [order])
  const after = await mira('order_change_address', { p_order: order, p_address: near.id })
  assert.deepEqual([after.address.flat, after.address.label], ['9C', 'Work'])
  assert.deepEqual([after.address.name, after.address.phone], ['Mira', '919811101301'], 'keeps the name and phone on the order')

  const far = await mira('save_address', { p: { lat: 18.4529, lng: 73.8652, flat: '1A' } })
  await fails(mira('order_change_address', { p_order: order, p_address: far.id }), 'OTHER_AREA')
  const olas = await ola('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3D' } })
  await fails(mira('order_change_address', { p_order: order, p_address: olas.id }), 'ADDRESS_NOT_FOUND')
})

test('once packing starts, nothing can change', async () => {
  const s = await sku('S')
  await staff('floor_start', { p_order: order })
  await fails(mira('order_change_size', { p_order: order, p_item: item.id, p_sku: s.id }), 'ORDER_PACKING')
  await fails(mira('order_change_address', { p_order: order, p_address: home.id }), 'ORDER_PACKING')
})
