// Sale drops (migrations 157, 158): ops set up a flash sale, shoppers queue, batches are let in, and admitted
// shoppers buy drop units at the drop price inside their window.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const people = []
for (let i = 1; i <= 4; i++) {
  const id = await user(`91981150000${i}`)
  const who = as(id)
  const home = await who('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: String(i) } })
  people.push({ id, who, home })
}
const [c1, c2, c3, c4] = people
const store = c1.home.store_id
const [tint] = await sql(`select s.id, s.price from skus s join products p on p.id = s.product_id
                          where p.title = 'Matte Lip Tint' and s.colour = 'Brick'`)
await sql('update inventory set on_hand = 10, reserved = 0 where store_id = $1 and sku_id = $2', [store, tint.id])
const bag = [{ sku_id: tint.id, qty: 1 }]
const iso = (min) => new Date(Date.now() + min * 60000).toISOString()
const tick = async () => {
  await sql('update drops set last_admit_at = null')  // as if 10 seconds passed
  await service('redispatch_all')
}
let drop
const buy = (p, extra = {}) => p.who('place_order', {
  p_address: p.home.id, p_items: bag, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
  p_drop: drop.id, ...extra })
const status = (p) => p.who('drop_status', { p_drop: drop.id })
const tokens = async () => (await sql(`select count(*)::int as all, count(*) filter (where order_id is null)::int as free
                                       from drop_tokens where drop_id = $1`, [drop.id]))[0]
const dropEvents = async () => (await sql(`select user_id from live_events where topic = 'drop' and ref = $1`, [drop.id]))
  .map((r) => r.user_id)

test('only ops create, edit and pause drops; bad drops are refused', async () => {
  const args = { p_name: 'Lip drop', p_starts_at: iso(-1), p_ends_at: iso(60), p_store_ids: [store],
                 p_items: [{ sku_id: tint.id, drop_price: 19900, units: 2 }], p_limit: 1, p_batch_size: 2 }
  await fails(c1.who('ops_drop_save', args), 'NOT_ALLOWED')
  await fails(c1.who('ops_drops'), 'NOT_ALLOWED')
  await assert.rejects(c1.who('_drops_tick'), 'the admission job is not a customer API')
  await fails(admin('ops_drop_save', { ...args, p_ends_at: iso(-2) }), 'BAD_DROP')
  await fails(admin('ops_drop_save', { ...args, p_items: [{ sku_id: tint.id, drop_price: tint.price + 1, units: 2 }] }), 'BAD_DROP')
  await fails(admin('ops_drop_save', { ...args, p_items: [{ sku_id: tint.id, drop_price: 100, units: 0 }] }), 'BAD_DROP')
  await fails(admin('ops_drop_save', { ...args, p_window_s: 5 }), 'BAD_DROP')

  drop = await admin('ops_drop_save', args)
  assert.equal(drop.state, 'live')
  assert.equal(drop.window_s, 120, 'default checkout window')
  assert.deepEqual(await tokens(), { all: 2, free: 2 }, 'one token a unit at the one store')
  await fails(c1.who('ops_drop_pause', { p_drop: drop.id, p_paused: true }), 'NOT_ALLOWED')
  drop = await admin('ops_drop_pause', { p_drop: drop.id, p_paused: true })
  assert.equal(drop.state, 'paused')

  const everywhere = await admin('ops_drop_save', { ...args, p_name: 'Everywhere', p_store_ids: null, p_starts_at: iso(30) })
  assert.equal((await sql('select count(*)::int as n from drop_tokens where drop_id = $1', [everywhere.id]))[0].n, 4,
               'no stores means every store: 2 units at each of the 2 stores')
})

test('the storefront lists drops without any internal data', async () => {
  const list = await c1.who('drops_live')
  const d = list.find((x) => x.id === drop.id)
  assert.equal(d.units_left, 2)
  assert.equal(d.items[0].drop_price, 19900)
  assert.equal(d.items[0].price, tint.price)
  for (const key of ['batch_size', 'window_s', 'waiting', 'admitted', 'store_ids', 'created_by']) {
    assert.equal(key in d, false, `${key} is internal`)
  }
  assert.equal(list.find((x) => x.name === 'Everywhere').state, 'upcoming')
  await fails(c1.who('drop_join', { p_drop: list.find((x) => x.name === 'Everywhere').id }), 'DROP_NOT_STARTED')
})

test('shoppers queue in the order they join; while paused nobody is let in', async () => {
  for (const p of [c1, c2, c3]) await p.who('drop_join', { p_drop: drop.id })
  await tick()
  const s3 = await status(c3)
  assert.equal(s3.status, 'waiting')
  assert.equal(s3.position, 3)
  assert.equal(s3.eta_s, 20, 'two batches of 2 ahead, 10 s each')
  assert.equal((await status(c1)).position, 1)
  assert.equal((await c1.who('drop_join', { p_drop: drop.id })).position, 1, 'joining again keeps your place')
  await fails(drop_status_for_someone_else(), 'Unknown parameter p_user for drop_status')
  assert.deepEqual(await dropEvents(), [])
})

function drop_status_for_someone_else() {
  return c3.who('drop_status', { p_drop: drop.id, p_user: c1.id })
}

test('a batch is let in, each admitted shopper gets a live event, and the rest wait', async () => {
  await admin('ops_drop_pause', { p_drop: drop.id, p_paused: false })
  await tick()
  const s1 = await status(c1)
  assert.equal(s1.status, 'admitted')
  assert.equal(s1.admitted, true)
  assert.ok(new Date(s1.window_ends_at) > new Date())
  assert.equal((await status(c2)).status, 'admitted')
  const s3 = await status(c3)
  assert.equal(s3.status, 'waiting')
  assert.equal(s3.position, 1)
  assert.deepEqual((await dropEvents()).sort(), [c1.id, c2.id].sort())
})

test('only an admitted shopper buys at the drop price, up to the limit', async () => {
  await fails(buy(c3), 'DROP_NOT_YOUR_TURN')
  await fails(buy(c4), 'DROP_NOT_YOUR_TURN')
  const q = await c1.who('quote_order', { p_address: c1.home.id, p_items: bag, p_drop: drop.id })
  assert.equal(q.lines[0].price, 19900)
  assert.equal(q.lines[0].drop, true)
  assert.equal(q.drop_id, drop.id)
  assert.equal((await c3.who('quote_order', { p_address: c3.home.id, p_items: bag, p_drop: drop.id })).lines[0].price,
               tint.price, 'not their turn: the usual price')

  const placed = await buy(c1, { p_expected_total: q.total })
  const [item] = await sql('select unit_price from order_items where order_id = $1', [placed.order_id])
  assert.equal(item.unit_price, 19900)
  assert.deepEqual(await tokens(), { all: 2, free: 1 })
  await fails(buy(c1), 'DROP_LIMIT')
  await fails(c1.who('place_order', { p_address: c1.home.id, p_items: [{ sku_id: tint.id, qty: 2 }], p_mode: 'rider',
                                      p_try_at_door: false, p_payment: 'pay_at_door', p_drop: drop.id }), 'DROP_LIMIT')
  assert.equal((await status(c1)).bought, 1)
})

test('pause stops drop checkouts; resuming gives a running window back', async () => {
  await admin('ops_drop_pause', { p_drop: drop.id, p_paused: true })
  await fails(buy(c2), 'DROP_PAUSED')
  await sql(`update drop_queue set window_ends_at = now() + interval '5 seconds' where user_id = $1`, [c2.id])
  await admin('ops_drop_pause', { p_drop: drop.id, p_paused: false })
  const [w] = await sql(`select extract(epoch from window_ends_at - now())::int as s from drop_queue where user_id = $1`, [c2.id])
  assert.ok(w.s >= 119, `a full window again (${w.s} s)`)
})

test('a window that runs out passes the slot to the next shopper', async () => {
  await sql(`update drop_queue set window_ends_at = now() - interval '1 second' where user_id = $1`, [c2.id])
  await fails(buy(c2), 'DROP_WINDOW_OVER')
  await tick()
  assert.equal((await status(c2)).status, 'window_over')
  assert.equal((await status(c3)).status, 'admitted')
  assert.ok((await dropEvents()).includes(c3.id))
})

test('never more sold than units: once the tokens are gone, nobody else gets one', async () => {
  await buy(c3)
  assert.deepEqual(await tokens(), { all: 2, free: 0 })
  await fails(c4.who('drop_join', { p_drop: drop.id }), 'DROP_SOLD_OUT')
  // Even someone let in by mistake can't buy a unit that isn't there.
  await sql(`insert into drop_queue (drop_id, user_id, status, admitted_at, window_ends_at)
             values ($1, $2, 'admitted', now(), now() + interval '2 minutes')`, [drop.id, c4.id])
  await fails(buy(c4), 'DROP_SOLD_OUT')
  assert.equal((await sql('select count(*)::int as n from orders where customer_id = $1', [c4.id]))[0].n, 0)
  assert.equal((await c1.who('drops_live')).find((x) => x.id === drop.id).units_left, 0)
})

test('cancels, unpaid orders that expire and returns give units back', async () => {
  const [o1] = await sql(`select o.id from orders o join drop_tokens t on t.order_id = o.id where o.customer_id = $1`, [c1.id])
  await c1.who('cancel_order', { p_order: o1.id })
  assert.deepEqual(await tokens(), { all: 2, free: 1 })

  const paid = await buy(c4, { p_payment: 'online' })
  assert.equal(paid.status, 'placed')
  assert.deepEqual(await tokens(), { all: 2, free: 0 })
  await sql(`update orders set placed_at = now() - interval '1 hour' where id = $1`, [paid.order_id])
  await service('expire_unpaid_orders')
  assert.deepEqual(await tokens(), { all: 2, free: 1 })

  const [o3] = await sql(`select o.id from orders o join drop_tokens t on t.order_id = o.id where o.customer_id = $1`, [c3.id])
  await sql('update order_items set returned_qty = 1 where order_id = $1', [o3.id])
  assert.deepEqual(await tokens(), { all: 2, free: 2 })
  assert.equal((await status(c1)).bought, 0, 'a cancelled order no longer counts toward the limit')
})

test('ops can lower units; units already sold stay sold', async () => {
  await sql(`update drop_queue set window_ends_at = now() + interval '2 minutes', status = 'admitted' where user_id = $1`, [c2.id])
  await buy(c2)
  const edited = await admin('ops_drop_save', { p_drop: drop.id, p_name: 'Lip drop', p_starts_at: iso(-1), p_ends_at: iso(60),
                                                p_store_ids: [store], p_items: [{ sku_id: tint.id, drop_price: 19900, units: 1 }],
                                                p_limit: 1, p_batch_size: 2 })
  assert.deepEqual(await tokens(), { all: 1, free: 0 })
  assert.equal(edited.items[0].sold, 1)
  assert.equal(edited.items[0].left, 0)
  assert.equal((await admin('ops_drops')).length, 2)
})
