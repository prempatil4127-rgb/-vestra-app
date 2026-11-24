// Festival-aware restock forecast (migration 161): a same-weekday-weighted rate from the last 28 full days, times the
// demand-events calendar; predicted_24h / predicted_72h, reorder when available < 1.5 x a day's need or cover is short.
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
const customerId = await user('919811100361')
const customer = as(customerId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [other] = await sql(`select id from stores where code <> 'PNQ-BAN-01' order by code limit 1`)
const [zone] = await sql('select id from zones where store_id = $1 limit 1', [baner.id])
const day = async (k) => (await sql('select (_ist_day() + $1::int)::text as d', [k]))[0].d
await sql('delete from demand_events') // the seeded sale dates would move the numbers near them

const [a, b, c] = await sql(`select v.sku_id as id from inventory v where v.store_id = $1
                              and v.sku_id not in (select sku_id from _restock($1)) order by v.sku_id limit 3`, [baner.id])
// units pieces sold at noon IST, k days ago
const sell = async (sku, units, k) => {
  while (units > 0) {
    const qty = Math.min(units, 5)
    const [o] = await sql(`insert into orders (customer_id, store_id, zone_id, address_snapshot, delivery_mode, payment_method,
                                               status, subtotal, total, eta_at, placed_at)
                           values ($1, $2, $3, '{}', 'rider', 'pay_at_door', 'delivered', 100, 100, now(),
                                   ((_ist_day() - $4::int)::timestamp + interval '12 hours') at time zone 'Asia/Kolkata')
                           returning id`, [customerId, baner.id, zone.id, k])
    await sql('insert into order_items (order_id, sku_id, qty, unit_price) values ($1, $2, $3, 100)', [o.id, sku.id, qty])
    units -= qty
  }
}
const stock = (sku, available) => sql('update inventory set on_hand = reserved + $3 where store_id = $1 and sku_id = $2',
  [baner.id, sku.id, available])
const units14 = async (sku) => (await sql(`select coalesce(sum(i.qty), 0)::int as n from order_items i join orders o on o.id = i.order_id
                                           where i.sku_id = $1 and o.placed_at > now() - interval '14 days'`, [sku.id]))[0].n
const row = async (sku) => {
  const x = (await staff('store_restock_suggestions', {})).items.find((i) => i.sku_id === sku.id)
  return [Number(x.predicted_24h), Number(x.predicted_72h), Number(x.daily_avg), Number(x.days_cover), x.suggested_qty, x.event]
}

test('setup: 28 days of fixed sales', async () => {
  assert.ok(c, 'three unsold SKUs')
  for (let k = 1; k <= 28; k++) {
    await sell(a, 2, k)                 // 2 a day, every day
    await sell(c, 1, k)                 // 1 a day
    if (k % 7 === 0) await sell(b, 7, k) // 7 on each of the 4 days with today's weekday only
  }
  await stock(a, 3)
  await stock(b, 3)
  await stock(c, 3)
})

test('the numbers on even sales, with every old key kept', async () => {
  const r = await staff('store_restock_suggestions', {})
  const x = r.items.find((i) => i.sku_id === a.id)
  for (const k of ['units_14d', 'daily_avg', 'available', 'days_cover', 'suggested_qty', 'title', 'sku_code', 'store',
                   'predicted_24h', 'predicted_72h', 'event']) assert.ok(k in x, k)
  assert.equal(x.units_14d, await units14(a))
  assert.equal(x.available, 3)
  // 2 a day: 24 h = 2, 72 h = 6, cover 1.5 days; a week (14) - 3 on the shelf = 11
  assert.deepEqual(await row(a), [2, 6, 2, 1.5, 11, null])
  // 1 a day with 3 on the shelf: 3 days of cover and more than 1.5 days' need, so no order
  assert.deepEqual(await row(c), [1, 3, 1, 3, null, null])
})

test('weekday weighting: sales on today\'s weekday count 3x for today', async () => {
  // 28 pieces, all on today's weekday: today 28 x 3 / 36 = 2.33, other days 28 / 36 = 0.78; a week is 7 (1 a day).
  // 3 on the shelf is 3 days of cover, but under 1.5 x today's 2.33, so order a week: 7 - 3 = 4.
  assert.deepEqual(await row(b), [2.33, 3.89, 1, 3, 4, null])
})

test('an event multiplies the days it covers, for its store or every store', async () => {
  const [d0, d2, d5, d9] = [await day(0), await day(2), await day(5), await day(9)]
  let list = await admin('ops_save_demand_event', { p_id: null, p_name: 'Other store sale', p_starts_on: d0, p_ends_on: d2,
                                                    p_multiplier: 3, p_store: other.id })
  assert.deepEqual(await row(c), [1, 3, 1, 3, null, null], 'another store\'s event changes nothing here')

  list = await admin('ops_save_demand_event', { p_id: null, p_name: 'Diwali rush', p_starts_on: d0, p_ends_on: d2,
                                                p_multiplier: 1.5, p_store: baner.id })
  // today to day 2 at 1.5: 24 h = 1.5, 72 h = 4.5, a week = 4.5 + 4 = 8.5 (1.21 a day), cover 3 / 1.21 = 2.5 < 3:
  // order ceil(8.5) - 3 = 6
  assert.deepEqual(await row(c), [1.5, 4.5, 1.21, 2.5, 6, 'Diwali rush'])
  const ev = list.find((e) => e.name === 'Diwali rush')
  assert.equal(ev.active, true)
  assert.equal(Number(ev.multiplier), 1.5)

  await admin('ops_delete_demand_event', { p_id: ev.id })
  list = await admin('ops_save_demand_event', { p_id: null, p_name: 'Year-end sale', p_starts_on: d5, p_ends_on: d9,
                                                p_multiplier: 1.4 })
  const [p24, p72, avg, , , event] = await row(c)
  assert.deepEqual([p24, p72, event], [1, 3, 'Year-end sale'], 'upcoming: named, and only days 5-6 move')
  assert.equal(avg, 1.11) // (5 + 2 x 1.4) / 7

  const ye = list.find((e) => e.name === 'Year-end sale')
  list = await admin('ops_save_demand_event', { p_id: ye.id, p_name: 'Year-end sale', p_starts_on: d5, p_ends_on: d9,
                                                p_multiplier: 1.3 })
  assert.equal(Number(list.find((e) => e.id === ye.id).multiplier), 1.3)
  for (const e of list) await admin('ops_delete_demand_event', { p_id: e.id })
  assert.deepEqual(await admin('ops_demand_events', {}), [])
})

test('bad events are refused', async () => {
  const d0 = await day(0)
  const ok = { p_id: null, p_name: 'Sale', p_starts_on: d0, p_ends_on: d0, p_multiplier: 1.3 }
  await fails(admin('ops_save_demand_event', { ...ok, p_name: ' ' }), 'BAD_EVENT')
  await fails(admin('ops_save_demand_event', { ...ok, p_ends_on: await day(-1) }), 'BAD_EVENT')
  await fails(admin('ops_save_demand_event', { ...ok, p_ends_on: await day(61) }), 'BAD_EVENT')
  await fails(admin('ops_save_demand_event', { ...ok, p_multiplier: 6 }), 'BAD_EVENT')
  await fails(admin('ops_save_demand_event', { ...ok, p_store: customerId }), 'STORE_NOT_FOUND')
  await fails(admin('ops_save_demand_event', { ...ok, p_id: customerId }), 'EVENT_NOT_FOUND')
})

test('permissions: the calendar is ops only', async () => {
  for (const who of [manager, staff, customer]) {
    await fails(who('ops_demand_events', {}), 'NOT_ALLOWED')
    await fails(who('ops_save_demand_event', { p_id: null, p_name: 'X', p_starts_on: await day(0), p_ends_on: await day(0),
                                               p_multiplier: 2 }), 'NOT_ALLOWED')
    await fails(who('ops_delete_demand_event', { p_id: customerId }), 'NOT_ALLOWED')
  }
  await fails(customer('store_restock_suggestions', {}), 'NOT_ALLOWED')
  await fails(staff('store_restock_suggestions', { p_store: other.id }), 'NOT_ALLOWED')
  const all = await admin('ops_restock_suggestions', { p_store: baner.id })
  assert.equal(all.items.find((x) => x.sku_id === a.id).suggested_qty, 11)
})
