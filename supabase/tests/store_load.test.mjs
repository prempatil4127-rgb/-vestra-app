// Rider load factor: stores pause themselves when orders pile up per free rider, and reopen when riders free up.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => e.message === code)

const adminId = await user('919000000001')
const admin = as(adminId)
const managerId = await user('919000000002')
const sam = as(await user('919000000004'))
const imranId = await user('919000000008')
const imran = as(imranId)
await sql(`update rider_profiles set kyc_status = 'approved' where user_id = $1`, [imranId])
const customer = as(await user('919811100077'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9C' } })
// Open all day and act at once, whatever time the tests run.
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
await sql(`update app_config set value = '0' where key = 'load_hold_seconds'`)
await sql(`update app_config set value = 'true' where key = 'load_pause_no_riders'`)

const place = () => customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                              p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
const load = async () => (await admin('ops_store_load', { p_store: baner.id }))[0]

test('a store with no rider online pauses, and reopens when one comes online', async () => {
  await service('store_load_check')
  const l = await load()
  assert.equal(l.pause_reason, 'no_riders')
  assert.ok(l.paused_at)
  await fails(place(), 'STORE_CLOSED')
  assert.equal((await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'store_paused'`, [managerId]))[0].n, 1)

  await sam('rider_set_online', { p_online: true, p_lat: 18.5590, p_lng: 73.7868 })
  assert.deepEqual(await service('store_load_check'), { paused: 0, reopened: 1 })
  assert.equal((await load()).paused_at, null)
})

test('orders piling up on too few riders pause the store until riders free up', async () => {
  await place()
  let l = await load()
  assert.deepEqual([l.waiting, l.free_riders, Number(l.load_factor)], [1, 1, 1])
  await service('store_load_check')
  assert.equal((await load()).paused_at, null, '1.0 is under 1.5')

  await place()
  l = await load()
  assert.equal(Number(l.load_factor), 2)
  assert.deepEqual(await service('store_load_check'), { paused: 1, reopened: 0 })
  assert.equal((await load()).pause_reason, 'load')
  await fails(place(), 'STORE_CLOSED')

  // A second rider comes online: 2 orders for 2 riders is 1.0, under the 1.2 reopen line.
  await imran('rider_set_online', { p_online: true, p_lat: 18.5591, p_lng: 73.7869 })
  assert.deepEqual(await service('store_load_check'), { paused: 0, reopened: 1 })
  await place()
  const events = (await load()).recent.map((e) => e.kind)
  assert.deepEqual(events.slice(0, 2), ['reopened', 'paused'])
})

test('the load must stay high for the wait time before the store pauses', async () => {
  await sql(`update app_config set value = '120' where key = 'load_hold_seconds'`)
  const l = await load()
  assert.equal(Number(l.load_factor), 1.5, '3 orders, 2 free riders')
  assert.deepEqual(await service('store_load_check'), { paused: 0, reopened: 0 })
  assert.ok((await load()).high_s >= 0, 'the clock started')
  await sql(`update stores set load_high_since = now() - interval '3 minutes' where id = $1`, [baner.id])
  assert.deepEqual(await service('store_load_check'), { paused: 1, reopened: 0 })
})

test('ops can keep a store open and tune the thresholds', async () => {
  const off = await admin('ops_set_auto_pause', { p_store: baner.id, p_on: false })
  assert.equal(off.auto_pause, false)
  assert.equal(off.paused_at, null)
  await service('store_load_check')
  assert.equal((await load()).paused_at, null, 'stays open with auto pause off')
  await place()

  await fails(admin('ops_set_load_rules', { p_pause_above: 1.2, p_resume_below: 1.5, p_hold_seconds: 60 }), 'BAD_LOAD_RULES')
  assert.deepEqual(await admin('ops_set_load_rules', { p_pause_above: 2, p_resume_below: 1.2, p_hold_seconds: 60 }),
                   { pause_above: 2, resume_below: 1.2, hold_seconds: 60 })
  assert.equal(Number((await load()).pause_above), 2)
  await fails(customer('ops_store_load'), 'NOT_ALLOWED')
  await assert.rejects(customer('store_load_check'), (e) => e.status === 403)
})
