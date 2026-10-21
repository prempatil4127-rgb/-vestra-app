// Vestra Picker phase 5: cash collection. A rider back at the store with cash (within back_at_store_m) opens a cash
// task, offered first to a free person on the floor, who counts it blind. Short counts leave the rest with the rider
// and tell the managers; a deposit made another way closes the task.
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

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const NEAR = { p_lat: 18.5602, p_lng: 73.7868 } // about 133 m north
const FAR = { p_lat: 18.5605, p_lng: 73.7868 } // about 167 m north
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const managerId = await user('919000000002')
const manager = as(managerId)
const staff = as(await user('919000000003'))
const riderId = await user('919000000004')
const rider = as(riderId)
const customer = as(await user('919811100167'))
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '6F' } })
const held = async () => (await rider('rider_cash_summary')).held
const notes = async (uid) => (await sql(`select body from notifications where user_id = $1 and kind = 'cash_short'`, [uid])).map((n) => n.body)

let bill
test('a rider back at the store with cash opens a cash task, offered before anything else', async () => {
  assert.equal((await sql(`select value from app_config where key = 'back_at_store_m'`))[0].value, 150)
  await rider('rider_set_online', { p_online: true, ...STORE })
  const order = (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }], p_mode: 'rider',
                                                 p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  const [{ order_no }] = await sql('select order_no from orders where id = $1', [order])
  await rider('rider_accept', { p_order: order })
  await staff('store_start_picking', { p_order: order })
  await staff('store_mark_packed', { p_order: order, p_scanned: [item.barcode] })
  await rider('rider_pickup', { p_order: order, p_code: order_no })
  await rider('rider_arrived', { p_order: order, ...DROP })
  await rider('rider_finalize', { p_order: order, p_returned: [] })
  await rider('rider_take_cash', { p_order: order })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  await rider('rider_complete', { p_order: order, p_otp: otp })
  bill = await held()
  assert.ok(bill > 0)

  await staff('floor_shift', { p_action: 'online' })
  await fails(rider('rider_back_at_store', FAR), 'NOT_AT_STORE')
  assert.equal((await rider('rider_cash_summary')).at_store, false)
  await rider('rider_back_at_store', NEAR)
  assert.equal((await rider('rider_cash_summary')).at_store, true)
  const next = (await staff('floor_me')).next_task
  assert.equal(next.kind, 'cash', 'cash comes before today\'s counts')
  assert.equal(next.ref_id, riderId)
  assert.match(next.title, /^Collect cash from /)
  assert.ok(!JSON.stringify(next).includes(String(bill)), 'the amount isn\'t shown: the count is blind')
})

test('the picker counts it blind; a short count leaves the rest with the rider and tells the managers', async () => {
  const task = (await staff('floor_me')).next_task
  await fails(staff('floor_cash_collect', { p_task: task.id, p_amount: bill }), 'TASK_GONE')
  await staff('floor_task_start', { p_task: task.id })
  await fails(staff('floor_cash_collect', { p_task: task.id, p_amount: bill + 100 }), 'TOO_MUCH')
  await fails(staff('floor_cash_collect', { p_task: task.id, p_amount: 0 }), 'BAD_AMOUNT')
  const r = await staff('floor_cash_collect', { p_task: task.id, p_amount: bill - 1000 })
  assert.deepEqual([r.collected, r.short, r.me.task], [bill - 1000, 1000, null])
  assert.equal(await held(), 1000)
  const [{ kind, store_id }] = await sql(`select kind, store_id from rider_cash where rider_id = $1 order by created_at desc limit 1`, [riderId])
  assert.equal(kind, 'deposit_store')
  assert.ok(store_id)
  assert.match((await notes(managerId))[0], /still with them/)
  assert.match((await notes(riderId))[0], /Settle the Rs 10 left/)
  assert.equal((await rider('rider_cash_summary')).at_store, false)
})

test('a rider already at the store can call the floor again; a counter deposit closes the task', async () => {
  await rider('rider_back_at_store', STORE)
  const task = (await staff('floor_me')).next_task
  assert.equal(task.kind, 'cash')
  await manager('store_take_cash', { p_rider: riderId, p_amount: 1000 })
  assert.equal(await held(), 0)
  assert.notEqual((await staff('floor_me')).next_task?.kind, 'cash')
  const [{ status }] = await sql('select status from floor_tasks where id = $1', [task.id])
  assert.equal(status, 'done')
  await rider('rider_back_at_store', STORE)
  assert.equal((await sql(`select count(*)::int as n from floor_tasks where kind = 'cash' and status <> 'done'`))[0].n, 0,
               'no cash, nothing to collect')
})
