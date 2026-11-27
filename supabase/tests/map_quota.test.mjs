// Mapbox daily caps (migration 185): map_quota_take counts calls until today's cap and then says no; a new day starts
// again; ops see the last 7 days and set the caps.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const me = as(await user('919811196001'))
const take = (kind) => me('map_quota_take', { p_kind: kind })
const rider = as(await user('919000000004'))

test('only ops set the caps, to whole numbers from 0', async () => {
  await fails(me('ops_set_config', { p_key: 'mapbox_daily_directions', p_value: 3 }), 'NOT_ALLOWED')
  await fails(admin('ops_set_config', { p_key: 'mapbox_daily_directions', p_value: -1 }), 'BAD_SETTING')
  await fails(admin('ops_set_config', { p_key: 'mapbox_daily_isochrone', p_value: 2.5 }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'mapbox_daily_directions', p_value: 3 })
  await admin('ops_set_config', { p_key: 'mapbox_daily_isochrone', p_value: 0 })
})

test('calls are counted until the cap, then refused; a cap of 0 refuses all', async () => {
  await fails(take('geocode'), 'BAD_KIND')
  await assert.rejects(rpc(db, { role: 'anon' }, 'map_quota_take', { p_kind: 'directions' }), (e) => e.status === 403,
                       'signed-in users only')
  assert.deepEqual([await take('directions'), await take('directions'), await take('directions')], [true, true, true])
  assert.equal(await take('directions'), false)
  assert.equal(await take('directions'), false)
  assert.equal(await take('isochrone'), false, 'cap 0')
  assert.equal(await rider('map_quota_take', { p_kind: 'directions' }), false, 'riders may ask too (and are capped)')
  const u = await admin('ops_map_usage')
  assert.equal(u.length, 7)
  assert.match(u[0].day, /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/)
  assert.ok(u[0].day > u[1].day, 'newest first')
  assert.deepEqual([u[0].directions, u[0].isochrone], [3, 0], 'today first; refused calls are not counted')
})

test('a new day starts the count again', async () => {
  await sql(`update map_usage set day = day - 1`)  // as if today's calls were yesterday's
  assert.equal(await take('directions'), true)
  const u = await admin('ops_map_usage')
  assert.deepEqual([u[0].directions, u[1].directions], [1, 3])
  await fails(me('ops_map_usage'), 'NOT_ALLOWED')
})

test('one person can use at most mapbox_user_daily_directions a day; others still get theirs', async () => {
  await sql(`delete from map_usage`)
  await sql(`delete from map_usage_user`)
  await fails(admin('ops_set_config', { p_key: 'mapbox_user_daily_directions', p_value: -5 }), 'BAD_SETTING')
  await admin('ops_set_config', { p_key: 'mapbox_daily_directions', p_value: 5 })
  await admin('ops_set_config', { p_key: 'mapbox_user_daily_directions', p_value: 2 })
  const other = as(await user('919811196002'))
  const third = as(await user('919811196003'))
  assert.deepEqual([await take('directions'), await take('directions'), await take('directions')], [true, true, false])
  assert.deepEqual([await other('map_quota_take', { p_kind: 'directions' }),
                    await other('map_quota_take', { p_kind: 'directions' })], [true, true], 'another person still has theirs')
  assert.equal(await third('map_quota_take', { p_kind: 'directions' }), true)
  assert.equal(await third('map_quota_take', { p_kind: 'directions' }), false, 'the day is full: 5 overall')
  const [{ calls }] = await sql(`select calls from map_usage_user u join profiles p on p.id = u.user_id
                                 where p.phone like '%9811196003'`)
  assert.equal(calls, 1, 'a call refused overall is not counted against the person')
  assert.equal((await admin('ops_map_usage'))[0].directions, 5)
})
