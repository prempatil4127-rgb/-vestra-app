// Out-of-stock substitutes: the picker (or a manager) offers a substitute for an item no shelf has; the customer says
// yes (stock swapped atomically, bill recomputed, prepaid difference refunded) or no / nothing in time (the item is
// dropped as PNA drops it). Prepaid orders only get substitutes at the same price or less.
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
const sneha = as(await user('919000000003')) // store staff, not this order's picker
const customerId = await user('919811100161')
const customer = as(customerId)
const stranger = as(await user('919811100162'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400161', p_role: 'store_staff', p_name: 'Om' })
const omId = await user('919811400161')
const om = as(omId)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3D' } })

const sku = async (title, n = 0) => (await sql(`select s.id, s.sku_code, s.price from skus s join products p on p.id = s.product_id
                                                where p.title = $1 order by s.size, s.colour offset $2 limit 1`, [title, n]))[0]
const smudge = await sku('Smudge-proof Kajal') // 199: Ayurvedic Kajal (229) is the same brand within 20%
const ayurvedic = await sku('Ayurvedic Kajal Pencil')
const liner = await sku('Liquid Eyeliner') // 299: the dearest of the three
const [tee] = await sql(`select p.title from products p join categories c on c.id = p.category_id where c.slug = 'men-tees-oversized' limit 1`)
const teeA = await sku(tee.title, 0)
const teeB = await sku(tee.title, 1)
const teeC = await sku(tee.title, 2)

const order = async (items, payment = 'pay_at_door') => (await customer('place_order', {
  p_address: address.id, p_items: items, p_mode: 'rider', p_try_at_door: false, p_payment: payment })).order_id
const pay = async (o) => {
  const [{ total }] = await sql('select total from orders where id = $1', [o])
  await sql(`update orders set payment_status = 'paid' where id = $1`, [o])
  await sql(`insert into payments (order_id, amount, status, paid_at) values ($1, $2, 'captured', now())`, [o, total])
}
const take = async (o) => {
  await sql(`update orders set picker_id = $1, picker_assigned_at = now() where id = $2`, [omId, o])
  await om('floor_start', { p_order: o })
}
// No shelf has it any more (as if every shelf had been checked).
const lose = (s) => sql(`update shelf_stock set flagged_at = now() where sku_id = $1`, [s.id])
const unlose = (s) => sql(`update shelf_stock set flagged_at = null where sku_id = $1`, [s.id])
const reserved = async (s) => (await sql('select reserved from inventory where store_id = $1 and sku_id = $2', [baner.id, s.id]))[0].reserved
const money = async (o) => {
  const [r] = await sql('select subtotal, total, status from orders where id = $1', [o])
  return { subtotal: Number(r.subtotal), total: Number(r.total), status: r.status }
}
const item = async (o, s) => (await sql('select id, sku_id, unit_price, qty from order_items where order_id = $1 and sku_id = $2', [o, s.id]))[0]
// Cancelled for the next test, its held stock released.
const done = async (o) => {
  await sql(`update inventory v set reserved = v.reserved - i.qty from order_items i join orders x on x.id = i.order_id
             where i.order_id = $1 and x.status not in ('cancelled', 'packed') and v.store_id = x.store_id and v.sku_id = i.sku_id`, [o])
  await sql(`update orders set status = 'cancelled', picker_id = null where id = $1 and status <> 'cancelled'`, [o])
}
const propose = (who, o, from, to) => who('floor_propose_substitute', { p_order: o, p_sku: from.id, p_shelf: null, p_sub_sku: to.id })

test('setup: a picker online', async () => {
  await om('floor_shift', { p_action: 'online' })
  assert.ok(smudge && ayurvedic && liner && teeA)
})

test('candidates: same product first, then same brand within 20%, then same category; in stock and not on the order', async () => {
  const o = await order([{ sku_id: teeA.id, qty: 1 }])
  await take(o)
  const r = await om('floor_substitutes', { p_order: o, p_sku: teeA.id })
  assert.ok(r.candidates.length > 0)
  assert.ok(r.candidates.every((c) => c.match === 'same_product' && c.sku_id !== teeA.id && c.available >= 1))
  assert.equal(r.item.qty, 1)

  const k = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: liner.id, qty: 1 }])
  await take(k)
  const c = (await om('floor_substitutes', { p_order: k, p_sku: smudge.id })).candidates
  assert.equal(c[0].sku_id, ayurvedic.id)
  assert.equal(c[0].match, 'same_brand')
  assert.equal(c[0].price_change, Number(ayurvedic.price) - Number(smudge.price))
  assert.ok(!c.some((x) => x.sku_id === liner.id), 'already on the order')
  await done(o)
  await done(k)
})

