// A store paused within its hours is busy, not closed: no booking for tomorrow, and the address says it's busy.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const [{ id }] = await sql(`insert into auth.users (phone) values ('919811100251') returning id`)
const meera = (fn, args) => rpc(db, { role: 'authenticated', sub: id }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

await meera('update_profile', { p_full_name: 'Meera', p_language: 'en' })
const address = await meera('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3C' } })
const [{ store_id: store }] = await meera('my_addresses')
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Satin Slip Dress' and s.size = 'S'`)
const book = () => meera('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
  p_when_open: true, p_items: [{ sku_id: sku.id, qty: 1 }] })

test('a store paused within its hours refuses a booking for later instead of booking it for tomorrow', async () => {
  await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59', paused_at = now(), pause_reason = 'manual' where id = $1`, [store])
  const [a] = await meera('my_addresses')
  assert.equal(a.store_open, false)
  assert.equal(a.next_open_at, null, 'it is within its hours, so there is no opening time to show')
  await fails(book(), 'STORE_BUSY')
  const [{ n }] = await sql('select count(*)::int as n from orders where customer_id = $1', [id])
  assert.equal(n, 0)
})

test('a store outside its hours still takes a booking for its next opening', async () => {
  await sql(`update stores set opens_at = (now() at time zone 'Asia/Kolkata')::time + interval '1 hour',
                               closes_at = (now() at time zone 'Asia/Kolkata')::time + interval '2 hours',
                               paused_at = null, pause_reason = null where id = $1`, [store])
  const [a] = await meera('my_addresses')
  assert.equal(a.store_open, false)
  assert.ok(a.next_open_at)
  const o = await book()
  const [{ scheduled_for }] = await sql('select scheduled_for from orders where id = $1', [o.order_id])
  const minutes = (new Date(scheduled_for) - Date.now()) / 60000
  assert.ok(minutes > 55 && minutes <= 61, `booked ${minutes} min ahead, expected about 60`)
})
