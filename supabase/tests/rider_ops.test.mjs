// Rider shifts with a minimum guarantee, incentives, SOS and the live fleet.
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
const hjwManagerId = await user('919000000007')
const staff = as(await user('919000000003'))
const samId = await user('919000000004')
const sam = as(samId)
const imranId = await user('919000000008')
const imran = as(imranId)
await sql(`update rider_profiles set kyc_status = 'approved' where user_id = $1`, [imranId])
const customer = as(await user('919811100077'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id, s.barcode from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9C' } })
const today = (await sql(`select (now() at time zone 'Asia/Kolkata')::date::text as d`))[0].d
const hhmm = async (mins) => (await sql(`select to_char((now() + make_interval(mins => $1)) at time zone 'Asia/Kolkata', 'HH24:MI') as t`, [mins]))[0].t
const dateIn = async (mins) => (await sql(`select ((now() + make_interval(mins => $1)) at time zone 'Asia/Kolkata')::date::text as d`, [mins]))[0].d

// Places an order and returns its id once it is offered to someone.
const place = async () => (await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                           p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
const deliver = async (rider, order, back = true) => {
  const [{ order_no }] = await sql('select order_no from orders where id = $1', [order])
  await rider('rider_accept', { p_order: order })
  await staff('store_start_picking', { p_order: order })
  await staff('store_mark_packed', { p_order: order, p_scanned: [item.barcode] })
  await rider('rider_pickup', { p_order: order, p_code: order_no })
  await rider('rider_arrived', { p_order: order, p_lat: 18.562, p_lng: 73.79 })
  await rider('rider_finalize', { p_order: order, p_returned: [] })
  await rider('dev_pay_door', { p_order: order })
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  assert.deepEqual(await rider('rider_complete', { p_order: order, p_otp: otp }), { ok: true })
  if (back) await rider('rider_back_at_store', { p_lat: 18.5590, p_lng: 73.7868 }) // ready for the next order
}

let soon // a shift starting in 3 hours
test('ops publish shifts and riders book them', async () => {
  const start = await hhmm(180), end = await hhmm(300)
  soon = await admin('ops_save_shift', { p: { store_id: baner.id, date: await dateIn(180), start, end, slots: 1, hourly_minimum: 9000 } })
  assert.equal(soon.slots, 1)
  assert.equal(soon.hours, 2)
  await fails(admin('ops_save_shift', { p: { store_id: baner.id, date: today, start: '08:00', end: '23:00', slots: 2 } }), 'SHIFT_TOO_LONG')

  const booked = await sam('rider_book_shift', { p_shift: soon.id })
  assert.equal(booked.mine.status, 'booked')
  await fails(imran('rider_book_shift', { p_shift: soon.id }), 'SHIFT_FULL')
  await fails(admin('ops_save_shift', { p: { id: soon.id, date: await dateIn(180), start, end, slots: 0 } }), 'BAD_SLOTS')
  await fails(admin('ops_save_shift', { p: { id: soon.id, date: await dateIn(180), start: await hhmm(200), end, slots: 2 } }), 'SHIFT_BOOKED')
  await admin('ops_save_shift', { p: { id: soon.id, date: await dateIn(180), start, end, slots: 2 } })
  await imran('rider_book_shift', { p_shift: soon.id })

  const overlap = await admin('ops_save_shift', { p: { store_id: baner.id, date: await dateIn(240), start: await hhmm(240), end: await hhmm(330), slots: 3 } })
  await fails(sam('rider_book_shift', { p_shift: overlap.id }), 'SHIFT_CLASH')
  const list = await sam('rider_shifts')
  assert.equal(list.upcoming.find((s) => s.id === soon.id).booked, 2)

  // Cancelling is fine 3 hours ahead, not 1 hour ahead.
  await imran('rider_cancel_shift', { p_shift: soon.id })
  await sql(`update rider_shifts set starts_at = now() + interval '1 hour' where id = $1`, [soon.id])
  await fails(sam('rider_cancel_shift', { p_shift: soon.id }), 'LATE_CANCEL')
})

test('on-shift riders get orders first', async () => {
  // Sam is on shift but farther from the store; Imran is right at the store.
  const shift = await admin('ops_save_shift', { p: { store_id: baner.id, date: await dateIn(-30), start: await hhmm(-30), end: await hhmm(150), slots: 2, hourly_minimum: 12000 } })
  await sql(`update rider_shifts set starts_at = now() - interval '30 minutes' where id = $1`, [shift.id])
  await sql(`update rider_shifts set status = 'cancelled' where id = $1`, [soon.id])
  await sam('rider_book_shift', { p_shift: shift.id })
  await imran('rider_set_online', { p_online: true, p_lat: 18.5590, p_lng: 73.7868 })
  await sam('rider_set_online', { p_online: true, p_lat: 18.5700, p_lng: 73.7950 })
  const order = await place()
  const [d] = await sql('select offered_to from deliveries where order_id = $1', [order])
  assert.equal(d.offered_to, samId)
  const today = await sam('rider_today')
  assert.equal(today.shift.id, shift.id)

  const fleet = await admin('ops_fleet')
  const state = (id) => fleet.riders.find((r) => r.user_id === id)
  assert.equal(state(samId).state, 'offered')
  assert.equal(state(samId).on_shift, true)
  assert.equal(state(imranId).state, 'idle')
  assert.equal(fleet.stores.find((s) => s.code === 'PNQ-BAN-01').on_shift_booked, 1)
  await deliver(sam, order, false)
  assert.equal((await admin('ops_fleet')).riders.find((r) => r.user_id === samId).state, 'returning', 'still at the customer')
  await sam('rider_back_at_store', { p_lat: 18.5590, p_lng: 73.7868 })
})

test('a per-order bonus is added to deliveries inside its window', async () => {
  const live = await admin('ops_save_incentive', { p: { name: 'Evening rush', kind: 'per_order', store_id: baner.id,
    starts_at: new Date(Date.now() - 3600e3).toISOString(), ends_at: new Date(Date.now() + 3600e3).toISOString(), amount: 2000 } })
  assert.equal(live.state, 'live')
  const [note] = await sam('my_notifications')
  assert.equal(note.title, 'New bonus: Evening rush', 'riders hear about a new bonus')
  assert.match(note.body, /^\+Rs 20 on every delivery, \d\d \w{3}, \d\d:\d\d to (\d\d \w{3}, )?\d\d:\d\d\.$/)
  await sam('rider_ping', { p_lat: 18.5590, p_lng: 73.7868 })
  const order = await place()
  const [{ offered_to }] = await sql('select offered_to from deliveries where order_id = $1', [order])
  assert.equal(offered_to, samId)
  await deliver(sam, order)
  const [bonus] = await sql(`select amount, note from rider_earnings where order_id = $1 and kind = 'incentive'`, [order])
  assert.deepEqual({ ...bonus, amount: Number(bonus.amount) }, { amount: 2000, note: 'Evening rush' })
  await fails(admin('ops_save_incentive', { p: { name: 'Bad', kind: 'target', starts_at: '2026-10-16T10:00:00Z', ends_at: '2026-10-16T12:00:00Z', amount: 5000 } }), 'TARGET_REQUIRED')
  await fails(admin('ops_save_incentive', { p: { name: 'Bad', kind: 'per_order', starts_at: '2026-10-16T10:00:00Z', ends_at: '2026-10-16T09:00:00Z', amount: 5000 } }), 'BAD_INCENTIVE')
})

test('ended shifts pay their minimum and target bonuses pay out', async () => {
  const target = await admin('ops_save_incentive', { p: { name: 'Two-drop sprint', kind: 'target', target_orders: 2,
    starts_at: new Date(Date.now() - 7200e3).toISOString(), ends_at: new Date(Date.now() + 600e3).toISOString(), amount: 5000 } })
  const progress = (await sam('rider_today')).incentives.find((i) => i.id === target.id)
  assert.equal(progress.done, 2)
  assert.equal((await admin('ops_incentives')).find((i) => i.id === target.id).leaders[0].done, 2)

  // End the shift and the sprint: Sam was online the whole 3 hours of the shift.
  const [shift] = await sql(`select s.id from rider_shifts s join shift_bookings b on b.shift_id = s.id
                             where b.rider_id = $1 and b.status = 'booked' and s.status = 'open'`, [samId])
  await sql(`update rider_shifts set starts_at = now() - interval '3 hours 5 minutes', ends_at = now() - interval '5 minutes' where id = $1`, [shift.id])
  await sql(`update rider_sessions set started_at = now() - interval '4 hours' where rider_id = $1`, [samId])
  await sql(`update rider_incentives set ends_at = now() - interval '1 minute' where id = $1`, [target.id])
  await sql(`update deliveries set done_at = now() - interval '30 minutes' where rider_id = $1`, [samId])
  assert.deepEqual(await service('rider_settle'), { shifts: 1, bonuses: 1 })
  assert.deepEqual(await service('rider_settle'), { shifts: 0, bonuses: 0 }, 'each settles once')

  const [b] = await sql(`select status, online_s, earned::int, topup::int from shift_bookings where shift_id = $1`, [shift.id])
  assert.equal(b.status, 'completed')
  assert.equal(b.online_s, 3 * 3600)
  assert.equal(b.topup, Math.floor((36000 - b.earned) / 100) * 100, '₹120 an hour for 3 hours, less what the orders paid')
  const bonuses = (await sam('rider_today')).bonuses.map((x) => x.note)
  assert.ok(bonuses.includes('Two-drop sprint'))
  assert.ok(bonuses.some((n) => n.startsWith('Shift minimum')))
  const shifts = await admin('ops_shifts', { p_store: baner.id, p_from: await dateIn(-300) })
  assert.equal(shifts.shifts.find((s) => s.id === shift.id).riders[0].status, 'completed')
  await fails(admin('ops_save_incentive', { p: { id: target.id, amount: 9000 } }), 'INCENTIVE_SETTLED')
})

test('SOS alerts ops and the store manager, and ops close it out', async () => {
  const sos = await sam('rider_sos', { p_kind: 'accident', p_lat: 18.565, p_lng: 73.791, p_note: 'Skidded near Baner road' })
  assert.equal(sos.status, 'open')
  const again = await sam('rider_sos', { p_lat: 18.566, p_lng: 73.792 })
  assert.equal(again.id, sos.id, 'pressing again updates the same alert')
  assert.equal(again.kind, 'accident')

  const alerts = async (uid) => (await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'rider_sos'`, [uid]))[0].n
  assert.equal(await alerts(adminId), 2)
  assert.equal(await alerts(managerId), 2)
  assert.equal(await alerts(hjwManagerId), 0)

  const fleet = await admin('ops_fleet')
  assert.equal(fleet.riders.find((r) => r.user_id === samId).state, 'sos')
  assert.equal(fleet.incidents[0].lat, 18.566)

  await sam('rider_mark_safe')
  const acked = await admin('ops_ack_incident', { p_incident: sos.id })
  assert.equal(acked.status, 'acknowledged')
  assert.equal(acked.acknowledged_by, 'Ananya Deshpande')
  await fails(admin('ops_ack_incident', { p_incident: sos.id }), 'INCIDENT_NOT_OPEN')
  await fails(admin('ops_resolve_incident', { p_incident: sos.id, p_note: ' ' }), 'NOTE_REQUIRED')
  const done = await admin('ops_resolve_incident', { p_incident: sos.id, p_note: 'Called Sameer, minor scrape, bike fine.' })
  assert.equal(done.status, 'resolved')
  assert.equal((await sam('rider_today')).sos, null)
  assert.equal((await sql(`select count(*)::int as n from notifications where user_id = $1 and kind = 'sos_ack'`, [samId]))[0].n, 1)
  await fails(customer('ops_incidents'), 'NOT_ALLOWED')
  await fails(customer('rider_sos'), 'NOT_ALLOWED')
  await assert.rejects(customer('rider_settle'), (e) => e.status === 403)
})

test('3PL riders are added by partner, get orders after our own riders, and skip shifts and bonuses', async () => {
  await fails(admin('ops_add_rider', { p_phone: '9822200011', p_name: 'Ravi', p_store_code: 'PNQ-BAN-01', p_fleet: '3pl' }), 'PARTNER_REQUIRED')
  await fails(admin('ops_add_rider', { p_phone: '9000000002', p_name: 'X', p_store_code: 'PNQ-BAN-01' }), 'ROLE_TAKEN')
  assert.deepEqual(await admin('ops_add_rider', { p_phone: '98222 00011', p_name: 'Ravi Kale', p_store_code: 'pnq-ban-01',
                                                  p_fleet: '3pl', p_partner: 'Shadowfax', p_vehicle_no: 'mh12ab1234' }), { invited: true })
  const raviId = await user('919822200011')
  const ravi = as(raviId)
  const [rp] = await sql(`select fleet, partner, vehicle_no, home_store_id from rider_profiles where user_id = $1`, [raviId])
  assert.deepEqual(rp, { fleet: '3pl', partner: 'Shadowfax', vehicle_no: 'MH12AB1234', home_store_id: baner.id })

  // A customer who already has the app can be made a rider too.
  const custId = await user('919811100099')
  const conv = await admin('ops_add_rider', { p_phone: '9811100099', p_name: 'Kiran', p_store_code: 'PNQ-BAN-01', p_fleet: '3pl', p_partner: 'Porter' })
  assert.equal(conv.invited, false)
  const moved = await admin('ops_set_rider_fleet', { p_user: custId, p_fleet: 'own' })
  assert.equal(moved.fleet, 'own')
  assert.equal(moved.partner, null)

  await sql(`update rider_profiles set kyc_status = 'approved' where user_id = $1`, [raviId])
  const shift = await admin('ops_save_shift', { p: { store_id: baner.id, date: await dateIn(400), start: await hhmm(400), end: await hhmm(460), slots: 3 } })
  await fails(ravi('rider_book_shift', { p_shift: shift.id }), 'OWN_RIDERS_ONLY')
  const today = await ravi('rider_today')
  assert.equal(today.fleet, '3pl')
  assert.equal(today.partner, 'Shadowfax')
  assert.deepEqual(today.incentives, [])

  // Ravi is right at the store, Sam is farther out: Sam (our rider) still gets the order.
  await imran('rider_set_online', { p_online: false })
  await ravi('rider_set_online', { p_online: true, p_lat: 18.5590, p_lng: 73.7868 })
  await sam('rider_set_online', { p_online: true, p_lat: 18.5700, p_lng: 73.7950 })
  const first = await place()
  assert.equal((await sql('select offered_to from deliveries where order_id = $1', [first]))[0].offered_to, samId)
  await deliver(sam, first)

  // With Sam busy, the order goes to Ravi, and no Vestra bonus is added to it.
  await sam('rider_set_online', { p_online: false })
  await admin('ops_save_incentive', { p: { name: 'Late rush', kind: 'per_order', starts_at: new Date(Date.now() - 3600e3).toISOString(),
                                           ends_at: new Date(Date.now() + 3600e3).toISOString(), amount: 1500 } })
  const second = await place()
  assert.equal((await sql('select offered_to from deliveries where order_id = $1', [second]))[0].offered_to, raviId)
  await deliver(ravi, second)
  assert.equal((await sql(`select count(*)::int as n from rider_earnings where order_id = $1 and kind = 'incentive'`, [second]))[0].n, 0)

  const fleet = await admin('ops_fleet')
  assert.equal(fleet.riders.find((r) => r.user_id === raviId).fleet, '3pl')
  const [shadowfax] = (await admin('ops_rider_partners')).filter((p) => p.partner === 'Shadowfax')
  assert.equal(shadowfax.riders, 1)
  assert.equal(shadowfax.week_deliveries, 1)
  const riders = await admin('ops_riders')
  assert.equal(riders.find((r) => r.user_id === raviId).week_deliveries, 1)
})
