// Inventory and store performance for central: stock value and cost, sales and contribution, losses, returns,
// unsellable stock and demand, per store with its city and cluster.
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
const samId = await user('919000000004')
const customer = as(await user('919811100095'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id, s.price, b.commission_pct::float8 as pct from skus s join products p on p.id = s.product_id
                          join brands b on b.id = p.brand_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '5E' } })
const act = (order, action, p = {}) => admin('ops_order_action', { p_order: order, p_action: action, p_reason: 'Test run', p })
const report = async (days = 30) => (await admin('ops_inventory_report', { p_days: days })).stores
const mine = async () => (await report()).find((s) => s.id === baner.id)

test('stock: pieces, value at selling price, and cost after the brand\'s commission, matching the shelves', async () => {
  const s = await mine()
  const [x] = await sql(`select sum(v.on_hand)::int as units, sum(v.on_hand * k.price)::bigint as value,
                                round(sum(v.on_hand * k.price * (1 - b.commission_pct / 100)))::bigint as cost
                         from inventory v join skus k on k.id = v.sku_id join products p on p.id = k.product_id join brands b on b.id = p.brand_id
                         where v.store_id = $1`, [baner.id])
  assert.equal(s.stock.units, x.units)
  assert.equal(s.stock.value, Number(x.value))
  assert.equal(s.stock.cost, Number(x.cost))
  assert.ok(s.stock.cost < s.stock.value)
  assert.equal(s.city, 'Pune')
  assert.equal(s.cluster, null)
  assert.ok(s.lat > 18 && s.lng > 73)
})

test('a delivered order counts as sales, commission and rider pay; contribution adds up', async () => {
  const before = await mine()
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 2 }],
                                                        p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  await act(order_id, 'start_picking')
  await act(order_id, 'packed')
  await act(order_id, 'assign', { rider_id: samId })
  await act(order_id, 'dispatch')
  await act(order_id, 'delivered', { paid: 'cash' })
  const s = await mine()
  assert.equal(s.sales.delivered, before.sales.delivered + 1)
  assert.equal(s.sales.units, before.sales.units + 2)
  assert.equal(s.sales.value - before.sales.value, 2 * Number(item.price))
  assert.equal(s.money.commission - before.money.commission, Math.round(2 * Number(item.price) * item.pct / 100))
  assert.ok(s.money.rider_pay > before.money.rider_pay, 'the rider was paid')
  const m = s.money
  assert.equal(m.contribution, m.commission + m.fees - m.discounts - m.rider_pay - m.adjustments - m.written_off)
  assert.ok(s.demand.some((d) => d.sku_id === item.id && d.units >= 2), 'the eyeliner shows in demand')
})

test('stock found missing in a count is a loss at cost', async () => {
  const before = await mine()
  const [{ on_hand }] = await sql('select on_hand from inventory where store_id = $1 and sku_id = $2', [baner.id, item.id])
  await manager('store_count', { p_sku: item.id, p_counted: on_hand - 3 })
  const s = await mine()
  assert.equal(s.unsellable.adjusted_units - before.unsellable.adjusted_units, 3)
  assert.equal(s.money.adjustments - before.money.adjustments, Math.round(3 * Number(item.price) * (1 - item.pct / 100)))
})

test('central sets city and cluster; only central sees the report', async () => {
  await fails(admin('ops_set_store_area', { p_store: baner.id, p_city: ' ', p_cluster: 'West' }), 'CITY_REQUIRED')
  assert.deepEqual(await admin('ops_set_store_area', { p_store: baner.id, p_city: 'Pune', p_cluster: ' Pune West ' }),
    { city: 'Pune', cluster: 'Pune West' })
  assert.equal((await mine()).cluster, 'Pune West')
  await fails(manager('ops_inventory_report', {}), 'NOT_ALLOWED')
  await fails(manager('ops_set_store_area', { p_store: baner.id, p_city: 'Pune', p_cluster: '' }), 'NOT_ALLOWED')
  assert.ok((await report(7)).length >= 2, 'every active store')
})

test('stock added in a count is not counted as income', async () => {
  const before = await mine()
  const [{ on_hand }] = await sql('select on_hand from inventory where store_id = $1 and sku_id = $2', [baner.id, item.id])
  await manager('store_count', { p_sku: item.id, p_counted: on_hand + 5 })
  const s = await mine()
  assert.equal(s.money.adjustments, before.money.adjustments)
  assert.equal(s.money.contribution, before.money.contribution)
})
