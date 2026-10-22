// Vestra Picker phase 4: store work as floor tasks. Work waiting opens a task, finished work closes it whoever did
// it, a free person is offered the most urgent one, one person per task and one task per person, no auto-break on a
// task, and orders still come first.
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
const customer = as(await user('919811100141'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: 'store_staff', p_name: name })
  const id = await user('91' + phone)
  return [id, as(id)]
}
const [piaId, pia] = await person('9811400141', 'Pia')
const [, raj] = await person('9811400142', 'Raj')
const [item] = await sql(`select s.id, s.sku_code, p.brand_id from skus s join products p on p.id = s.product_id
                          join inventory v on v.sku_id = s.id and v.store_id = $1 where v.on_hand - v.reserved >= 3
                          order by s.sku_code limit 1`, [baner.id])
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '5E' } })
const order = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
let ship

test('waiting work becomes tasks; a free person is offered the most urgent', async () => {
  // Start from nothing waiting but today's counts: the seed's shipments are taken in.
  await sql(`update inbound_shipments set status = 'received', received_at = now() where store_id = $1 and status = 'notified'`, [baner.id])
  await pia('floor_shift', { p_action: 'online' })
  let me = await pia('floor_set_mode', { p_mode: 'shelf' })
  assert.equal(me.next_task.kind, 'count', 'shelf check is offered today\'s counts')
  ship = await admin('brand_create_shipment', { p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 3 }] })
  me = await pia('floor_set_mode', { p_mode: 'putaway' })
  assert.equal(me.next_task.kind, 'receiving', 'putaway mode is offered the shipment')
  assert.equal(me.next_task.ref_id, ship.shipment_id)
  assert.match(me.next_task.title, /^Shipment from /)
})

test('one person per task, one task per person, and no auto-break on a task', async () => {
  let me = await pia('floor_me')
  const task = me.next_task
  me = await pia('floor_task_start', { p_task: task.id })
  assert.deepEqual([me.task.id, me.task.status, me.next_task], [task.id, 'active', null])
  await raj('floor_shift', { p_action: 'online' })
  await raj('floor_set_mode', { p_mode: 'shelf' })
  await fails(raj('floor_task_start', { p_task: task.id }), 'TASK_TAKEN')
  const other = (await raj('floor_me')).next_task
  assert.notEqual(other.id, task.id, 'Raj is offered something else')
  await fails(pia('floor_task_start', { p_task: other.id }), 'ONE_TASK')
  me = await pia('floor_beat', { p_idle_s: 900 })
  assert.deepEqual([me.state, me.busy], ['online', true])
  me = await pia('floor_task_release', { p_task: task.id })
  assert.equal(me.task, null)
  assert.equal(me.next_task.id, task.id, 'handed back, it\'s on offer again')
})

test('finishing the work closes the task, whoever did it; received pieces become putaway', async () => {
  await pia('floor_task_start', { p_task: (await pia('floor_me')).next_task.id })
  await pia('store_receive_shipment', { p_shipment: ship.shipment_id, p_items: [{ sku_id: item.id, received: 3, damaged: 0 }] })
  let me = await pia('floor_me')
  assert.equal(me.task, null)
  const [{ status }] = await sql(`select status from floor_tasks where kind = 'receiving' and ref_id = $1`, [ship.shipment_id])
  assert.equal(status, 'done')
  assert.equal(me.next_task.kind, 'putaway')
  assert.equal(me.next_task.ref_id, item.id)
  me = await pia('floor_task_start', { p_task: me.next_task.id })
  const [stock] = await pia('store_stock', { p_query: item.sku_code })
  const bin = stock.putaway_to && stock.putaway_to !== 'NONE' ? stock.putaway_to : stock.pick_face
  await pia('store_putaway', { p_sku: item.id, p_shelf: bin, p_qty: 3 })
  me = await pia('floor_me')
  assert.equal(me.task, null, 'nothing left in Receiving: done')
})

test('orders come first: a free person gets it; someone on a task only when nobody else is free', async () => {
  const count = (await pia('floor_set_mode', { p_mode: 'shelf' })).next_task
  assert.equal(count.kind, 'count')
  await pia('floor_task_start', { p_task: count.id })
  const o1 = await order()
  let [{ picker_id }] = await sql('select picker_id from orders where id = $1', [o1])
  assert.notEqual(picker_id, piaId, 'Raj is free, so Raj gets it')
  await raj('floor_shift', { p_action: 'break' })
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1`, [o1])
  const o2 = await order()
  ;[{ picker_id }] = await sql('select picker_id from orders where id = $1', [o2])
  assert.equal(picker_id, piaId, 'nobody else free: Pia gets it on top of her count')
  const me = await pia('floor_me')
  assert.deepEqual([me.order.id, me.task.kind], [o2, 'count'], 'the count stays hers')
  await fails(pia('floor_task_start', { p_task: me.task.id }), 'ORDER_FIRST')
})

test('the picker poll rebuilds the count list at most every 10 minutes per store', async () => {
  const stamp = async () => (await sql('select count_list_at from stores where id = $1', [baner.id]))[0].count_list_at
  await pia('floor_me')
  const first = await stamp()
  assert.ok(first, 'the first poll builds it')
  await pia('floor_me')
  await raj('floor_me')
  assert.equal((await stamp()).getTime(), first.getTime(), 'polls within 10 minutes reuse it')
  await sql(`update stores set count_list_at = now() - interval '11 minutes' where id = $1`, [baner.id])
  await pia('floor_me')
  assert.ok((await stamp()).getTime() > first.getTime(), 'after 10 minutes the next poll rebuilds it')
})
