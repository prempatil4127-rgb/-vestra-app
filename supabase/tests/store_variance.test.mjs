// Store variance phase 5a: reporting damage on a shelf, the variance list and detail, and approving (stock leaves,
// optionally charging a picker or rider) or declining it.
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
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400051', p_role: 'store_staff', p_name: 'Asha' })
const ashaId = await user('919811400051')
const asha = as(ashaId)
await user('919000000004')  // an invited rider at Baner
const [rider] = await sql('select user_id from rider_profiles where home_store_id = $1 limit 1', [baner.id])
// An item with at least 4 pieces on one shelf.
const [spot] = await sql(`select ss.sku_id, l.code as shelf, ss.qty, s.price, b.commission_pct
                          from shelf_stock ss join store_locations l on l.id = ss.location_id join skus s on s.id = ss.sku_id
                          join products p on p.id = s.product_id join brands b on b.id = p.brand_id
                          where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 4 order by ss.qty desc, s.sku_code limit 1`, [baner.id])
const onHand = async () => (await sql('select on_hand from inventory where store_id = $1 and sku_id = $2', [baner.id, spot.sku_id]))[0].on_hand
const here = async () => (await sql(`select ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id
                                      where l.store_id = $1 and l.code = $2 and ss.sku_id = $3`, [baner.id, spot.shelf, spot.sku_id]))[0].qty
const report = (qty, note) => asha('store_damage_report', { p_sku: spot.sku_id, p_shelf: spot.shelf, p_qty: qty, p_note: note })
const balanced = async () => assert.deepEqual(await admin('ops_stock_mismatches', { p_store: baner.id }), [])

test('anyone at the store reports damage; it waits for a manager with its loss', async () => {
  await fails(report(spot.qty + 1), 'BAD_QTY')
  const { id, code } = await report(2, 'Torn while unpacking')
  assert.match(code, /^VAR-BAN01-\d{6}$/)
  await fails(asha('store_variances', {}), 'NOT_ALLOWED')

  const list = await manager('store_variances', { p_status: 'pending' })
  assert.ok(list.waiting >= 1)
  const row = list.variances.find((v) => v.id === id)
  assert.deepEqual([row.source, row.shelf, row.loss_pieces, Number(row.loss_value)], ['shelf_damage', spot.shelf, 2, 2 * Number(spot.price)])
  assert.equal((await manager('store_variances', { p_query: code })).variances.length, 1)

  const v = await manager('store_variance', { p_variance: id })
  assert.equal(v.lines[0].change, -2)
  assert.deepEqual(v.events.map((e) => [e.kind, e.note]), [['raised', 'Torn while unpacking']])
  assert.ok(v.people.some((p) => p.id === ashaId && p.kind === 'picker'))
  if (rider) assert.ok(v.people.some((p) => p.id === rider.user_id && p.kind === 'rider'))
  const cost = Math.round(Number(spot.price) * (1 - Number(spot.commission_pct) / 100))
  assert.equal(Number(v.default_charge), Math.min(Math.round(2 * Number(spot.price) * 0.5), 2 * cost))
})

test('approving takes the pieces out of stock and charges the rider in their earnings', async () => {
  assert.ok(rider, 'the seed has a rider at Baner')
  const { id } = await report(2)
  const [stock, shelf] = [await onHand(), await here()]
  const v = await manager('store_variance', { p_variance: id })
  await fails(manager('store_variance_decide', { p_variance: id, p_action: 'approve', p_person: rider.user_id,
                                                 p_amount: Number(v.loss_cost) + 1 }), 'BAD_AMOUNT')
  await fails(manager('store_variance_decide', { p_variance: id, p_action: 'approve', p_person: (await sql(
    `select id from profiles where role = 'customer' limit 1`))[0].id }), 'PERSON_NOT_FOUND')

  const done = await manager('store_variance_decide', { p_variance: id, p_action: 'approve', p_person: rider.user_id })
  assert.deepEqual([done.status, done.source], ['approved', 'rider_damage'])
  assert.deepEqual([await onHand(), await here()], [stock - 2, shelf - 2])
  assert.equal(done.charged.amount, Number(v.default_charge))
  const [earning] = await sql(`select amount, note from rider_earnings where rider_id = $1 and kind = 'penalty' order by created_at desc limit 1`,
                              [rider.user_id])
  assert.deepEqual([Number(earning.amount), earning.note], [-Number(v.default_charge), `Damage ${v.code}`])
  assert.deepEqual(done.events.map((e) => e.kind), ['raised', 'approved', 'charged'])
  const [m] = await sql(`select change, reason from inventory_movements where ref_id = $1`, [id])
  assert.deepEqual(m, { change: -2, reason: 'damage' })
  await fails(manager('store_variance_decide', { p_variance: id, p_action: 'decline', p_note: 'x' }), 'VARIANCE_CLOSED')
  await balanced()
})

test('a picker can be charged any amount up to cost, even nothing; declining keeps stock', async () => {
  const first = await report(1)
  const ok = await manager('store_variance_decide', { p_variance: first.id, p_action: 'approve', p_person: ashaId, p_amount: 0 })
  assert.deepEqual([ok.source, ok.charged.amount], ['picker_damage', 0])

  const second = await report(1)
  const stock = await onHand()
  await fails(manager('store_variance_decide', { p_variance: second.id, p_action: 'decline' }), 'NOTE_NEEDED')
  const no = await manager('store_variance_decide', { p_variance: second.id, p_action: 'decline', p_note: 'Only a loose thread' })
  assert.deepEqual([no.status, no.note], ['declined', 'Only a loose thread'])
  assert.equal(await onHand(), stock)
  assert.equal((await manager('store_variances', { p_source: 'damage', p_status: 'closed' })).variances.length, 3)
  await balanced()
})
