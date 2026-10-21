// Vestra Picker phase 2: orders pushed one at a time to a free person, re-offered after 45 seconds to someone who
// hasn't missed them, and the pick timer (35s + 25s per extra piece) recording on time or late.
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
const customer = as(await user('919811100111'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: 'store_staff', p_name: name })
  const id = await user('91' + phone)
  return [id, as(id)]
}
const [annaId, anna] = await person('9811400111', 'Anna')
const [bilalId, bilal] = await person('9811400112', 'Bilal')
const [item] = await sql(`select s.id, s.sku_code from skus s join inventory v on v.sku_id = s.id and v.store_id = $1
                          where v.on_hand - v.reserved >= 8 order by s.sku_code limit 1`, [baner.id])
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4C' } })
const order = async (qty = 1) => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty }],
                                                                 p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const holder = async (id) => (await sql('select picker_id from orders where id = $1', [id]))[0].picker_id
const age = (id, s) => sql(`update orders set picker_assigned_at = picker_assigned_at - make_interval(secs => $2) where id = $1`, [id, s])
const offers = async (id) => sql(`select picker_id, accepted_at is not null as accepted, missed_at is not null as missed
                                  from order_offers where order_id = $1 order by id`, [id])

test('each free person gets one order at a time; the next waits until someone is free', async () => {
  await anna('floor_shift', { p_action: 'online' })
  await bilal('floor_shift', { p_action: 'online' })
  const [o1, o2, o3] = [await order(), await order(), await order()]
  assert.deepEqual(new Set([await holder(o1), await holder(o2)]), new Set([annaId, bilalId]))
  assert.equal(await holder(o3), null, 'nobody is free for the third')
  const me = await anna('floor_jobs')
  assert.equal(me.order.status, 'confirmed')
  assert.ok(me.order.items.length > 0 && me.server_now && me.order.accept_s === 45)
  await sql(`update orders set status = 'cancelled', picker_id = null where id = any($1)`, [[o1, o2, o3]])
})

test('an offer not started in 45 seconds is missed and goes to someone who hasn\'t missed it', async () => {
  const o = await order()
  const first = await holder(o)
  const [firstApi, other] = first === annaId ? [anna, bilalId] : [bilal, annaId]
  await age(o, 44)
  await firstApi('floor_jobs')
  assert.equal(await holder(o), first, 'still theirs at 44 seconds')
  await age(o, 2)
  await firstApi('floor_jobs')
  assert.equal(await holder(o), other)
  assert.deepEqual(await offers(o), [{ picker_id: first, accepted: false, missed: true }, { picker_id: other, accepted: false, missed: false }])
  await fails(firstApi('floor_start', { p_order: o }), 'NOT_YOUR_ORDER')
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1`, [o])
})

test('start picking starts the timer: 35s for one piece and 25s for each after; packing records on time or late', async () => {
  const o = await order(3)
  const who = await holder(o)
  const api = who === annaId ? anna : bilal
  let me = await api('floor_start', { p_order: o })
  assert.equal(me.order.status, 'picking')
  assert.equal(me.order.pick_allowed_s, 85)
  assert.ok(me.order.pick_started_at)
  assert.deepEqual((await offers(o)).at(-1), { picker_id: who, accepted: true, missed: false })
  assert.equal(me.busy, true)
  const done = await api('floor_pack', { p_order: o, p_scanned: [item.sku_code, item.sku_code, item.sku_code] })
  assert.deepEqual([done.on_time, done.allowed_s], [true, 85])
  assert.equal(done.me.order, null)

  const late = await order(1)
  const lateApi = (await holder(late)) === annaId ? anna : bilal
  await lateApi('floor_start', { p_order: late })
  await sql(`update orders set pick_started_at = pick_started_at - interval '40 seconds' where id = $1`, [late])
  const slow = await lateApi('floor_pack', { p_order: late, p_scanned: [item.sku_code] })
  assert.deepEqual([slow.on_time, slow.allowed_s], [false, 35])
  assert.ok(slow.taken_s >= 40)
})

test('every offer is also an urgent push, so the phone rings with the app closed', async () => {
  const notes = await sql(`select n.title, n.body, n.data ->> 'order_id' as order_id from notifications n
                           where n.kind = 'pick_offer' and n.user_id in ($1, $2) order by n.created_at`, [annaId, bilalId])
  const offered = await sql(`select count(*)::int as n from order_offers where picker_id in ($1, $2)`, [annaId, bilalId])
  assert.equal(notes.length, offered[0].n, 'one push per offer')
  assert.match(notes[0].body, /^VT-\d+ · \d+ pieces?\. Open Vestra Picker/)
  assert.ok(notes[0].order_id)
})
