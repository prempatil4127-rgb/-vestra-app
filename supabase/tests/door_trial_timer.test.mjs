// Try at the door: the rider's countdown runs from when try-on started, for the minutes set in Console.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const riderId = await user('919000000004')
const rider = as(riderId)
const nisha = as(await user('919811102201'))
const [item] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const address = await nisha('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3C' } })

// An order this rider has brought to the door, with try-on started the way rider_start_tryon starts it.
const order = (await nisha('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }], p_mode: 'rider',
                                            p_try_at_door: false, p_payment: 'pay_at_door' })).order_id
await sql(`update orders set try_at_door = true where id = $1`, [order])
await sql(`update deliveries set rider_id = $2, status = 'arrived', arrived_at = now() where order_id = $1`, [order, riderId])
const job = async () => (await rider('rider_jobs', {})).active.find((j) => j.order_id === order)

test('before try-on starts, the rider sees the minutes from Console and no end time', async () => {
  await sql(`update app_config set value = '12' where key = 'try_at_door_wait_min'`)
  const j = await job()
  assert.deepEqual([j.tryon_minutes, j.tryon_ends_at], [12, null])
})

test('once try-on starts, it ends that many minutes later, whenever the app asks', async () => {
  const [{ status }] = await sql('select status from orders where id = $1', [order])
  await sql(`select _set_status($1, array[$2]::order_status[], 'trying_on')`, [order, status])
  const [{ started }] = await sql(`select max(created_at) as started from audit_logs
    where table_name = 'orders' and action = 'status' and row_id = $1::text and after ->> 'status' = 'trying_on'`, [order])
  const ends = new Date((await job()).tryon_ends_at)
  assert.equal(ends - new Date(started), 12 * 60e3)
  assert.equal(new Date((await job()).tryon_ends_at).getTime(), ends.getTime(), 'asking again doesn\'t restart it')
})
