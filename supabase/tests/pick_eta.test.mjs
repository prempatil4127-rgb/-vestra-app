// Pick time estimate (migration 167): pieces x the store's seconds per piece over 14 days (pick_item_s with fewer than
// 3 picked orders), as order_detail.pick_eta_s (seconds left while confirmed or picking; null once packed).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
await sql(`update app_config set value = '2' where key = 'picker_max_orders'`)
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const customer = as(await user('919811100190'))
const stranger = as(await user('919811100191'))
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update inventory set on_hand = on_hand + 50 where sku_id = $1`, [item.id])
await sql(`delete from order_events where kind in ('picking', 'packed')`) // no pick history from the seed
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '1A' } })
const place = async (qty) => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty }],
                                                              p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400101', p_role: 'store_staff', p_name: 'Anu' })
const anu = as(await user('919811400101'))
const eta = async (o) => (await customer('order_detail', { p_order: o })).pick_eta_s
// A past order of `pieces` picked in `secs` seconds a day ago.
const history = async (pieces, secs) => {
  const o = await place(pieces)
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1`, [o]) // out of the queue
  await sql(`insert into order_events (order_id, at, kind) values ($1, now() - interval '1 day', 'picking'),
             ($1, now() - interval '1 day' + make_interval(secs => $2), 'packed')`, [o, secs])
}
let first

test('no pick history: the default 60 seconds a piece', async () => {
  await anu('picker_clock', { p_action: 'in' })
  first = await place(2)
  assert.equal((await sql('select status from orders where id = $1', [first]))[0].status, 'confirmed')
  assert.equal(await eta(first), 120)
})

test('with 3 picked orders in 14 days: the store\'s own seconds a piece', async () => {
  await history(1, 30)
  await history(2, 50)
  assert.equal(await eta(first), 120, 'two orders are not enough yet')
  await history(3, 100) // 180 s over 6 pieces = 30 s a piece
  assert.equal(await eta(first), 60)
  // Older than 14 days doesn't count.
  await sql(`update orders set placed_at = now() - interval '15 days'
             where id in (select order_id from order_events where kind = 'packed' and order_id <> $1)`, [first])
  assert.equal(await eta(first), 120)
  await sql(`update orders set placed_at = now() where status = 'cancelled' and placed_at < now() - interval '14 days'`)
})

test('while picking it counts down; once packed it is null', async () => {
  await anu('picker_start', { p_order: first })
  await sql(`update order_events set at = now() - interval '20 seconds' where order_id = $1 and kind = 'picking'`, [first])
  assert.ok(Math.abs(await eta(first) - 40) <= 1, 'a 60 s target, 20 s in')
  await sql(`update order_events set at = now() - interval '5 minutes' where order_id = $1 and kind = 'picking'`, [first])
  assert.equal(await eta(first), 0, 'running late: 0, never negative')
  await anu('picker_pack', { p_order: first, p_scanned: [item.barcode, item.barcode] })
  assert.equal(await eta(first), null)
})

test('an odd history is kept between 10 and 600 seconds a piece; pick_item_s is set by ops, 10 to 600', async () => {
  await sql(`delete from order_events where kind in ('picking', 'packed')`)
  for (let i = 0; i < 3; i++) await history(2, 1) // half a second a piece
  const o = await place(1)
  assert.equal(await eta(o), 10)

  for (const bad of [9, 601, 30.5, 'slow']) {
    await fails(admin('ops_set_config', { p_key: 'pick_item_s', p_value: bad }), 'BAD_SETTING')
  }
  await fails(anu('ops_set_config', { p_key: 'pick_item_s', p_value: 90 }), 'NOT_ALLOWED')
  await sql(`delete from order_events where kind in ('picking', 'packed')`)
  await admin('ops_set_config', { p_key: 'pick_item_s', p_value: 90 })
  assert.equal(await eta(o), 90)
})

test('only the order\'s customer (or ops) sees it', async () => {
  await fails(stranger('order_detail', { p_order: first }), 'ORDER_NOT_FOUND')
  assert.equal((await admin('order_detail', { p_order: first })).pick_eta_s, null)
})
