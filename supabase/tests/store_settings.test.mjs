// Store Console phase 5: store settings (hours, manual pause, auto-pause), the team within the seats, and reports.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const otherManager = as(await user('919000000007'))  // Hinjewadi
await user('919000000004')  // Sameer, Baner's rider
const [baner, hinjewadi] = await sql(`select id from stores where code in ('PNQ-BAN-01', 'PNQ-HJW-01') order by code`)
const person = async (phone, role, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: role, p_name: name })
  return as(await user('91' + phone))
}
const priya = await person('9811400051', 'assistant_store_manager', 'Priya')
const fleet = await person('9811400052', 'fleet_coordinator', 'Faisal')
const store = async (who = manager) => (await who('ops_store_load'))[0]

test('central sets hours; the store\'s managers only look', async () => {
  const s = await admin('ops_set_store_hours', { p_store: baner.id, p_opens: '07:30', p_closes: '23:45' })
  assert.deepEqual([s.opens_at, s.closes_at], ['07:30', '23:45'])
  assert.equal((await store()).opens_at, '07:30', 'the store manager sees the settings')
  assert.equal((await store(priya)).opens_at, '07:30', 'so do assistant managers')
  await fails(admin('ops_set_store_hours', { p_store: baner.id, p_opens: '23:00', p_closes: '08:00' }), 'BAD_HOURS')
  await fails(admin('ops_set_store_hours', { p_store: baner.id, p_opens: 'soon', p_closes: '08:00' }), 'BAD_HOURS')
  await fails(manager('ops_set_store_hours', { p_store: baner.id, p_opens: '08:00', p_closes: '23:00' }), 'NOT_ALLOWED')
  assert.equal((await manager('ops_store_load', { p_store: hinjewadi.id }))[0].code, 'PNQ-BAN-01', 'own store only')
})

test('central pauses a store by hand; it stays paused through the auto-pause job until central resumes', async () => {
  await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59' where id = $1`, [baner.id])
  await fails(manager('ops_pause_store', { p_store: baner.id, p_on: true, p_note: 'Power cut' }), 'NOT_ALLOWED')
  await fails(manager('ops_set_auto_pause', { p_store: baner.id, p_on: false }), 'NOT_ALLOWED')
  await fails(admin('ops_pause_store', { p_store: baner.id, p_on: true }), 'REASON_REQUIRED')
  let s = await admin('ops_pause_store', { p_store: baner.id, p_on: true, p_note: 'Power cut in the store' })
  assert.equal(s.pause_reason, 'manual')
  assert.equal(s.pause_note, 'Power cut in the store')
  const [note] = await sql(`select n.title, n.body from notifications n join profiles p on p.id = n.user_id
                            where p.phone = '919000000002' and n.kind = 'store_paused' order by n.created_at desc limit 1`)
  assert.deepEqual(note, { title: 'PNQ-BAN-01 paused by Vestra', body: 'Power cut in the store' })
  await service('store_load_check')
  assert.equal((await store()).pause_reason, 'manual', 'the load job leaves it alone')
  await admin('ops_set_auto_pause', { p_store: baner.id, p_on: false })
  assert.equal((await store()).pause_reason, 'manual', 'turning auto-pause off doesn\'t reopen it')
  s = await admin('ops_pause_store', { p_store: baner.id, p_on: false })
  assert.equal(s.paused_at, null)
  await admin('ops_set_auto_pause', { p_store: baner.id, p_on: true })
})

test('the manager runs the team within the seats; Vestra keeps the store manager seat', async () => {
  const team = await manager('ops_store_access', { p_store: baner.id })
  assert.ok(team.people.some((p) => p.name === 'Priya'))
  await fails(manager('ops_store_access', { p_store: hinjewadi.id }), 'STORE_NOT_FOUND')
  await fails(priya('ops_store_access', { p_store: baner.id }), 'NOT_ALLOWED')
  await manager('ops_store_add_person', { p_store: baner.id, p_phone: '9811400053', p_role: 'store_staff', p_name: 'Neha' })
  await fails(manager('ops_store_add_person', { p_store: baner.id, p_phone: '9811400054', p_role: 'store_manager' }), 'NOT_ALLOWED')
  await fails(manager('ops_store_remove_person', { p_store: baner.id, p_phone: '9000000002' }), 'NOT_ALLOWED')
  const after = await manager('ops_store_remove_person', { p_store: baner.id, p_phone: '9811400053' })
  assert.ok(!after.people.some((p) => p.name === 'Neha'))
  assert.equal(after.log[0].action, 'removed')
})

test('reports: the whole store for managers, the riders part for fleet coordinators', async () => {
  const today = new Date().toISOString().slice(0, 10)
  const r = await priya('store_report', { p_from: today, p_to: today })
  for (const k of ['summary', 'days', 'sla', 'pickers', 'stock', 'riders']) assert.ok(k in r, k)
  assert.ok(r.riders.some((x) => x.name === 'Sameer Shaikh'))
  const f = await fleet('store_report', { p_from: today, p_to: today })
  assert.deepEqual(Object.keys(f).sort(), ['from', 'riders', 'to'])
  await fails(manager('store_report', { p_from: today, p_to: '2025-01-01' }), 'BAD_RANGE')
  await fails(as(await user('919811100094'))('store_report', { p_from: today, p_to: today }), 'NOT_ALLOWED')
  const sla = await manager('ops_sla_report', { p_from: today, p_to: today, p_store: hinjewadi.id })
  assert.equal(typeof sla.orders, 'number')
})
