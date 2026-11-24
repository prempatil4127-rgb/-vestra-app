// Restock suggestions: delivered sales per SKU (28 full days, weekday-weighted since migration 161), daily average,
// available stock, days of cover and a week's order when cover is short. Store staff see their store only; ops see all.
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

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const customerId = await user('919811100171')
const customer = as(customerId)
const [baner] = await sql(`select id, code from stores where code = 'PNQ-BAN-01'`)
const [other] = await sql(`select id from stores where code <> 'PNQ-BAN-01' order by code limit 1`)
const [zone] = await sql('select id from zones where store_id = $1 limit 1', [baner.id])
await sql('delete from demand_events') // the seeded sale dates would move the numbers near them

// Four SKUs stocked at Baner with no sales yet.
const [a, b, c, d] = await sql(`select v.sku_id as id from inventory v where v.store_id = $1
                                  and v.sku_id not in (select sku_id from _restock($1)) order by v.sku_id limit 4`, [baner.id])
const sell = async (sku, units, { daysAgo = 2, status = 'delivered', returned = 0 } = {}) => {
  while (units > 0) {
    const qty = Math.min(units, 5)
    const [o] = await sql(`insert into orders (customer_id, store_id, zone_id, address_snapshot, delivery_mode, payment_method,
                                               status, subtotal, total, eta_at, placed_at)
                           values ($1, $2, $3, '{}', 'rider', 'pay_at_door', $4, 100, 100, now(), now() - make_interval(days => $5))
                           returning id`, [customerId, baner.id, zone.id, status, daysAgo])
    const back = Math.min(returned, qty)
    await sql('insert into order_items (order_id, sku_id, qty, unit_price, returned_qty) values ($1, $2, $3, 100, $4)', [o.id, sku.id, qty, back])
    returned -= back
    units -= qty
  }
}
const stock = (sku, available) => sql('update inventory set on_hand = reserved + $3 where store_id = $1 and sku_id = $2',
  [baner.id, sku.id, available])

test('setup: fixed sales and stock', async () => {
  assert.ok(d, 'four unsold SKUs')
  // All sold 2 days ago, so a week's forecast is the pieces sold / 4 (28 days).
  await sell(a, 28)                       // 1 a day
  await stock(a, 1)                       // 1 day of cover: order 7 - 1 = 6
  await sell(b, 7)                        // 0.25 a day
  await stock(b, 10)                      // 40 days: no order
  await sell(c, 10, { returned: 3 })      // 7 kept: 0.25 a day
  await stock(c, 0)                       // none left: order ceil(1.75) = 2
  await sell(d, 20, { daysAgo: 29 })      // too old
  await sell(d, 5, { status: 'cancelled' })
  await sell(d, 5, { status: 'picking' })  // not delivered yet
})

test('the numbers, most urgent first', async () => {
  const r = await staff('store_restock_suggestions', {})
  assert.equal(r.cover_days, 3)
  const mine = r.items.filter((x) => [a.id, b.id, c.id, d.id].includes(x.sku_id))
  assert.deepEqual(mine.map((x) => [x.sku_id, x.units_14d, Number(x.daily_avg), x.available, Number(x.days_cover), x.suggested_qty]), [
    [c.id, 7, 0.25, 0, 0, 2],
    [a.id, 28, 1, 1, 1, 6],
    [b.id, 7, 0.25, 10, 40, null],
  ])
  assert.ok(mine[0].title && mine[0].sku_code && mine[0].store.code === baner.code)
  const covers = r.items.map((x) => Number(x.days_cover))
  assert.deepEqual(covers, [...covers].sort((x, y) => x - y), 'sorted by cover')
})

test('restock_cover_days moves the line', async () => {
  await sql(`update app_config set value = '45' where key = 'restock_cover_days'`)
  const b2 = (await manager('store_restock_suggestions', { p_store: baner.id })).items.find((x) => x.sku_id === b.id)
  assert.equal(b2.suggested_qty, 0, 'under 45 days of cover, but a week is already on the shelf')
  await sql(`update app_config set value = '3' where key = 'restock_cover_days'`)
})

test('permissions: store people see their own store only; ops see all', async () => {
  await fails(customer('store_restock_suggestions', {}), 'NOT_ALLOWED')
  await fails(rider('store_restock_suggestions', {}), 'NOT_ALLOWED')
  await fails(staff('store_restock_suggestions', { p_store: other.id }), 'NOT_ALLOWED')
  await fails(manager('ops_restock_suggestions', {}), 'NOT_ALLOWED')
  await fails(customer('ops_restock_suggestions', {}), 'NOT_ALLOWED')
  const all = await admin('ops_restock_suggestions', {})
  assert.equal(all.items.find((x) => x.sku_id === a.id).suggested_qty, 6)
  assert.equal((await admin('ops_restock_suggestions', { p_store: other.id })).items.some((x) => x.sku_id === a.id), false)
})
