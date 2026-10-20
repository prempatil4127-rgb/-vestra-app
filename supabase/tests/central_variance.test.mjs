// Store variance phase 6: Vestra Console sees every store's variances, decides waiting ones, reverses approved counts
// and damage (stock goes back, charges are waived) and settles disputed charges.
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
const riderId = await user('919000000004')  // an invited rider at Baner
const rider = as(riderId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400081', p_role: 'store_staff', p_name: 'Kiran' })
const kiran = as(await user('919811400081'))
const [spot] = await sql(`select ss.sku_id, l.code as shelf, ss.location_id from shelf_stock ss join store_locations l on l.id = ss.location_id
                          where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 4 order by ss.qty desc limit 1`, [baner.id])
const onHand = async () => (await sql('select on_hand from inventory where store_id = $1 and sku_id = $2', [baner.id, spot.sku_id]))[0].on_hand
const here = async () => (await sql('select qty from shelf_stock where location_id = $1 and sku_id = $2', [spot.location_id, spot.sku_id]))[0].qty
const damage = async () => (await kiran('store_damage_report', { p_sku: spot.sku_id, p_shelf: spot.shelf, p_qty: 1 })).id
const balanced = async () => assert.deepEqual(await admin('ops_stock_mismatches', { p_store: baner.id }), [])

test('central sees every store\'s variances with stores to group by; stores can\'t', async () => {
  const id = await damage()
  await fails(manager('ops_variances', {}), 'NOT_ALLOWED')
  const all = await admin('ops_variances', { p_status: 'pending' })
  const v = all.variances.find((x) => x.id === id)
  assert.equal(v.store_id, baner.id)
  assert.ok(all.stores.some((s) => s.id === baner.id && s.code === 'PNQ-BAN-01'))
  assert.equal((await admin('ops_variances', { p_query: v.code })).variances.length, 1)
  assert.equal((await admin('ops_variance', { p_variance: id })).store.code, 'PNQ-BAN-01')
})

test('central approves damage with a rider charge; a dispute is waived and the rider is paid back', async () => {
  const id = await damage()
  const done = await admin('ops_variance_decide', { p_variance: id, p_action: 'approve', p_person: riderId, p_amount: 10000 })
  assert.deepEqual([done.status, done.source, done.charged.amount], ['approved', 'rider_damage', 10000])
  const [charge] = await rider('my_charges')
  await fails(admin('ops_charge_decide', { p_charge: charge.id, p_waive: false }), 'NOT_DISPUTED')
  await rider('my_charge_dispute', { p_charge: charge.id, p_note: 'Not me' })
  assert.equal((await admin('ops_variances', {})).charges[0].status, 'disputed', 'disputes come first')

  await admin('ops_charge_decide', { p_charge: charge.id, p_waive: true, p_note: 'CCTV shows it arrived torn' })
  const [net] = await sql(`select sum(amount)::int as n from rider_earnings where rider_id = $1 and note like $2`, [riderId, `Damage ${done.code}%`])
  assert.equal(net.n, 0)
  assert.equal((await rider('my_charges'))[0].status, 'waived')
  await fails(admin('ops_charge_decide', { p_charge: charge.id, p_waive: true }), 'CHARGE_SETTLED')
})

test('reversing approved damage puts the piece back and waives the charge', async () => {
  const id = await damage()
  const [stock, shelf] = [await onHand(), await here()]
  await manager('store_variance_decide', { p_variance: id, p_action: 'approve', p_person: riderId, p_amount: 5000 })
  assert.equal(await onHand(), stock - 1)
  await fails(admin('ops_variance_reverse', { p_variance: id, p_note: ' ' }), 'NOTE_NEEDED')
  const back = await admin('ops_variance_reverse', { p_variance: id, p_note: 'Piece was fine after steaming' })
  assert.equal(back.status, 'reversed')
  assert.deepEqual([await onHand(), await here()], [stock, shelf])
  assert.equal(back.charged.status, 'waived')
  assert.deepEqual(back.events.map((e) => e.kind), ['raised', 'approved', 'charged', 'reversed', 'waived'])
  await fails(admin('ops_variance_reverse', { p_variance: id, p_note: 'again' }), 'CANT_REVERSE')
  await balanced()
})

test('central declines a count waiting for approval and finds it by its CC ID', async () => {
  const [t] = (await kiran('store_counts')).to_count
  const counts = (await sql(`select sku_id, qty from shelf_stock where location_id = (select location_id from count_tasks where id = $1)
                             and qty > 0 order by qty desc`, [t.id])).map((c, i) => ({ ...c, qty: i === 0 ? c.qty - 1 : c.qty }))
  await kiran('store_count_start', { p_task: t.id })
  await kiran('store_count_submit', { p_task: t.id, p_counts: counts })
  await manager('store_count_start', { p_task: t.id })
  await manager('store_count_submit', { p_task: t.id, p_counts: counts })
  const [v] = (await admin('ops_variances', { p_query: t.code })).variances
  assert.equal(v.count_code, t.code)
  const out = await admin('ops_variance_decide', { p_variance: v.id, p_action: 'decline', p_note: 'Recount on Monday' })
  assert.equal(out.status, 'declined')
  await fails(admin('ops_variance_reverse', { p_variance: v.id, p_note: 'x' }), 'CANT_REVERSE')
  await balanced()
})
