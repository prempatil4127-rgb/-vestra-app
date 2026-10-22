// Floor modes and bin checks: work offered by mode, orders to picking mode first (never stuck), the shelf-check list
// with PNA, slow and excess bins, and the count result showing expected against counted.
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
const customer = as(await user('919811100174'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: 'store_staff', p_name: name })
  const id = await user('91' + phone)
  return [id, as(id)]
}
const [piaId, pia] = await person('9811400174', 'Pia Modes')
const [rajId, raj] = await person('9811400175', 'Raj Modes')
const [item] = await sql(`select s.id, s.sku_code, s.barcode, p.brand_id, v.bin_code from skus s join products p on p.id = s.product_id
                          join inventory v on v.sku_id = s.id and v.store_id = $1
                          where v.on_hand - v.reserved >= 4 and v.bin_code is not null order by s.sku_code limit 1`, [baner.id])
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '8H' } })
const order = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const holder = async (id) => (await sql('select picker_id from orders where id = $1', [id]))[0].picker_id

test('a mode is set while on shift, and each mode is offered its own work', async () => {
  await fails(pia('floor_set_mode', { p_mode: 'putaway' }), 'NOT_CLOCKED_IN')
  await sql(`update inbound_shipments set status = 'received', received_at = now() where store_id = $1 and status = 'notified'`, [baner.id])
  let me = await pia('floor_shift', { p_action: 'online' })
  assert.equal(me.mode, 'picking')
  assert.equal(me.next_task, null, 'picking mode waits for orders, not tasks')
  await fails(pia('floor_set_mode', { p_mode: 'napping' }), 'BAD_MODE')
  await admin('brand_create_shipment', { p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 2 }] })
  me = await pia('floor_set_mode', { p_mode: 'putaway' })
  assert.deepEqual([me.mode, me.next_task?.kind], ['putaway', 'receiving'])
  assert.ok(me.waiting.putaway >= 1)
  me = await pia('floor_set_mode', { p_mode: 'shelf' })
  assert.equal(me.next_task?.kind, 'count', 'shelf check is offered bins to count')
  me = await pia('floor_set_mode', { p_mode: 'inventory' })
  assert.equal(me.next_task, null)
})

test('orders go to picking mode first, and never wait when nobody is in it', async () => {
  await pia('floor_set_mode', { p_mode: 'shelf' })
  await raj('floor_shift', { p_action: 'online' })
  const first = await order()
  assert.equal(await holder(first), rajId, 'Raj is in picking mode')
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1`, [first])
  await raj('floor_shift', { p_action: 'break' })
  const second = await order()
  assert.equal(await holder(second), piaId, 'nobody in picking mode is free, so Pia in shelf mode gets it')
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1`, [second])
  await raj('floor_shift', { p_action: 'online' })
})

test('the shelf-check list names PNA, slow and excess bins, and any of them can be tapped', async () => {
  const shelves = await sql(`select l.id, l.code from store_locations l where l.store_id = $1 and l.kind = 'shelf'
                             and l.code <> $2 order by l.code limit 2`, [baner.id, item.bin_code])
  await sql(`update count_tasks set status = 'done' where store_id = $1`, [baner.id])
  await sql(`insert into count_tasks (store_id, location_id, reason) values ($1, $2, 'not_on_shelf')`, [baner.id, shelves[0].id])
  // Two late picks from the item's pick face make it a slow bin on the next list.
  for (let i = 0; i < 2; i++) {
    const o = await order()
    await sql(`update orders set status = 'packed', picker_id = null, pick_on_time = false, picked_at = now() where id = $1`, [o])
  }
  await sql('update stores set count_list_at = null where id = $1', [baner.id])
  const excess = await pia('floor_report_excess', { p_sku: item.id, p_shelf: shelves[1].code, p_qty: 2, p_note: 'behind the rail' })
  assert.equal(excess.already_listed, false)
  assert.equal((await pia('floor_report_excess', { p_sku: item.id, p_shelf: shelves[1].code, p_qty: 1 })).already_listed, true)

  const list = await pia('floor_shelf_list')
  const reasonOf = (code) => list.find((b) => b.shelf === code)?.reason
  assert.equal(reasonOf(shelves[0].code), 'not_on_shelf')
  assert.equal(reasonOf(item.bin_code), 'slow')
  assert.equal(reasonOf(shelves[1].code), 'excess')
  assert.match(list.find((b) => b.shelf === shelves[1].code).note, /2 extra .* behind the rail/)
  assert.deepEqual(list.slice(0, 1).map((b) => b.reason), ['not_on_shelf'], 'PNA bins first')

  const me = await pia('floor_task_start', { p_task: list.find((b) => b.shelf === shelves[1].code).task_id })
  assert.deepEqual([me.task.reason, me.task.detail], ['excess', 'Excess bin'])
})

test('a count shows expected against counted, and a recount goes to someone else', async () => {
  const task = (await pia('floor_me')).task
  await pia('store_count_start', { p_task: task.ref_id })
  const r = await pia('floor_count_submit', { p_task: task.ref_id, p_counts: [] })  // found nothing
  assert.equal(r.status, 'recount')
  assert.ok(r.lines.length >= 1 && r.lines.every((l) => l.counted === 0 && l.expected > 0), 'what the system expected is shown')
  assert.equal(r.me.task, null, 'the first counter is free again')
  assert.ok(!(await pia('floor_shelf_list')).some((b) => b.task_id === task.id), 'not offered your own recount')
  const theirs = (await raj('floor_shelf_list')).find((b) => b.task_id === task.id)
  assert.deepEqual([theirs.recount, theirs.taken_by], [true, null], 'someone else can take the recount')
})

test('a count on the floor shows what the shelf should hold', async () => {
  const [loc] = await sql(`select l.id, l.code from store_locations l join shelf_stock s on s.location_id = l.id
                           where l.store_id = $1 and l.kind = 'shelf' and s.qty > 0
                             and not exists (select 1 from count_tasks t where t.location_id = l.id and t.status <> 'done')
                           limit 1`, [baner.id])
  const [{ id }] = await sql(`insert into count_tasks (store_id, location_id, reason) values ($1, $2, 'scheduled') returning id`, [baner.id, loc.id])
  const r = await raj('floor_count_start', { p_task: id })
  const shelf = await sql('select sku_id, qty from shelf_stock where location_id = $1 and qty > 0', [loc.id])
  for (const s of shelf) assert.equal(r.items.find((i) => i.sku_id === s.sku_id).expected, s.qty)
  assert.ok(r.items.every((i) => i.barcode !== undefined))
})

test('stopping a mode goes idle, and putaway starts from a scan of what is on the box', async () => {
  assert.equal((await raj('floor_set_mode', { p_mode: 'idle' })).mode, 'idle')
  await raj('floor_set_mode', { p_mode: 'putaway' })
  await fails(raj('floor_putaway_scan', { p_code: 'NOT-A-BOX' }), 'NO_BOX')
  const me = await raj('floor_putaway_scan', { p_code: ` ${item.barcode} ` })
  assert.equal(me.task.kind, 'receiving', 'a piece in the shipment finds the shipment')
  assert.equal((await raj('floor_putaway_scan', { p_code: item.barcode })).task.id, me.task.id, 'scanning again keeps the same job')
})
