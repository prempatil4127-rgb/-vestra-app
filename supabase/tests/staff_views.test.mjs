// Staff see what shoppers did in the customer app: booked orders, and why accounts were deleted.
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
const raj = as(await user('919811101801'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)

test('an order booked while the store is closed shows its time in Console and on the store board', async () => {
  await sql(`update stores set opens_at = ((now() at time zone 'Asia/Kolkata') + interval '2 hours')::time,
                               closes_at = ((now() at time zone 'Asia/Kolkata') + interval '3 hours')::time where id = $1`, [baner.id])
  const address = await raj('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2A', society: 'Green Park' } })
  const [kajal] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
  const booked = await raj('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_when_open: true, p_items: [{ sku_id: kajal.id, qty: 2 }] })

  const [row] = await admin('ops_orders', { p_query: booked.order_no })
  assert.ok(new Date(row.scheduled_for) > new Date(), 'Console list shows the booked time')
  const board = await manager('store_board', {})
  assert.deepEqual(board.booked.map((b) => [b.order_no, b.items]), [[booked.order_no, 2]], 'the store sees it coming')
  assert.equal(board.orders.length, 0, 'not on the live board yet')
})

test('Console sees why shoppers deleted their accounts; shoppers can\'t', async () => {
  const pia = as(await user('919811101802'))
  await pia('delete_my_account', { p_reason: 'Too few brands' })
  const rows = await admin('ops_account_deletions', {})
  assert.equal(rows[0].reason, 'Too few brands')
  await fails(raj('ops_account_deletions', {}), 'NOT_ALLOWED')
})
