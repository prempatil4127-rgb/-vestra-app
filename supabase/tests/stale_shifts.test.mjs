// Shifts left open overnight end by themselves at their last heartbeat, unless the person is holding an order or task.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: 'store_staff', p_name: name })
  const id = await user('91' + phone)
  return [id, as(id)]
}
const [nehaId, neha] = await person('9811400170', 'Neha Night')
const [omarId, omar] = await person('9811400171', 'Omar Night')
// Both started yesterday; Neha's app last beat yesterday evening.
const yesterday = (id) => sql(`update picker_shifts set started_at = now() - interval '1 day',
                                 last_beat = now() - interval '20 hours' where picker_id = $1 and ended_at is null`, [id])

test('a shift left open overnight ends at its last heartbeat; one holding a task stays open', async () => {
  await neha('floor_shift', { p_action: 'online' })
  await neha('floor_shift', { p_action: 'break' })
  await omar('floor_shift', { p_action: 'online' })
  await omar('floor_set_mode', { p_mode: 'shelf' })
  await omar('floor_task_start', { p_task: (await omar('floor_me')).next_task.id })
  await yesterday(nehaId)
  await yesterday(omarId)

  const me = await neha('floor_me')
  assert.equal(me.state, 'off', 'a new day starts with Start your shift')
  const [shift] = await sql(`select ended_at = last_beat as at_last_beat, break_since from picker_shifts where picker_id = $1`, [nehaId])
  assert.deepEqual([shift.at_last_beat, shift.break_since], [true, null])
  const [{ kind }] = await sql(`select kind from shift_events where picker_id = $1 order by id desc limit 1`, [nehaId])
  assert.equal(kind, 'auto_sign_out')

  await manager('store_board')
  const [{ open }] = await sql(`select count(*)::int as open from picker_shifts where picker_id = $1 and ended_at is null`, [omarId])
  assert.equal(open, 1, 'still on a task: left alone')
  assert.equal((await omar('floor_me')).state, 'online')
})

test('signing in again starts a fresh shift', async () => {
  const me = await neha('floor_shift', { p_action: 'online' })
  assert.equal(me.state, 'online')
  const [{ n }] = await sql(`select count(*)::int as n from picker_shifts where picker_id = $1`, [nehaId])
  assert.equal(n, 2)
})
