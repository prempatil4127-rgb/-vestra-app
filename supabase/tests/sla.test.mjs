// Order timeline and SLA alerts: every step is recorded, late steps alert once, and only ops and the store see them.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const kinds = async (order) => (await sql('select kind from order_events where order_id = $1 order by at, id', [order]))
  .map((e) => e.kind)
// Pretends a step started some seconds ago.
const backdate = (order, kind, secs) => sql(
  `update order_events set at = now() - make_interval(secs => $3) where order_id = $1 and kind = $2`, [order, kind, secs])

const adminId = await user('919000000001')
const managerId = await user('919000000002')
const admin = as(adminId)
const manager = as(managerId)
const staff = as(await user('919000000003'))
const hjwManager = as(await user('919000000007'))
const riderId = await user('919000000004')
const rider = as(riderId)
const customer = as(await user('919811100009'))

const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4A' } })
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id
                          where p.title = 'Liquid Eyeliner'`)
await rider('rider_set_online', { p_online: true, p_lat: 18.559, p_lng: 73.7868 })
const placed = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                               p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
const order = placed.order_id

test('placing an order starts its timeline, including the rider offer', async () => {
  assert.deepEqual(await kinds(order), ['placed', 'confirmed', 'rider_offered'])
  const [offer] = await sql(`select actor_id, data from order_events where order_id = $1 and kind = 'rider_offered'`, [order])
  assert.equal(offer.data.rider_id, riderId)
})

test('a declined offer is recorded and the order is offered again', async () => {
  await rider('rider_decline', { p_order: order })
  const [passed] = await sql(`select data from order_events where order_id = $1 and kind = 'rider_passed'`, [order])
  assert.deepEqual(passed.data, { rider_id: riderId, reason: 'declined' })
  await service('redispatch_all')
  assert.equal((await kinds(order)).filter((k) => k === 'rider_offered').length, 2)
})

test('late steps show live, alert once, and reach the right people', async () => {
  let live = await admin('ops_sla_live')
  assert.equal(live.breached, 0)
  assert.deepEqual(live.steps.filter((s) => s.order_id === order).map((s) => s.step).sort(), ['rider_accept', 'start_picking'])

  // Nobody started picking for 5 minutes, and no rider has accepted.
  await backdate(order, 'placed', 300)
  await backdate(order, 'confirmed', 300)
  await sql(`update orders set confirmed_at = now() - interval '5 minutes' where id = $1`, [order])
  live = await admin('ops_sla_live')
  assert.equal(live.breached, 2)
  assert.deepEqual(live.steps.slice(0, 2).map((s) => s.state), ['breached', 'breached'])

  assert.equal(await service('sla_check'), 2)
  assert.equal(await service('sla_check'), 0, 'each breach is recorded once')
  const breaches = await sql(`select data ->> 'step' as step from order_events
                              where order_id = $1 and kind = 'sla_breach' order by 1`, [order])
  assert.deepEqual(breaches.map((b) => b.step), ['rider_accept', 'start_picking'])

  const alerts = async (uid) => (await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'sla_breach'`,
                                           [uid]))[0].n
  assert.equal(await alerts(adminId), 2)
  assert.equal(await alerts(managerId), 2)
  assert.equal((await hjwManager('store_sla_live')).steps.length, 0, 'another store sees nothing')
  assert.equal((await staff('store_sla_live')).breached, 2)
})

test('the finished order has a full timeline and shows up in the SLA report', async () => {
  await service('redispatch_all')
  await rider('rider_accept', { p_order: order })
  await staff('store_start_picking', { p_order: order })
  await staff('store_mark_packed', { p_order: order, p_scanned: [item.barcode] })
  await rider('rider_pickup', { p_order: order, p_code: placed.order_no })
  await rider('rider_arrived', { p_order: order, p_lat: 18.562, p_lng: 73.79 })
  await rider('rider_finalize', { p_order: order, p_returned: [] })
  await rider('dev_pay_door', { p_order: order })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  assert.deepEqual(await rider('rider_complete', { p_order: order, p_otp: otp }), { ok: true })

  const timeline = await manager('order_timeline', { p_order: order })
  assert.deepEqual(timeline.map((e) => e.kind).filter((k) => !k.startsWith('rider_') && k !== 'sla_breach'),
    ['placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'delivered'])
  assert.equal(timeline.find((e) => e.kind === 'picking').actor_role, 'store_staff')
  assert.equal((await admin('ops_sla_live')).steps.filter((s) => s.order_id === order).length, 0, 'done orders leave the live view')

  const today = (await sql(`select (now() at time zone 'Asia/Kolkata')::date::text as d`))[0].d
  const report = await admin('ops_sla_report', { p_from: today, p_to: today })
  assert.equal(report.delivered, 1)
  assert.equal(report.breaches.start_picking, 1)
  const step = (name) => report.steps.find((s) => s.step === name)
  assert.ok(step('start_picking').p50_s >= 300)
  assert.equal(step('start_picking').within_budget_pct, 0)
  assert.equal(step('pack').within_budget_pct, 100)
  assert.equal(step('total').count, 1)
  assert.equal(step('payment'), undefined, 'pay-at-door orders have no payment wait')
})

test('customers and riders can\'t see timelines or run the checks', async () => {
  await assert.rejects(customer('order_timeline', { p_order: order }), (e) => e.message === 'ORDER_NOT_FOUND')
  await assert.rejects(rider('ops_sla_live'), (e) => e.message === 'NOT_ALLOWED')
  await assert.rejects(customer('sla_check'), (e) => e.status === 403)
  await assert.rejects(admin('ops_sla_report', { p_from: '2026-10-10', p_to: '2026-10-01' }), (e) => e.message === 'BAD_RANGE')
  const visible = await db.transaction(async (tx) => {
    const [{ id }] = (await tx.query(`select id from auth.users where phone = '919811100009'`)).rows
    await tx.query(`select set_config('request.jwt.claim.sub', $1, true)`, [id])
    await tx.exec('set local role authenticated')
    return (await tx.query('select count(*)::int as n from order_events')).rows[0].n
  })
  assert.equal(visible, 0, 'row level security hides events from customers')
})