test('permissions: only the picker or a manager proposes; only the order\'s customer answers', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await fails(sneha('floor_substitutes', { p_order: o, p_sku: smudge.id }), 'NOT_YOUR_ORDER')
  await fails(propose(sneha, o, smudge, ayurvedic), 'NOT_YOUR_ORDER')
  await fails(customer('floor_substitutes', { p_order: o, p_sku: smudge.id }), 'NOT_ALLOWED')
  await fails(propose(customer, o, smudge, ayurvedic), 'NOT_ALLOWED')
  assert.ok((await manager('floor_substitutes', { p_order: o, p_sku: smudge.id })).candidates.length > 0, 'a manager may')

  await lose(smudge)
  const r = await propose(manager, o, smudge, ayurvedic)
  assert.equal(r.result, 'proposed')
  await fails(propose(om, o, smudge, ayurvedic), 'SUB_PENDING')
  const line = await item(o, smudge)
  await fails(stranger('respond_substitute', { p_order: o, p_item: line.id, p_accept: true }), 'ORDER_NOT_FOUND')
  await fails(om('respond_substitute', { p_order: o, p_item: line.id, p_accept: true }), 'ORDER_NOT_FOUND')
  await fails(stranger('substitute_offers', { p_order: o }), 'ORDER_NOT_FOUND')
  await fails(customer('floor_substitute_status', { p_order: o }), 'NOT_ALLOWED')
  await fails(customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: null }), 'BAD_ACTION')
  await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: false })
  await fails(customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true }), 'SUB_NOT_PENDING')
  await unlose(smudge)
  await done(o)
})

test('another shelf still has it: the picker is sent there, nothing is offered', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }])
  await take(o)
  const r = await propose(om, o, smudge, ayurvedic)
  assert.equal(r.result, 'moved')
  assert.ok(r.shelf)
  assert.equal((await sql('select count(*)::int as n from order_substitutes where order_id = $1', [o]))[0].n, 0)
  await done(o)
})

test('yes, pay at the door, dearer piece: stock swapped, bill up, the picker hears and packs it', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 2 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  const before = await money(o)
  const [heldFrom, heldTo] = [await reserved(smudge), await reserved(ayurvedic)]
  const r = await propose(om, o, smudge, ayurvedic)
  assert.equal(r.result, 'proposed')
  assert.match(r.ticket, /^TKT-BAN01-\d{6}$/)
  assert.equal(r.substitute.status, 'proposed')
  assert.equal(r.substitute.price_change, 2 * (Number(ayurvedic.price) - Number(smudge.price)))
  assert.ok(r.substitute.expires_in > 170 && r.substitute.expires_in <= 180)
  const [note] = await sql(`select kind from notifications where user_id = $1 order by created_at desc limit 1`, [customerId])
  assert.equal(note.kind, 'substitute_offered')
  assert.equal((await sql(`select count(*)::int as n from live_events where user_id = $1 and topic = 'substitute' and ref = $2`,
                          [customerId, o]))[0].n, 1)
  const offers = await customer('substitute_offers', { p_order: o })
  assert.deepEqual([offers.length, offers[0].to.sku_id, offers[0].qty], [1, ayurvedic.id, 2])

  const line = await item(o, smudge)
  const a = await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true })
  assert.deepEqual([a.result, a.order_status], ['accepted', 'picking'])
  assert.equal(await reserved(smudge), heldFrom - 2)
  assert.equal(await reserved(ayurvedic), heldTo + 2)
  const swapped = await item(o, ayurvedic)
  assert.deepEqual([swapped.id, swapped.qty, Number(swapped.unit_price)], [line.id, 2, Number(ayurvedic.price)])
  const after = await money(o)
  const delta = 2 * (Number(ayurvedic.price) - Number(smudge.price))
  assert.deepEqual([after.subtotal, after.total], [before.subtotal + delta, before.total + delta])
  assert.equal((await sql('select count(*)::int as n from refunds where order_id = $1', [o]))[0].n, 0)
  assert.equal((await sql(`select count(*)::int as n from live_events where user_id = $1 and topic = 'substitute' and ref = $2`,
                          [omId, o]))[0].n, 1, 'the picker hears the answer')
  const status = await om('floor_substitute_status', { p_order: o })
  assert.equal(status.substitutes[0].status, 'accepted')

  const packed = await om('floor_pack', { p_order: o, p_scanned: [ayurvedic.sku_code, ayurvedic.sku_code, teeA.sku_code] })
  assert.ok(packed.order_no)
  await unlose(smudge)
})

