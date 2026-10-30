// "This is a gift": a wrapping fee on the bill, a note for the card, and the picker told while packing.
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
const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const staffId = await user('919000000003')
const staff = as(staffId)
const rider = as(await user('919000000004'))
const shopper = as(await user('919811100801'))
const [item] = await sql(`select s.id, s.price from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
await rider('rider_set_online', { p_online: true, ...STORE })
await staff('floor_shift', { p_action: 'online' })
const address = await shopper('save_address', { p: { lat: 18.562, lng: 73.79, flat: '7A' } })
const order = (extra) => shopper('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false,
  p_payment: 'pay_at_door', p_items: [{ sku_id: item.id, qty: 1 }], ...extra })

test('a gift adds the wrapping fee to the bill and keeps the note', async () => {
  const plain = await order({})
  const gift = await order({ p_gift: true, p_gift_note: '  Happy birthday, Meera!  ' })
  assert.equal(gift.gift_fee, 4900)
  assert.equal(gift.total, plain.total + 4900)
  const d = await shopper('order_detail', { p_order: gift.order_id })
  assert.deepEqual([d.gift_fee, d.gift_note], [4900, 'Happy birthday, Meera!'])
  assert.equal((await shopper('order_detail', { p_order: plain.order_id })).gift_fee, 0)
})

test('a note without the gift box ticked is dropped; a long note is refused', async () => {
  const o = await order({ p_gift_note: 'Surprise' })
  assert.deepEqual([o.gift_fee, (await shopper('order_detail', { p_order: o.order_id })).gift_note], [0, null])
  await fails(order({ p_gift: true, p_gift_note: 'x'.repeat(201) }), 'GIFT_NOTE_LONG')
})

test('the picker packing a gift sees it and the note', async () => {
  const o = await order({ p_gift: true, p_gift_note: 'With love' })
  // Only this order on the picker: the earlier test orders move on as packed.
  await sql(`update orders set status = 'packed' where id <> $1 and status in ('confirmed', 'picking')`, [o.order_id])
  await sql(`update orders set picker_id = $1, picker_assigned_at = now() where id = $2`, [staffId, o.order_id])
  const me = await staff('floor_me')
  assert.equal(me.order.id, o.order_id)
  assert.deepEqual([me.order.gift, me.order.gift_note], [true, 'With love'])
})

test('the gift wrap is a Vestra service line on the invoice', async () => {
  const o = await order({ p_gift: true })
  await sql(`update orders set status = 'delivered', delivered_at = now() where id = $1`, [o.order_id])
  const inv = await shopper('order_invoice', { p_order: o.order_id })
  const line = inv.services.items.find((i) => i.title === 'Gift wrap')
  assert.equal(line.amount, 4900)
  assert.ok((await sql(`select 1 from order_invoices where order_id = $1 and seller = 'vestra'`, [o.order_id])).length === 1)
})
