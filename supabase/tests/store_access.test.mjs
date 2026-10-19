// Store Console access: seats per role per store, adding / moving / removing people, the access log, and who gets in.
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
const rider = as(await user('919000000004'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
const seat = (access, role) => access.seats.find((s) => s.role === role)
const person = (access, phone) => access.people.find((p) => p.phone === phone)

let amitId
test('central sets 3 picker seats; a 4th picker is refused', async () => {
  const before = await admin('ops_store_access', { p_store: hjw.id })
  assert.deepEqual(seat(before, 'store_staff'), { role: 'store_staff', seats: 25, used: 0 }, 'default seats')
  assert.deepEqual(before.seats.map((s) => s.role), ['store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator'])

  await admin('ops_set_store_seats', { p_store: hjw.id, p_role: 'store_staff', p_seats: 3 })
  amitId = await user('919811200001') // signed up already: added straight away
  await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200001', p_role: 'store_staff', p_name: 'Amit' })
  await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200002', p_role: 'store_staff', p_name: 'Bina' })
  const full = await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200003', p_role: 'store_staff', p_name: 'Chetan' })
  assert.deepEqual(seat(full, 'store_staff'), { role: 'store_staff', seats: 3, used: 3 }, 'invites take a seat')
  assert.equal(person(full, '919811200001').status, 'active')
  assert.equal(person(full, '919811200002').status, 'invited')

  await fails(admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200004', p_role: 'store_staff' }), 'SEATS_FULL')
  await fails(admin('ops_set_store_seats', { p_store: hjw.id, p_role: 'store_staff', p_seats: 2 }), 'SEATS_IN_USE')
  await fails(admin('admin_set_role', { p_phone: '9811200004', p_role: 'store_staff', p_store_code: 'PNQ-HJW-01' }), 'SEATS_FULL')
})

test('an invited person gets their role on first sign-in', async () => {
  const binaId = await user('919811200002')
  const me = await as(binaId)('store_console_me')
  assert.equal(me.role, 'store_staff')
  assert.equal(me.store.code, 'PNQ-HJW-01')
  const access = await admin('ops_store_access', { p_store: hjw.id })
  assert.equal(person(access, '919811200002').status, 'active')
  assert.ok(person(access, '919811200002').last_active_at)
  assert.equal(seat(access, 'store_staff').used, 3, 'still 3, not counted twice')
})

test('one store manager seat by default (Hinjewadi already has one); new roles work like the old ones', async () => {
  await fails(admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200010', p_role: 'store_manager' }), 'SEATS_FULL')
  await admin('ops_set_store_seats', { p_store: hjw.id, p_role: 'store_manager', p_seats: 2 })
  await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200010', p_role: 'store_manager', p_name: 'Meera' })
  await fails(admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200011', p_role: 'store_manager' }), 'SEATS_FULL')
  const asstId = await user('919811200012')
  await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200012', p_role: 'assistant_store_manager', p_name: 'Asha' })
  const fleetId = await user('919811200013')
  await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200013', p_role: 'fleet_coordinator', p_name: 'Farhan' })
  assert.equal((await as(asstId)('store_console_me')).role, 'assistant_store_manager')
  assert.equal((await as(fleetId)('store_console_me')).role, 'fleet_coordinator')
  const [{ store }] = await sql(`select set_config('request.jwt.claim.sub', $1, false), my_store_id() as store`, [asstId])
  assert.equal(store, hjw.id, 'new roles see their own store')
  await sql(`select set_config('request.jwt.claim.sub', '', false)`)
})

test('moving a person ends their access at the old store, and both stores log it', async () => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811200001', p_role: 'store_staff' })
  assert.equal((await as(amitId)('store_console_me')).store.code, 'PNQ-BAN-01')
  assert.ok(!person(await admin('ops_store_access', { p_store: hjw.id }), '919811200001'))
  const oldLog = (await admin('ops_store_access', { p_store: hjw.id })).log
  assert.equal(oldLog[0].action, 'moved_out')
  assert.equal(oldLog[0].detail.to, 'PNQ-BAN-01')
  assert.equal(oldLog[0].by, 'Ananya Deshpande')
  assert.equal((await admin('ops_store_access', { p_store: baner.id })).log[0].action, 'moved_in')
})

test('removing a person signs them out of Store Console; invites can be removed too', async () => {
  const access = await admin('ops_store_remove_person', { p_store: baner.id, p_phone: '919811200001' })
  assert.ok(!person(access, '919811200001'))
  assert.equal(access.log[0].action, 'removed')
  await fails(as(amitId)('store_console_me'), 'NOT_ALLOWED')
  await fails(as(amitId)('store_queue'), 'NOT_ALLOWED')

  const left = await admin('ops_store_remove_person', { p_store: hjw.id, p_phone: '9811200003' })
  assert.ok(!person(left, '919811200003'))
  assert.equal(seat(left, 'store_staff').used, 1)
  await fails(admin('ops_store_remove_person', { p_store: hjw.id, p_phone: '9811200003' }), 'NOT_IN_STORE')
})

test('a store manager can\'t touch another store, riders and brand users can\'t be made store staff, phones are checked', async () => {
  await fails(manager('ops_store_access', { p_store: hjw.id }), 'STORE_NOT_FOUND')
  await fails(manager('ops_store_add_person', { p_store: hjw.id, p_phone: '9811200020', p_role: 'store_staff' }), 'STORE_NOT_FOUND')
  await fails(admin('ops_store_add_person', { p_store: baner.id, p_phone: '9000000004', p_role: 'store_staff' }), 'PERSON_HAS_ROLE')
  await fails(admin('ops_store_add_person', { p_store: baner.id, p_phone: '12345', p_role: 'store_staff' }), 'BAD_PHONE')
  await fails(admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811200021', p_role: 'rider' }), 'BAD_ROLE')
  await fails(rider('store_console_me'), 'NOT_ALLOWED')
  const seatsLog = (await admin('ops_store_access', { p_store: hjw.id })).log.find((l) => l.action === 'seats' && l.role === 'store_staff')
  assert.deepEqual(seatsLog.detail, { from: 25, to: 3 })
})

test('the existing store manager still works as before', async () => {
  const me = await manager('store_console_me')
  assert.equal(me.role, 'store_manager')
  assert.ok(Array.isArray(await manager('store_queue')))
})