test('prepaid: only the same price or less, and the difference is refunded', async () => {
  const o = await order([{ sku_id: liner.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }], 'online')
  await pay(o)
  await sql(`select _confirm($1)`, [o])
  await take(o)
  await lose(liner)
  const c = (await om('floor_substitutes', { p_order: o, p_sku: liner.id }))
  assert.equal(c.prepaid, true)
  assert.ok(c.candidates.length > 0 && c.candidates.every((x) => x.price <= Number(liner.price)))
  const before = await money(o)
  const r = await propose(om, o, liner, smudge)
  const line = await item(o, liner)
  await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true })
  const diff = Number(liner.price) - Number(smudge.price)
  const after = await money(o)
  assert.deepEqual([after.subtotal, after.total], [before.subtotal - diff, before.total - diff])
  const [refund] = await sql('select amount, reason from refunds where order_id = $1', [o])
  assert.deepEqual([Number(refund.amount), refund.reason], [diff, 'Substitute costs less'])
  assert.equal(r.result, 'proposed')
  await unlose(liner)
  await done(o)

  const k = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }], 'online')
  await pay(k)
  await sql(`select _confirm($1)`, [k])
  await take(k)
  await lose(smudge)
  await fails(propose(om, k, smudge, ayurvedic), 'SUB_PRICE_TOO_HIGH')
  assert.deepEqual((await om('floor_substitutes', { p_order: k, p_sku: smudge.id })).candidates
    .filter((x) => x.price > Number(smudge.price)), [])
  await unlose(smudge)
  await done(k)
})

test('no: the item is dropped as PNA drops it; the rest stays', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  const before = await money(o)
  const held = await reserved(smudge)
  await propose(om, o, smudge, ayurvedic)
  const line = await item(o, smudge)
  const r = await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: false })
  assert.deepEqual([r.result, r.order_status], ['declined', 'picking'])
  assert.equal(await item(o, smudge), undefined)
  assert.equal(await reserved(smudge), held - 1)
  const after = await money(o)
  assert.equal(after.subtotal, before.subtotal - Number(smudge.price))
  assert.equal((await sql(`select count(*)::int as n from order_item_cancellations where order_id = $1`, [o]))[0].n, 1)
  await unlose(smudge)
  await done(o)
})

test('no answer in time: dropped when the picker looks, and a late yes is refused', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  await propose(om, o, smudge, ayurvedic)
  const line = await item(o, smudge)
  await sql(`update order_substitutes set expires_at = now() - interval '1 second' where order_id = $1`, [o])
  const s = await om('floor_substitute_status', { p_order: o })
  assert.deepEqual([s.substitutes[0].status, s.order_status], ['expired', 'picking'])
  assert.equal(await item(o, smudge), undefined)
  await fails(customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true }), 'SUB_NOT_PENDING')
  await unlose(smudge)
  await done(o)
})

test('a yes after the time is "expired"; the minute job settles the rest', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  await propose(om, o, smudge, ayurvedic)
  const line = await item(o, smudge)
  await sql(`update order_substitutes set expires_at = now() - interval '1 second' where order_id = $1`, [o])
  assert.equal((await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true })).result, 'expired')
  await unlose(smudge)
  await done(o)

  const k = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(k)
  await lose(smudge)
  await propose(om, k, smudge, ayurvedic)
  await sql(`update order_substitutes set expires_at = now() - interval '1 second' where order_id = $1`, [k])
  await rpc(db, { role: 'service_role' }, 'picker_check', {})
  assert.equal((await sql(`select status from order_substitutes where order_id = $1`, [k]))[0].status, 'expired')
  await unlose(smudge)
  await done(k)
})

