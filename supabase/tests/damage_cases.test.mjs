// Damage cases: staff codes, a store manager raising a case (by % or ₹, up to cost, with photos), the person replying
// once, Vestra Console deciding genuine (deducted) or not, and who may open the photos.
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
const managerId = await user('919000000002')
const manager = as(managerId)
const riderId = await user('919000000004')  // an invited rider at Baner
const rider = as(riderId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400091', p_role: 'store_staff', p_name: 'Nisha' })
const nishaId = await user('919811400091')
const nisha = as(nishaId)
const outsider = as(await user('919811100093'))
const [spot] = await sql(`select ss.sku_id, l.code as shelf from shelf_stock ss join store_locations l on l.id = ss.location_id
                          where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 4 order by ss.qty desc limit 1`, [baner.id])
const approvedDamage = async (qty = 1) => {
  const { id } = await nisha('store_damage_report', { p_sku: spot.sku_id, p_shelf: spot.shelf, p_qty: qty })
  return manager('store_variance_decide', { p_variance: id, p_action: 'approve' })
}
const photo = `${managerId}/torn-1.jpg`
const raise = (v, args) => manager('store_case_raise', { p_variance: v.id, p_person: riderId, p_photos: [photo],
                                                       p_details: 'Dropped the bag at the gate', ...args })

test('staff and riders get codes', async () => {
  const codes = Object.fromEntries((await sql(`select id, staff_code from profiles where id = any($1)`,
                                              [[managerId, nishaId, riderId]])).map((r) => [r.id, r.staff_code]))
  assert.match(codes[managerId], /^EMP-BAN01-\d{3}$/)
  assert.match(codes[nishaId], /^EMP-BAN01-\d{3}$/)
  assert.notEqual(codes[managerId], codes[nishaId])
  assert.match(codes[riderId], /^RDR-PNQ-\d{4}$/)
})

test('a case needs a person here, a charge by % or ₹ up to cost, 1 to 3 own photos and details', async () => {
  const pending = (await nisha('store_damage_report', { p_sku: spot.sku_id, p_shelf: spot.shelf, p_qty: 1 })).id
  await fails(manager('store_case_raise', { p_variance: pending, p_person: riderId, p_photos: [photo], p_details: 'x', p_pct: 50 }), 'CANT_RAISE')

  const v = await approvedDamage(2)
  await fails(nisha('store_case_raise', { p_variance: v.id, p_person: riderId, p_photos: [photo], p_details: 'x', p_pct: 50 }), 'NOT_ALLOWED')
  await fails(raise(v, { p_person: await user('919811100094'), p_pct: 50 }), 'PERSON_NOT_FOUND')
  await fails(raise(v, {}), 'BAD_CHARGE')
  await fails(raise(v, { p_pct: 50, p_amount: 100 }), 'BAD_CHARGE')
  await fails(raise(v, { p_pct: 0 }), 'BAD_CHARGE')
  await fails(raise(v, { p_amount: Number(v.loss_cost) + 1 }), 'BAD_AMOUNT')
  await fails(raise(v, { p_pct: 100 }), 'BAD_AMOUNT', 'the whole price is more than the cost')
  await fails(raise(v, { p_pct: 50, p_photos: [] }), 'PHOTOS_NEEDED')
  await fails(raise(v, { p_pct: 50, p_photos: [`${riderId}/x.jpg`] }), 'PHOTOS_NEEDED')
  await fails(raise(v, { p_pct: 50, p_photos: [photo, photo, photo, photo] }), 'PHOTOS_NEEDED')
  await fails(raise(v, { p_pct: 50, p_details: ' ' }), 'DETAILS_NEEDED')

  const out = await raise(v, { p_pct: 40 })
  const [c] = out.cases
  assert.deepEqual([c.status, c.mode, Number(c.pct), Number(c.amount)], ['review', 'pct', 40, Math.round(Number(v.loss_value) * 0.4)])
  assert.equal(out.source, 'rider_damage')
  assert.match(c.code, /^RDR-PNQ-/)
  assert.equal(out.events.at(-1).kind, 'case_raised')
  await fails(raise(v, { p_amount: 100 }), 'CASE_EXISTS')
  const [{ n }] = await sql(`select count(*)::int as n from rider_earnings where rider_id = $1 and kind = 'penalty'`, [riderId])
  assert.equal(n, 0, 'nothing is deducted before Vestra decides')
})

test('the rider sees the case, replies once, and only a genuine verdict deducts it', async () => {
  const [c] = await rider('my_charges')
  assert.deepEqual([c.status, c.can_reply, c.photos], ['review', true, [photo]])
  assert.match(c.staff_code, /^RDR-PNQ-/)
  await fails(rider('my_case_reply', { p_case: c.id, p_note: '' }), 'NOTE_NEEDED')
  await fails(nisha('my_case_reply', { p_case: c.id, p_note: 'x' }), 'CHARGE_NOT_FOUND')
  const [after] = await rider('my_case_reply', { p_case: c.id, p_note: 'The gate guard bumped me' })
  assert.deepEqual([after.reply_note, after.can_reply], ['The gate guard bumped me', false])
  await fails(rider('my_case_reply', { p_case: c.id, p_note: 'again' }), 'ALREADY_REPLIED')

  const listed = (await admin('ops_variances', {})).charges[0]
  assert.deepEqual([listed.status, listed.reply_note, listed.photos], ['review', 'The gate guard bumped me', 1])
  await fails(manager('ops_case_decide', { p_case: c.id, p_genuine: true }), 'NOT_ALLOWED')
  const v = await admin('ops_case_decide', { p_case: c.id, p_genuine: true, p_note: 'Photo shows a crushed box' })
  assert.equal(v.cases[0].status, 'charged')
  const [earning] = await sql(`select amount, note from rider_earnings where rider_id = $1 and kind = 'penalty'`, [riderId])
  assert.deepEqual([Number(earning.amount), earning.note], [-Number(c.amount), `Damage ${c.code}`])
  await fails(admin('ops_case_decide', { p_case: c.id, p_genuine: false }), 'CASE_DECIDED')
  await fails(rider('my_case_reply', { p_case: c.id, p_note: 'late' }), 'CASE_DECIDED')
})

test('a picker case found not genuine is dropped without a deduction', async () => {
  const v = await approvedDamage()
  const out = await manager('store_case_raise', { p_variance: v.id, p_person: nishaId, p_amount: 2000,
                                                  p_photos: [photo], p_details: 'Stepped on it' })
  assert.equal(out.source, 'picker_damage')
  const [c] = await nisha('my_charges')
  await admin('ops_case_decide', { p_case: c.id, p_genuine: false, p_note: 'Arrived like this' })
  const [now] = await nisha('my_charges')
  assert.deepEqual([now.status, now.decision_note], ['rejected', 'Arrived like this'])
})

test('damage photos open for the uploader, the person, the store\'s managers and Vestra only', async () => {
  const can = async (who) => who('can_see_damage_photo', { p_path: photo })
  assert.equal(await can(manager), true)
  assert.equal(await can(rider), true)
  assert.equal(await can(admin), true)
  assert.equal(await can(nisha), true, 'Nisha has a case with this photo too')
  assert.equal(await can(outsider), false)
  assert.equal(await outsider('can_see_damage_photo', { p_path: `${managerId}/other.jpg` }), false)
})
