// Store Console phase 1: pickers clock in, orders are given to them fairly, they pick and pack, managers move orders.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
// This file covers the hand-out rules with room for 2 orders each; Vestra Picker runs with 1 (see order_push.test.mjs).
await sql(`update app_config set value = '2' where key = 'picker_max_orders'`)
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const managerId = await user('919000000002')
const manager = as(managerId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const customer = as(await user('919811100090'))
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '1A' } })
const place = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const picker = async (phone, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: 'store_staff', p_name: name })
  const id = await user('91' + phone)
  return [id, as(id)]
}
const pickerOf = async (order) => (await sql('select picker_id from orders where id = $1', [order]))[0].picker_id
const mine = async (who) => (await who('picker_jobs')).orders.map((o) => o.id)

const [anuId, anu] = await picker('9811400001', 'Anu')
const [bilalId, bilal] = await picker('9811400002', 'Bilal')
const orders = []

test('with nobody clocked in, a new order waits in the queue', async () => {
  orders.push(await place())
  assert.equal(await pickerOf(orders[0]), null)
  assert.equal((await anu('picker_jobs')).shift, null)
})

test('clocking in picks up the waiting order', async () => {
  const jobs = await anu('picker_clock', { p_action: 'in' })
  assert.ok(jobs.shift.started_at)
  assert.deepEqual(jobs.orders.map((o) => o.id), [orders[0]])
  assert.equal(jobs.orders[0].items[0].barcode, item.barcode)
  const t = await admin('order_timeline', { p_order: orders[0] })
  assert.equal(t.at(-1).kind, 'picker_assigned')
  assert.equal(t.at(-1).data.name, 'Anu')
})

test('orders go to the picker with the fewest open, then who waited longest, up to 2 each', async () => {
  await bilal('picker_clock', { p_action: 'in' })
  orders.push(await place())
  assert.equal(await pickerOf(orders[1]), bilalId, 'Bilal had none')
  orders.push(await place())
  assert.equal(await pickerOf(orders[2]), anuId, 'tie: Anu got her last order longer ago')
  orders.push(await place())
  assert.equal(await pickerOf(orders[3]), bilalId)
  orders.push(await place())
  assert.equal(await pickerOf(orders[4]), null, 'both have 2: it waits')
})

test('a picker can only start and pack their own orders; packing frees room for the next', async () => {
  await fails(anu('picker_start', { p_order: orders[1] }), 'NOT_YOUR_ORDER')
  await anu('picker_start', { p_order: orders[0] })
  await fails(anu('picker_pack', { p_order: orders[0], p_scanned: ['WRONG'] }), 'SCAN_MISMATCH')
  const packed = await anu('picker_pack', { p_order: orders[0], p_scanned: [item.barcode] })
  assert.ok(packed.order_no.startsWith('VT-'))
  const [o] = await sql('select status, packed_by from orders where id = $1', [orders[0]])
  assert.equal(o.status, 'packed')
  assert.equal(o.packed_by, anuId)
  assert.equal(await pickerOf(orders[4]), anuId, 'the waiting order went to Anu')
  assert.equal(packed.jobs.today.packed, 1)
})

test('a break hands back orders not started; an order being picked must be finished first', async () => {
  await bilal('picker_start', { p_order: orders[1] })
  await fails(bilal('picker_clock', { p_action: 'break' }), 'PICKING_IN_PROGRESS')
  await anu('picker_clock', { p_action: 'break' })
  assert.deepEqual(await mine(anu), [])
  assert.equal(await pickerOf(orders[2]), null, 'Bilal is full, so it waits')
  const back = await anu('picker_clock', { p_action: 'back' })
  assert.equal(back.shift.on_break, false)
  assert.equal(back.orders.length, 2, 'back from break, orders come back')
})

test('a picker whose app went quiet loses orders they haven\'t started', async () => {
  await sql(`update profiles set last_active_at = now() - interval '5 minutes' where id = $1`, [anuId])
  await service('picker_check')
  assert.equal(await pickerOf(orders[2]), null)
  assert.equal(await pickerOf(orders[4]), null)
  await anu('picker_jobs') // the app opens again
  assert.deepEqual((await mine(anu)).sort(), [orders[2], orders[4]].sort())
})

test('managers see the board and move orders; pickers can\'t', async () => {
  const board = await manager('store_board')
  assert.deepEqual(board.pickers.map((p) => [p.name, p.state]).filter(([n]) => ['Anu', 'Bilal'].includes(n)).sort(),
                   [['Anu', 'online'], ['Bilal', 'online']])
  const row = board.orders.find((o) => o.id === orders[1])
  assert.equal(row.picker.name, 'Bilal')
  assert.equal(row.status, 'picking')

  await fails(anu('store_move_order', { p_order: orders[2], p_picker: bilalId }), 'NOT_ALLOWED')
  await manager('store_move_order', { p_order: orders[2], p_picker: bilalId }) // past the 2-order cap: a manager's call
  assert.equal(await pickerOf(orders[2]), bilalId)
  const t = await admin('order_timeline', { p_order: orders[2] })
  assert.equal(t.at(-1).kind, 'picker_assigned')
  assert.equal(t.at(-1).actor_role, 'store_manager')
  await fails(manager('store_move_order', { p_order: orders[2], p_picker: bilalId }), 'SAME_PICKER')
  await fails(manager('store_move_order', { p_order: orders[2], p_picker: managerId }), 'PICKER_NOT_CLOCKED_IN')
})

test('a manager can clock out a picker who forgot; their orders go back to the queue', async () => {
  await fails(manager('store_clock_out_picker', { p_picker: bilalId }), 'PICKING_IN_PROGRESS')
  await anu('picker_clock', { p_action: 'in' }) // already in: nothing changes
  const board = await manager('store_clock_out_picker', { p_picker: anuId })
  assert.equal(board.pickers.find((p) => p.name === 'Anu').state, 'off')
  assert.equal(await pickerOf(orders[4]), null)
  const [shift] = await sql('select ended_by from picker_shifts where picker_id = $1 order by started_at desc limit 1', [anuId])
  assert.equal(shift.ended_by, managerId)
})

test('a picker can\'t clock out mid-pick, and only store roles get the picker screen', async () => {
  await fails(bilal('picker_clock', { p_action: 'out' }), 'PICKING_IN_PROGRESS')
  await fails(customer('picker_jobs'), 'NOT_ALLOWED')
  await fails(bilal('picker_clock', { p_action: 'nap' }), 'BAD_ACTION')
  await fails(bilal('store_clock_out_picker', { p_picker: anuId }), 'NOT_ALLOWED')
})