test('a yes when the substitute just sold out: the item is dropped, no stock goes negative', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  await propose(om, o, smudge, ayurvedic)
  const line = await item(o, smudge)
  const [{ reserved: was }] = await sql('select reserved from inventory where store_id = $1 and sku_id = $2', [baner.id, ayurvedic.id])
  await sql('update inventory set reserved = on_hand where store_id = $1 and sku_id = $2', [baner.id, ayurvedic.id])
  const r = await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true })
  assert.equal(r.result, 'sold_out')
  assert.equal(await item(o, smudge), undefined)
  assert.equal(await item(o, ayurvedic), undefined)
  await sql('update inventory set reserved = $3 where store_id = $1 and sku_id = $2', [baner.id, ayurvedic.id, was])
  await unlose(smudge)
  await done(o)
})

// Paid online, then partly refunded (as mark_refund leaves it after an earlier refund): still prepaid.
const partlyRefunded = async (o) => {
  const [r] = await sql(`insert into refunds (order_id, amount, reason, status) values ($1, 100, 'Earlier refund', 'processed') returning id`, [o])
  await sql(`update orders set payment_status = 'partially_refunded' where id = $1`, [o])
  return r.id
}
const refundsAfter = async (o, except) => (await sql('select amount from refunds where order_id = $1 and id <> $2 order by created_at',
  [o, except])).map((r) => Number(r.amount))

test('a partly refunded prepaid order is still prepaid: no dearer substitute, the cheaper one refunded', async () => {
  const k = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }], 'online')
  await pay(k)
  await sql('select _confirm($1)', [k])
  await partlyRefunded(k)
  await take(k)
  await lose(smudge)
  assert.equal((await om('floor_substitutes', { p_order: k, p_sku: smudge.id })).prepaid, true)
  await fails(propose(om, k, smudge, ayurvedic), 'SUB_PRICE_TOO_HIGH')
  await unlose(smudge)
  await done(k)

  const o = await order([{ sku_id: liner.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }], 'online')
  await pay(o)
  await sql('select _confirm($1)', [o])
  const early = await partlyRefunded(o)
  await take(o)
  await lose(liner)
  const before = await money(o)
  await propose(om, o, liner, smudge)
  const line = await item(o, liner)
  assert.equal((await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true })).result, 'accepted')
  const diff = Number(liner.price) - Number(smudge.price)
  assert.equal((await money(o)).total, before.total - diff)
  assert.deepEqual(await refundsAfter(o, early), [diff])
  await unlose(liner)
  await done(o)
})

test('a cheaper substitute never takes the discount past the subtotal: the refund is what the total really fell', async () => {
  const o = await order([{ sku_id: liner.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }], 'online')
  // A big coupon: 850 off an 898 bag.
  await sql(`update orders set discount = 85000, total = total - 85000 where id = $1`, [o])
  await pay(o)
  await sql('select _confirm($1)', [o])
  await take(o)
  await lose(liner)
  const [b] = await sql('select subtotal, total, delivery_fee, try_fee, gift_fee from orders where id = $1', [o])
  await propose(om, o, liner, smudge)
  const line = await item(o, liner)
  await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: true })
  const sub = Number(b.subtotal) - (Number(liner.price) - Number(smudge.price)) // 798, under the 850 discount
  const total = sub + Number(b.delivery_fee) - Math.min(85000, sub) + Number(b.try_fee) + Number(b.gift_fee)
  assert.equal((await money(o)).total, total)
  const [refund] = await sql('select amount from refunds where order_id = $1', [o])
  assert.equal(Number(refund.amount), Number(b.total) - total, 'refund is the fall in total, not the price difference')
  assert.ok(Number(refund.amount) < Number(liner.price) - Number(smudge.price))
  await unlose(liner)
  await done(o)
})

