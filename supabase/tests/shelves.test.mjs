// Store Console phase 2: shelves. Stock sits on shelves, RECEIVING or PACKED, and those always add up to store stock
// through receiving, put-away, moves, picking, dispatch, cancels and counts.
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
const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const rider = as(await user('919000000004'))
const customer = as(await user('919811100091'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id, s.barcode, s.sku_code, p.brand_id from skus s join products p on p.id = s.product_id
                          where p.title = 'Liquid Eyeliner'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400020', p_role: 'store_staff', p_name: 'Kiran' })
const picker = as(await user('919811400020'))
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2B' } })
const place = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const stock = async () => (await manager('store_stock', { p_query: item.sku_code }))[0]
const where = (s) => Object.fromEntries(s.locations.map((l) => [l.code, l.qty]))
const balanced = async () => assert.deepEqual(await admin('ops_stock_mismatches', { p_store: baner.id }), [])

let face, start
test('the seeded stock starts on its pick face shelf', async () => {
  await balanced()
  const s = await stock()
  face = s.pick_face
  start = s.on_hand
  assert.deepEqual(where(s), { [face]: start })
})

test('managers add shelves; codes are checked', async () => {
  const r = await manager('store_add_shelves', { p_codes: ['a-01-1', 'A-01-2'] })
  assert.equal(r.added, 2)
  assert.ok(r.shelves.some((l) => l.code === 'A-01-1'))
  await fails(manager('store_add_shelves', { p_codes: ['A 01'] }), 'BAD_SHELF')
  await fails(picker('store_add_shelves', { p_codes: ['B-01'] }), 'NOT_ALLOWED')
})

test('received pieces wait in RECEIVING until put away', async () => {
  const ship = await admin('brand_create_shipment', { p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 3 }] })
  await picker('store_receive_shipment', { p_shipment: ship.shipment_id, p_items: [{ sku_id: item.id, received: 3, damaged: 0 }] })
  assert.equal(where(await stock()).RECEIVING, 3)
  assert.ok((await picker('store_stock', { p_view: 'put_away' })).some((x) => x.sku_id === item.id))
  await fails(picker('store_putaway', { p_sku: item.id, p_shelf: 'A-01-1', p_qty: 4 }), 'NOT_ENOUGH_HERE')
  await fails(picker('store_putaway', { p_sku: item.id, p_shelf: 'Z-99', p_qty: 1 }), 'SHELF_NOT_FOUND')
  await picker('store_putaway', { p_sku: item.id, p_shelf: 'A-01-1', p_qty: 3 })
  const s = await stock()
  assert.equal(s.pick_face, face, 'the pick face stays where it was')
  assert.deepEqual(where(s), { [face]: start, 'A-01-1': 3 })
  await balanced()
})

test('moves between shelves', async () => {
  await picker('store_move_stock', { p_sku: item.id, p_from: 'A-01-1', p_to: 'A-01-2', p_qty: 1 })
  assert.deepEqual(where(await stock()), { [face]: start, 'A-01-1': 2, 'A-01-2': 1 })
  assert.deepEqual((await picker('store_stock', { p_query: 'a-01-2' })).map((x) => x.sku_id), [item.id], 'search by shelf')
  await fails(manager('store_retire_shelf', { p_code: 'A-01-2' }), 'SHELF_NOT_EMPTY')
})

let order
test('not on shelf sends the picker to the next shelf; packing takes it from there, pickup from PACKED', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await picker('picker_clock', { p_action: 'in' })
  order = await place()
  let jobs = await picker('picker_jobs')
  assert.equal(jobs.orders[0].items[0].bin_code, face, 'pick face first')
  jobs = await picker('picker_not_on_shelf', { p_order: order, p_sku: item.id, p_shelf: face })
  assert.equal(jobs.orders[0].items[0].bin_code, 'A-01-1', 'then the shelf with most')
  assert.ok((await manager('store_stock', { p_view: 'flagged' })).some((x) => x.sku_id === item.id))

  await picker('picker_start', { p_order: order })
  await picker('picker_pack', { p_order: order, p_scanned: [item.barcode] })
  assert.deepEqual(where(await stock()), { [face]: start, 'A-01-1': 1, 'A-01-2': 1, PACKED: 1 })
  await balanced()

  const [{ order_no }] = await sql('select order_no from orders where id = $1', [order])
  await rider('rider_accept', { p_order: order })
  await rider('rider_pickup', { p_order: order, p_code: order_no })
  const s = await stock()
  assert.equal(s.on_hand, start + 2)
  assert.equal(where(s).PACKED, undefined)
  await balanced()
})

test('a packed order that is cancelled goes back to RECEIVING; counts take from there first', async () => {
  const again = await place()
  await picker('picker_start', { p_order: again })
  await picker('picker_pack', { p_order: again, p_scanned: [item.barcode] })
  await admin('ops_order_action', { p_order: again, p_action: 'cancel', p_reason: 'Customer called to cancel' })
  let s = await stock()
  assert.equal(where(s).RECEIVING, 1)
  assert.equal(where(s).PACKED, undefined)
  await manager('store_count', { p_sku: item.id, p_counted: s.on_hand - 1 })
  s = await stock()
  assert.equal(where(s).RECEIVING, undefined)
  await balanced()
})

test('putting away clears a not-on-shelf flag; empty shelves can be retired', async () => {
  await manager('store_move_stock', { p_sku: item.id, p_from: 'A-01-2', p_to: 'RECEIVING', p_qty: 1 })
  await manager('store_putaway', { p_sku: item.id, p_shelf: face, p_qty: 1 })
  assert.ok(!(await stock()).locations.some((l) => l.flagged))
  assert.equal((await manager('store_retire_shelf', { p_code: 'A-01-2' })).some((l) => l.code === 'A-01-2'), false)
  await balanced()
})
