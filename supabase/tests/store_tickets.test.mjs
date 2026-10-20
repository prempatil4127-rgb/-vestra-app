// Tickets: staff codes, a store manager raising a ticket about a product (team, what happened, optional VAR or order,
// optional person and charge up to cost, 1 to 3 photos), the person replying once, Vestra Console approving (charge
// deducted) or rejecting, waiving later, and who may open the photos.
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
const customer = as(await user('919811100095'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400091', p_role: 'store_staff', p_name: 'Nisha' })
const nishaId = await user('919811400091')
const nisha = as(nishaId)
const outsider = as(await user('919811100093'))
const [item] = await sql(`select s.id, s.price, b.commission_pct from skus s join products p on p.id = s.product_id
                          join brands b on b.id = p.brand_id where p.title = 'Liquid Eyeliner' order by s.sku_code limit 1`)
const cost = Math.round(Number(item.price) * (1 - Number(item.commission_pct) / 100))
const photo = `${managerId}/torn-1.jpg`
const ticket = (args) => manager('store_ticket_raise', { p_team: 'rider_ops', p_reason: 'damaged', p_sku: item.id, p_qty: 2,
                                                         p_photos: [photo], p_details: 'Dropped the bag at the gate', ...args })

test('staff and riders get codes; the form lists them', async () => {
  const codes = Object.fromEntries((await sql(`select id, staff_code from profiles where id = any($1)`,
                                              [[managerId, nishaId, riderId]])).map((r) => [r.id, r.staff_code]))
  assert.match(codes[managerId], /^EMP-BAN01-\d{3}$/)
  assert.match(codes[nishaId], /^EMP-BAN01-\d{3}$/)
  assert.notEqual(codes[managerId], codes[nishaId])
  assert.match(codes[riderId], /^RDR-PNQ-\d{4}$/)
  const form = await manager('store_ticket_people')
  assert.ok(form.people.some((p) => p.id === riderId && p.kind === 'rider' && p.code === codes[riderId]))
  await fails(nisha('store_ticket_people'), 'NOT_ALLOWED')
})

test('a ticket checks its team, reason, item, person, charge, photos and details', async () => {
  await fails(nisha('store_ticket_raise', { p_team: 'rider_ops', p_reason: 'damaged', p_sku: item.id, p_qty: 1, p_photos: [photo], p_details: 'x' }), 'NOT_ALLOWED')
  await fails(ticket({ p_team: 'marketing' }), 'BAD_TEAM')
  await fails(ticket({ p_reason: 'lost' }), 'BAD_REASON')
  await fails(ticket({ p_qty: 0 }), 'BAD_QTY')
  await fails(ticket({ p_order_no: 'VST-NOPE' }), 'ORDER_NOT_FOUND')
  await fails(ticket({ p_person: await user('919811100094') }), 'PERSON_NOT_FOUND')
  await fails(ticket({ p_pct: 30 }), 'CHARGE_NEEDS_PERSON')
  await fails(ticket({ p_person: riderId, p_pct: 30, p_amount: 100 }), 'BAD_CHARGE')
  await fails(ticket({ p_person: riderId, p_amount: 2 * cost + 1 }), 'BAD_AMOUNT')
  await fails(ticket({ p_photos: [] }), 'PHOTOS_NEEDED')
  await fails(ticket({ p_photos: [`${riderId}/x.jpg`] }), 'PHOTOS_NEEDED')
  await fails(ticket({ p_photos: [photo, photo, photo, photo] }), 'PHOTOS_NEEDED')
  await fails(ticket({ p_details: ' ' }), 'DETAILS_NEEDED')
})

test('a customer-not-genuine ticket needs no person and links its order', async () => {
  const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9F' } })
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                       p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  const [{ order_no }] = await sql('select order_no from orders where id = $1', [order_id])
  const t = await ticket({ p_team: 'customer_support', p_reason: 'customer_not_genuine', p_qty: 1, p_order_no: order_no.toLowerCase(),
                           p_details: 'Returned a different, used piece' })
  assert.match(t.code, /^TKT-BAN01-\d{6}$/)
  assert.deepEqual([t.status, t.order_no, t.person, t.amount, t.can_reply], ['open', order_no, null, null, false])
  assert.equal(t.product.sku_id, item.id)
  assert.equal(t.max_charge, cost)
})

test('the rider replies once; approving deducts the charge, waiving pays it back', async () => {
  const t = await ticket({ p_person: riderId, p_pct: 40 })
  assert.deepEqual([t.mode, Number(t.pct), Number(t.amount)], ['pct', 40, Math.round(Number(item.price) * 2 * 0.4)])
  assert.equal(t.person.code.startsWith('RDR-PNQ-'), true)
  const mine = await rider('my_charges')
  assert.match(mine.staff_code, /^RDR-PNQ-/)
  const [c] = mine.tickets
  assert.deepEqual([c.id, c.can_reply, c.photos], [t.id, true, [photo]])
  await fails(nisha('my_store_ticket_reply', { p_ticket: t.id, p_note: 'x' }), 'TICKET_NOT_FOUND')
  await fails(rider('my_store_ticket_reply', { p_ticket: t.id, p_note: '' }), 'NOTE_NEEDED')
  await rider('my_store_ticket_reply', { p_ticket: t.id, p_note: 'The gate guard bumped me' })
  await fails(rider('my_store_ticket_reply', { p_ticket: t.id, p_note: 'again' }), 'ALREADY_REPLIED')

  const [{ n }] = await sql(`select count(*)::int as n from rider_earnings where rider_id = $1 and kind = 'penalty'`, [riderId])
  assert.equal(n, 0, 'nothing is deducted before Vestra decides')
  const list = await admin('ops_store_tickets', { p_team: 'rider_ops', p_status: 'open' })
  assert.ok(list.tickets.some((x) => x.id === t.id && x.reply_note === 'The gate guard bumped me'))
  assert.ok(list.open_by_team.rider_ops >= 1)
  await fails(manager('ops_store_ticket_decide', { p_ticket: t.id, p_approve: true, p_note: 'x' }), 'NOT_ALLOWED')
  await fails(admin('ops_store_ticket_decide', { p_ticket: t.id, p_approve: true, p_note: ' ' }), 'NOTE_NEEDED')
  const ok = await admin('ops_store_ticket_decide', { p_ticket: t.id, p_approve: true, p_note: 'Photo shows a crushed box' })
  assert.equal(ok.status, 'approved')
  const sum = async () => (await sql(`select coalesce(sum(amount), 0)::int as s from rider_earnings where rider_id = $1 and note like $2`,
                                     [riderId, `Ticket ${t.code}%`]))[0].s
  assert.equal(await sum(), -Number(t.amount))
  await fails(admin('ops_store_ticket_decide', { p_ticket: t.id, p_approve: false, p_note: 'x' }), 'TICKET_CLOSED')

  const waived = await admin('ops_store_ticket_waive', { p_ticket: t.id, p_note: 'Bag strap was faulty' })
  assert.equal(waived.status, 'waived')
  assert.equal(await sum(), 0)
  await fails(admin('ops_store_ticket_waive', { p_ticket: t.id, p_note: 'x' }), 'NOTHING_TO_WAIVE')
})

test('a rejected ticket deducts nothing; a variance\'s ticket shows on it', async () => {
  const [spot] = await sql(`select ss.sku_id, l.code from shelf_stock ss join store_locations l on l.id = ss.location_id
                            where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 2 order by ss.qty desc limit 1`, [baner.id])
  const { id } = await nisha('store_damage_report', { p_sku: spot.sku_id, p_shelf: spot.code, p_qty: 1 })
  await manager('store_variance_decide', { p_variance: id, p_action: 'approve' })
  const t = await manager('store_ticket_raise', { p_team: 'store_ops', p_reason: 'torn', p_sku: spot.sku_id, p_qty: 1, p_variance: id,
                                                  p_person: nishaId, p_amount: 1000, p_photos: [photo], p_details: 'Stepped on it' })
  const v = await manager('store_variance', { p_variance: id })
  assert.deepEqual([v.source, v.tickets[0].code, v.can_raise_ticket], ['picker_damage', t.code, true])
  await fails(manager('store_ticket_raise', { p_team: 'store_ops', p_reason: 'torn', p_sku: spot.sku_id, p_qty: 1, p_variance: id,
                                              p_person: nishaId, p_photos: [photo], p_details: 'again' }), 'TICKET_EXISTS')
  await admin('ops_store_ticket_decide', { p_ticket: t.id, p_approve: false, p_note: 'Arrived like this' })
  const [mine] = (await nisha('my_charges')).tickets
  assert.deepEqual([mine.status, mine.decision_note], ['rejected', 'Arrived like this'])
  const store = await manager('store_ticket_list', { p_status: 'closed', p_query: t.code })
  assert.equal(store.tickets[0].id, t.id)
})

test('ticket photos open for the uploader, the person, the store\'s managers and Vestra only', async () => {
  const can = async (who) => who('can_see_damage_photo', { p_path: photo })
  assert.equal(await can(manager), true)
  assert.equal(await can(rider), true)
  assert.equal(await can(admin), true)
  assert.equal(await can(nisha), true, 'Nisha is named on a ticket with this photo')
  assert.equal(await can(outsider), false)
  assert.equal(await outsider('can_see_damage_photo', { p_path: `${managerId}/other.jpg` }), false)
})
