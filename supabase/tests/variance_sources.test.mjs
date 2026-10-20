// Store variance phase 5b: variances from damage on arrival, written-off returns and items missing at pick (settled by
// the shelf's count), and charges people see and can dispute once.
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
const customer = as(await user('919811100071'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400071', p_role: 'store_staff', p_name: 'Meera' })
const meeraId = await user('919811400071')
const meera = as(meeraId)
const [item] = await sql(`select s.id, s.sku_code, p.brand_id from skus s join products p on p.id = s.product_id
                          where p.title = 'Liquid Eyeliner' order by s.sku_code limit 1`)
const bySource = async (source) => (await manager('store_variances', { p_source: source })).variances

test('pieces damaged on arrival get a settled variance', async () => {
  const ship = await admin('brand_create_shipment', { p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 5 }] })
  await meera('store_receive_shipment', { p_shipment: ship.shipment_id, p_items: [{ sku_id: item.id, received: 3, damaged: 2 }] })
  const [v] = await bySource('receiving_damage')
  assert.deepEqual([v.status, v.loss_pieces], ['auto_approved', 2])
  const d = await manager('store_variance', { p_variance: v.id })
  assert.equal(d.ref_id, ship.shipment_id)
  assert.deepEqual(d.lines.map((l) => [l.expected, l.counted]), [[5, 3]])
})

test('a return written off gets a settled variance', async () => {
  const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '7F' } })
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                       p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  const [ret] = await sql(`insert into returns (order_id, kind, reason) values ($1, 'at_door', 'Torn') returning id`, [order_id])
  const [ri] = await sql(`insert into return_items (return_id, order_item_id, qty)
                          select $1, id, 1 from order_items where order_id = $2 returning id`, [ret.id, order_id])
  await meera('store_receive_return', { p_return: ret.id, p_grades: [{ return_item_id: ri.id, grade: 'write_off' }] })
  const [v] = await bySource('return_write_off')
  assert.deepEqual([v.status, v.loss_pieces], ['auto_approved', 1])
})

test('missing at pick opens a variance that the shelf\'s count settles', async () => {
  const [spot] = await sql(`select ss.location_id, l.code, ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id
                            where l.store_id = $1 and l.kind = 'shelf' and ss.sku_id = $2 and ss.qty > 1 limit 1`, [baner.id, item.id])
  await sql('update shelf_stock set flagged_at = now(), flagged_by = $1 where location_id = $2 and sku_id = $3',
            [meeraId, spot.location_id, item.id])
  let [v] = await bySource('missing_at_pick')
  assert.equal(v.status, 'pending')
  const waiting = (await manager('store_variances', {})).waiting
  assert.equal((await manager('store_variances', { p_status: 'pending' })).variances.some((x) => x.id === v.id), true)
  assert.equal(waiting, 0, 'a count settles it, so it isn\'t waiting for a manager')
  await fails(manager('store_variance_decide', { p_variance: v.id, p_action: 'approve' }), 'SETTLED_BY_COUNT')

  // Count the shelf: the item is one short, then the recount agrees and the manager approves.
  const t = (await meera('store_counts')).to_count.find((x) => x.shelf === spot.code)
  const counts = (await sql(`select sku_id, qty from shelf_stock where location_id = $1 and (qty > 0 or flagged_at is not null)`,
                            [spot.location_id])).map((c) => ({ ...c, qty: c.sku_id === item.id ? c.qty - 1 : c.qty }))
  await meera('store_count_start', { p_task: t.id })
  await meera('store_count_submit', { p_task: t.id, p_counts: counts })
  await manager('store_count_start', { p_task: t.id })
  await manager('store_count_submit', { p_task: t.id, p_counts: counts })
  await manager('store_count_decide', { p_task: t.id, p_action: 'approve' })
  v = await manager('store_variance', { p_variance: v.id })
  assert.equal(v.status, 'approved')
  assert.equal(v.loss_pieces, 1)
  assert.match(v.note, /^Settled by count CC-BAN01-\d{6} \(VAR-BAN01-\d{6}\)\.$/)
  assert.deepEqual(v.events.map((e) => e.kind), ['raised', 'settled'])
})

test('a charged picker sees the charge and can dispute it once', async () => {
  const [spot] = await sql(`select l.code from shelf_stock ss join store_locations l on l.id = ss.location_id
                            where l.store_id = $1 and l.kind = 'shelf' and ss.sku_id = $2 and ss.qty > 0 limit 1`, [baner.id, item.id])
  const { id } = await meera('store_damage_report', { p_sku: item.id, p_shelf: spot.code, p_qty: 1 })
  await manager('store_variance_decide', { p_variance: id, p_action: 'approve', p_person: meeraId, p_amount: 5000 })
  const [charge] = await meera('my_charges')
  assert.deepEqual([charge.amount, charge.status, charge.can_dispute, charge.item.pieces], [5000, 'charged', true, 1])
  assert.equal((await manager('my_charges')).length, 0)

  await fails(meera('my_charge_dispute', { p_charge: charge.id, p_note: ' ' }), 'NOTE_NEEDED')
  await fails(manager('my_charge_dispute', { p_charge: charge.id, p_note: 'x' }), 'CHARGE_NOT_FOUND')
  const [after] = await meera('my_charge_dispute', { p_charge: charge.id, p_note: 'It was torn when it arrived' })
  assert.deepEqual([after.status, after.dispute_note, after.can_dispute], ['disputed', 'It was torn when it arrived', false])
  await fails(meera('my_charge_dispute', { p_charge: charge.id, p_note: 'again' }), 'ALREADY_DISPUTED')
  const v = await manager('store_variance', { p_variance: id })
  assert.equal(v.events.at(-1).kind, 'disputed')
  assert.equal(v.charged.status, 'disputed')
})
