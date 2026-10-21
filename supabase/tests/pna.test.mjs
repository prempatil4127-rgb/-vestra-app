// Vestra Picker phase 3: PNA. Another shelf has it: go there. None has: those pieces are cancelled (line shrinks,
// reservation released, total drops, paid money refunded, customer told), a ticket asks where the stock went, and an
// approved ticket warns the store manager and assistant manager. Every piece gone cancels the whole order.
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
const managerId = await user('919000000002')
const manager = as(managerId)
const customerId = await user('919811100131')
const customer = as(customerId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400131', p_role: 'store_staff', p_name: 'Om' })
const omId = await user('919811400131')
const om = as(omId)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400132', p_role: 'assistant_store_manager', p_name: 'Ira' })
const iraId = await user('919811400132')
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3D' } })

// Items with stock on exactly one shelf, enough to order.
const singles = await sql(`select s.id, s.sku_code, s.price, min(l.code) as shelf from skus s
                           join shelf_stock ss on ss.sku_id = s.id join store_locations l on l.id = ss.location_id
                           join inventory v on v.sku_id = s.id and v.store_id = l.store_id
                           where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 3 and v.on_hand - v.reserved >= 3
                           group by s.id, s.sku_code, s.price
                           having count(*) filter (where ss.qty > 0) = 1 and
                                  (select count(*) from shelf_stock r join store_locations rl on rl.id = r.location_id
                                   where r.sku_id = s.id and rl.store_id = $1 and rl.kind = 'receiving' and r.qty > 0) = 0
                           order by s.sku_code limit 4`, [baner.id])
const [a, b, c, d] = singles
const order = async (items) => (await customer('place_order', { p_address: address.id, p_items: items,
                                                                p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const take = async (o) => {
  await sql(`update orders set picker_id = $1, picker_assigned_at = now() where id = $2`, [omId, o])
  return om('floor_start', { p_order: o })
}
const reserved = async (sku) => (await sql('select reserved from inventory where store_id = $1 and sku_id = $2', [baner.id, sku]))[0].reserved
const done = (o) => sql(`update orders set status = 'cancelled', picker_id = null where id = $1 and status not in ('cancelled', 'packed')`, [o])

test('setup: a picker online and items on one shelf each', async () => {
  assert.ok(d, 'four single-shelf items in the seed')
  await om('floor_shift', { p_action: 'online' })
})

test('another shelf has it: the shelf is flagged and the picker sent there', async () => {
  const [other] = await sql(`select code from store_locations where store_id = $1 and kind = 'shelf' and rack_id is null
                              and code <> $2 order by code limit 1`, [baner.id, a.shelf])
  await manager('store_move_stock', { p_sku: a.id, p_from: a.shelf, p_to: other.code, p_qty: 1 })
  const o = await order([{ sku_id: a.id, qty: 1 }, { sku_id: b.id, qty: 1 }])
  await take(o)
  const r = await om('floor_pna', { p_order: o, p_sku: a.id, p_shelf: a.shelf, p_missing: 1 })
  assert.deepEqual([r.result, r.shelf], ['moved', other.code])
  const [{ flagged }] = await sql(`select ss.flagged_at is not null as flagged from shelf_stock ss join store_locations l on l.id = ss.location_id
                                   where l.store_id = $1 and l.code = $2 and ss.sku_id = $3`, [baner.id, a.shelf, a.id])
  assert.equal(flagged, true)
  assert.equal(r.me.order.items.find((i) => i.sku_id === a.id).bin_code, other.code)
  assert.equal((await sql(`select count(*)::int as n from store_tickets where order_id = $1`, [o]))[0].n, 0, 'no loss, no ticket')
  await done(o)
})

test('no shelf has it: those pieces are cancelled, the rest still picks and packs', async () => {
  const o = await order([{ sku_id: c.id, qty: 2 }, { sku_id: d.id, qty: 1 }])
  const [{ total: before }] = await sql('select total from orders where id = $1', [o])
  const held = await reserved(c.id)
  await take(o)
  await fails(manager('floor_pna', { p_order: o, p_sku: c.id, p_shelf: c.shelf, p_missing: 1 }), 'NOT_YOUR_ORDER')
  await fails(om('floor_pna', { p_order: o, p_sku: c.id, p_shelf: c.shelf, p_missing: 3 }), 'BAD_QTY')
  const r = await om('floor_pna', { p_order: o, p_sku: c.id, p_shelf: c.shelf, p_missing: 1 })
  assert.equal(r.result, 'item_cancelled')
  assert.match(r.ticket, /^TKT-BAN01-\d{6}$/)
  const [line] = await sql('select qty from order_items where order_id = $1 and sku_id = $2', [o, c.id])
  assert.equal(line.qty, 1)
  assert.equal(await reserved(c.id), held - 1)
  const [{ total, status }] = await sql('select total, status from orders where id = $1', [o])
  assert.equal(Number(total), Number(before) - Number(c.price))
  assert.equal(status, 'picking')
  const [note] = await sql(`select kind from notifications where user_id = $1 order by created_at desc limit 1`, [customerId])
  assert.equal(note.kind, 'item_unavailable')
  const [t] = await sql(`select team, reason, source, qty, status, order_id from store_tickets where code = $1`, [r.ticket])
  assert.deepEqual(t, { team: 'store_ops', reason: 'missing', source: 'pna', qty: 1, status: 'open', order_id: o })
  const v = (await manager('store_variances', { p_source: 'missing_at_pick' })).variances
  assert.ok(v.some((x) => x.shelf === c.shelf), 'the flagged shelf raised a missing variance')

  const packed = await om('floor_pack', { p_order: o, p_scanned: [c.sku_code, d.sku_code] })
  assert.equal(packed.order_no.length > 0, true)
})

test('a paid order gets the missing pieces refunded', async () => {
  const o = await order([{ sku_id: d.id, qty: 1 }, { sku_id: b.id, qty: 1 }])
  const [{ total }] = await sql('select total from orders where id = $1', [o])
  await sql(`update orders set payment_status = 'paid' where id = $1`, [o])
  await sql(`insert into payments (order_id, amount, status, paid_at) values ($1, $2, 'captured', now())`, [o, total])
  await take(o)
  const r = await om('floor_pna', { p_order: o, p_sku: d.id, p_shelf: d.shelf, p_missing: 1 })
  assert.equal(r.result, 'item_cancelled')
  const [refund] = await sql(`select amount, reason from refunds where order_id = $1`, [o])
  assert.deepEqual([Number(refund.amount), refund.reason], [Number(d.price), 'Item not available'])
  await done(o)
})

test('every piece missing cancels the whole order', async () => {
  const [e] = await sql(`select s.id, s.sku_code, l.code as shelf from skus s join shelf_stock ss on ss.sku_id = s.id
                         join store_locations l on l.id = ss.location_id join inventory v on v.sku_id = s.id and v.store_id = l.store_id
                         where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 1 and ss.flagged_at is null and v.on_hand - v.reserved >= 1
                           and s.id <> all($2) order by s.sku_code limit 1`, [baner.id, [a.id, b.id, c.id, d.id]])
  // Make it the only place the item is, then lose it.
  await sql(`update shelf_stock set flagged_at = now() where sku_id = $1 and location_id <> (select id from store_locations where store_id = $2 and code = $3)`,
            [e.id, baner.id, e.shelf])
  const o = await order([{ sku_id: e.id, qty: 1 }])
  const held = await reserved(e.id)
  await take(o)
  const r = await om('floor_pna', { p_order: o, p_sku: e.id, p_shelf: e.shelf, p_missing: 1 })
  assert.equal(r.result, 'order_cancelled')
  const [{ status }] = await sql('select status from orders where id = $1', [o])
  assert.equal(status, 'cancelled')
  assert.equal(await reserved(e.id), held - 1)
  assert.equal(r.me.order, null)
})

test('an approved PNA ticket warns the store manager and assistant manager; a rejected one doesn\'t', async () => {
  const tickets = await sql(`select id from store_tickets where source = 'pna' order by created_at`)
  assert.ok(tickets.length >= 2)
  await admin('ops_store_ticket_decide', { p_ticket: tickets[1].id, p_approve: false, p_note: 'Found in the back room' })
  let t = await admin('ops_store_ticket_decide', { p_ticket: tickets[0].id, p_approve: true, p_note: 'No sign of it anywhere' })
  assert.equal(t.warnings.length, 2)
  const warned = (await sql('select staff_id from staff_warnings where ticket_id = $1', [tickets[0].id])).map((w) => w.staff_id).sort()
  assert.deepEqual(warned, [managerId, iraId].sort())
  assert.equal((await sql('select count(*)::int as n from staff_warnings where ticket_id = $1', [tickets[1].id]))[0].n, 0)
  t = await manager('store_ticket', { p_ticket: tickets[0].id })
  assert.equal(t.warnings.length, 2, 'the store sees its warnings')
  assert.equal(t.source, 'pna')
})
