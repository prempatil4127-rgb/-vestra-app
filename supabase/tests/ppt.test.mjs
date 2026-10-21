// Vestra Picker phase 6: PPT. Speed is time against the pick timer, on time is the share packed before it ran out
// with missed pushes counted as late, half each; the picker, Store Console and Vestra Console all read the same figures.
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
const customer = as(await user('919811100168'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: 'store_staff', p_name: name })
  const id = await user('91' + phone)
  return [id, as(id)]
}
const [annaId, anna] = await person('9811400168', 'Anna PPT')
const [bilalId, bilal] = await person('9811400169', 'Bilal PPT')
const [item] = await sql(`select s.id, s.sku_code from skus s join inventory v on v.sku_id = s.id and v.store_id = $1
                          where v.on_hand - v.reserved >= 8 order by s.sku_code limit 1`, [baner.id])
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '7G' } })
const pick = async (qty, taken, allowed, onTime) => {
  const o = (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty }], p_mode: 'rider',
                                             p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
  await anna('floor_start', { p_order: o })
  await anna('floor_pack', { p_order: o, p_scanned: Array(qty).fill(item.sku_code) })
  // Fixed timings, so the score can be checked exactly.
  await sql(`update orders set pick_started_at = picked_at - make_interval(secs => $2), pick_allowed_s = $3, pick_on_time = $4
             where id = $1`, [o, taken, allowed, onTime])
  return o
}

test('speed against the timer and the on-time share, with misses counted as late, make the score', async () => {
  await anna('floor_shift', { p_action: 'online' })
  const first = await pick(3, 60, 85, true) // 3 pieces in 60s of 85s allowed
  await pick(1, 70, 35, false) // 1 piece in 70s of 35s: late
  await sql(`insert into order_offers (order_id, picker_id, store_id, missed_at) values ($1, $2, $3, now())`, [first, annaId, baner.id])
  const { today, week, month } = await anna('floor_ppt')
  assert.deepEqual([today.orders, today.pieces, today.on_time, today.misses], [2, 4, 1, 1])
  assert.equal(today.sec_per_piece, 32.5, '130s over 4 pieces')
  assert.equal(today.on_time_pct, 33, '1 on time of 2 orders and 1 miss')
  assert.equal(today.speed, 92, '120s allowed against 130s taken')
  assert.equal(today.score, 63, '50 × 120/130 + 50 × 1/3')
  assert.equal(week.score, 63)
  assert.equal(month.score, 63)
})

test('nothing picked and nothing missed: no score yet', async () => {
  await bilal('floor_shift', { p_action: 'online' })
  const { today } = await bilal('floor_ppt')
  assert.deepEqual([today.orders, today.score, today.sec_per_piece], [0, null, null])
})

test('Store Console\'s Pickers page and Vestra Console\'s export read the same figures', async () => {
  const board = await manager('store_board')
  const row = board.pickers.find((p) => p.id === annaId)
  assert.deepEqual([row.today.ppt, row.today.ppt_week], [63, 63])
  assert.equal(typeof row.today.online_s, 'number')

  const [{ today }] = await sql(`select _ist_day()::text as today`)
  const report = await admin('ops_floor_report', { p_from: today, p_to: today })
  const anna = report.people.find((p) => p.id === annaId)
  assert.equal(anna.code, (await sql('select staff_code from profiles where id = $1', [annaId]))[0].staff_code)
  assert.equal(anna.ppt.score, 63)
  assert.deepEqual([anna.days.length, anna.days[0].result, anna.days[0].ppt.score], [1, 'today', 63])
  assert.ok(report.people.some((p) => p.id === bilalId))
  assert.ok(report.stores.length > 0)
  await fails(admin('ops_floor_report', { p_from: '2026-01-01', p_to: '2026-04-01' }), 'BAD_RANGE')
  await assert.rejects(manager('ops_floor_report', { p_from: today, p_to: today }))
})