test('two lines never end up with the same SKU', async () => {
  const o = await order([{ sku_id: teeA.id, qty: 1 }, { sku_id: teeB.id, qty: 1 }])
  await take(o)
  await lose(teeA)
  await lose(teeB)
  assert.equal((await propose(om, o, teeA, teeC)).result, 'proposed')
  const c = (await om('floor_substitutes', { p_order: o, p_sku: teeB.id })).candidates
  assert.ok(!c.some((x) => x.sku_id === teeC.id), 'already offered for the other line')
  await fails(propose(om, o, teeB, teeC), 'SUB_NOT_AVAILABLE')
  // Even an offer that slipped through is settled safely at the yes.
  const lineA = await item(o, teeA)
  const lineB = await item(o, teeB)
  await sql(`insert into order_substitutes (order_id, item_id, from_sku, from_price, to_sku, to_price, qty, expires_at)
             values ($1, $2, $3, $4, $5, $6, 1, now() + interval '3 minutes')`, [o, lineB.id, teeB.id, teeB.price, teeC.id, teeC.price])
  assert.equal((await customer('respond_substitute', { p_order: o, p_item: lineA.id, p_accept: true })).result, 'accepted')
  assert.equal((await customer('respond_substitute', { p_order: o, p_item: lineB.id, p_accept: true })).result, 'sold_out')
  const lines = await sql('select sku_id from order_items where order_id = $1', [o])
  assert.deepEqual(lines.map((l) => l.sku_id), [teeC.id], 'one line, no duplicate')
  await unlose(teeA)
  await unlose(teeB)
  await done(o)
})

test('an open offer blocks PNA on its item; a line that changed under an offer, or a failing offer, never breaks the sweep', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 2 }, { sku_id: teeA.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  await propose(om, o, smudge, liner)
  await fails(om('floor_pna', { p_order: o, p_sku: smudge.id, p_shelf: null, p_missing: 1 }), 'SUB_PENDING')
  // The line shrank anyway (e.g. an ops change): the offer just expires, the line stays as it is.
  await sql(`update order_items set qty = 1 where order_id = $1 and sku_id = $2`, [o, smudge.id])
  await sql(`update order_substitutes set expires_at = now() - interval '1 second' where order_id = $1`, [o])
  await rpc(db, { role: 'service_role' }, 'picker_check', {})
  assert.equal((await sql('select status from order_substitutes where order_id = $1', [o]))[0].status, 'expired')
  assert.equal((await item(o, smudge)).qty, 1)
  await sql(`update order_items set qty = 2 where order_id = $1 and sku_id = $2`, [o, smudge.id])
  await done(o)

  // An offer whose drop fails (stock row broken) is closed, and the other store's offers still settle.
  const k = await order([{ sku_id: smudge.id, qty: 1 }, { sku_id: teeA.id, qty: 1 }])
  await take(k)
  await propose(om, k, smudge, liner)
  const [{ reserved: was }] = await sql('select reserved from inventory where store_id = $1 and sku_id = $2', [baner.id, smudge.id])
  await sql('update inventory set reserved = 0 where store_id = $1 and sku_id = $2', [baner.id, smudge.id])
  await sql(`update order_substitutes set expires_at = now() - interval '1 second' where order_id = $1`, [k])
  const r = await rpc(db, { role: 'service_role' }, 'picker_check', {})
  assert.ok(r)
  assert.equal((await sql('select status from order_substitutes where order_id = $1', [k]))[0].status, 'expired')
  assert.ok(await item(k, smudge), 'left on the order for the picker')
  await sql('update inventory set reserved = $3 where store_id = $1 and sku_id = $2', [baner.id, smudge.id, was])
  await unlose(smudge)
  await done(k)
})

test('no for the only item cancels the whole order', async () => {
  const o = await order([{ sku_id: smudge.id, qty: 1 }])
  await take(o)
  await lose(smudge)
  await propose(om, o, smudge, ayurvedic)
  const line = await item(o, smudge)
  const r = await customer('respond_substitute', { p_order: o, p_item: line.id, p_accept: false })
  assert.deepEqual([r.result, r.order_status], ['declined', 'cancelled'])
  await unlose(smudge)
})
