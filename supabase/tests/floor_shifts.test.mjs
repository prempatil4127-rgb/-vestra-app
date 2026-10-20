// Vestra Picker phase 1: going online, the heartbeat filling online and break time, auto-break after 5 idle minutes
// (never mid-pick), signing out, and full / half / absent days.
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
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400101', p_role: 'store_staff', p_name: 'Kavya' })
const kavyaId = await user('919811400101')
const kavya = as(kavyaId)
const customer = as(await user('919811100101'))
// Pretend s seconds passed since the last beat.
const later = (s) => sql(`update picker_shifts set last_beat = last_beat - make_interval(secs => $1) where picker_id = $2 and ended_at is null`, [s, kavyaId])
const events = async () => (await sql('select kind from shift_events where picker_id = $1 order by id', [kavyaId])).map((e) => e.kind)

test('off until they go online; only store staff can use it', async () => {
  const me = await kavya('floor_me')
  assert.deepEqual([me.state, me.shift, me.today.online_s, me.rules.full_s, me.rules.half_s, me.rules.auto_break_s],
                   ['off', null, 0, 32400, 16200, 300])
  assert.match(me.staff_code, /^EMP-BAN01-\d{3}$/)
  await fails(customer('floor_me'), 'NOT_ALLOWED')
  await fails(kavya('floor_shift', { p_action: 'break' }), 'NOT_CLOCKED_IN')
  await fails(kavya('floor_shift', { p_action: 'nap' }), 'BAD_ACTION')
})

test('beats fill online time while online and break time on a break; long gaps count for nothing', async () => {
  let me = await kavya('floor_shift', { p_action: 'online' })
  assert.equal(me.state, 'online')
  await later(30)
  me = await kavya('floor_beat', { p_idle_s: 10 })
  const near = (got, want) => assert.ok(got >= want && got <= want + 1, `${got} should be about ${want}`)
  near(me.shift.online_s, 30)
  near(me.today.online_s, 30)
  const online = me.today.online_s

  await later(600)  // the app was closed for 10 minutes
  me = await kavya('floor_beat', { p_idle_s: 0 })
  assert.equal(me.today.online_s, online, 'a gap over 3 minutes adds nothing')

  me = await kavya('floor_shift', { p_action: 'break' })
  assert.equal(me.state, 'break')
  await later(40)
  me = await kavya('floor_beat', { p_idle_s: 0 })
  assert.equal(me.today.online_s, online)
  near(me.today.break_s, 40)
  me = await kavya('floor_shift', { p_action: 'online' })
  assert.equal(me.state, 'online')
  assert.deepEqual(await events(), ['online', 'break', 'back'])
})

test('five idle minutes with nothing in progress means a break; never while picking', async () => {
  let me = await kavya('floor_beat', { p_idle_s: 299 })
  assert.equal(me.state, 'online')
  me = await kavya('floor_beat', { p_idle_s: 300 })
  assert.deepEqual([me.state, me.shift.auto_breaks], ['break', 1])
  assert.equal((await events()).at(-1), 'auto_break')
  await kavya('floor_shift', { p_action: 'online' })

  // An order being picked keeps them online however long since a touch.
  await sql(`update profiles set last_active_at = now() where id = $1`, [kavyaId])
  const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2B' } })
  const [item] = await sql(`select s.id from skus s join inventory v on v.sku_id = s.id and v.store_id = $1
                            where v.on_hand - v.reserved > 0 order by s.sku_code limit 1`, [baner.id])
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                       p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  await sql(`update orders set picker_id = $1, picker_assigned_at = now() where id = $2`, [kavyaId, order_id])
  await kavya('picker_start', { p_order: order_id })
  me = await kavya('floor_beat', { p_idle_s: 900 })
  assert.deepEqual([me.state, me.busy], ['online', true])
  await fails(kavya('floor_shift', { p_action: 'sign_out' }), 'PICKING_IN_PROGRESS')
  await sql(`update orders set picker_id = null, status = 'cancelled' where id = $1`, [order_id])
})

test('signing out ends the shift and stamps the day', async () => {
  const me = await kavya('floor_shift', { p_action: 'sign_out' })
  assert.deepEqual([me.state, me.shift], ['off', null])
  const [day] = await sql('select first_in, last_out from attendance_days where picker_id = $1', [kavyaId])
  assert.ok(day.first_in && day.last_out)
  assert.equal((await events()).at(-1), 'sign_out')
})

test('9 hours is a full day, 4.5 a half day, less is absent; days without a shift are none', async () => {
  const day = (offset) => sql(`select (now() at time zone 'Asia/Kolkata')::date - $1::int as d`, [offset]).then((r) => r[0].d)
  const put = async (offset, s) => sql(`insert into attendance_days (picker_id, day, store_id, online_s) values ($1, $2, $3, $4)
                                        on conflict (picker_id, day) do update set online_s = excluded.online_s`,
                                       [kavyaId, await day(offset), baner.id, s])
  await put(1, 32400)
  await put(2, 32399)
  await put(3, 16200)
  await put(4, 16199)
  const from = await day(5)
  const to = await day(1)
  const a = await kavya('floor_attendance', { p_from: from, p_to: to })
  assert.deepEqual(a.days.map((d) => d.result), ['none', 'absent', 'half', 'half', 'full'])
  assert.deepEqual([a.full, a.half, a.absent, a.online_s], [1, 2, 1, 32400 + 32399 + 16200 + 16199])
  const now = await kavya('floor_attendance', { p_from: to, p_to: await day(0) })
  assert.deepEqual(now.days.map((d) => d.result), ['full', 'today'], "today isn't judged until it's over")
  assert.deepEqual([now.full, now.absent], [1, 0])
  await fails(kavya('floor_attendance', { p_from: to, p_to: from }), 'BAD_RANGE')
})
