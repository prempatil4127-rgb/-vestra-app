// Outside its store's hours, a saved address says when the store next opens; within them, it says nothing.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const [{ id }] = (await db.query(`insert into auth.users (phone) values ('919811100241') returning id`)).rows
const customer = (fn, args) => rpc(db, { role: 'authenticated', sub: id }, fn, args)
await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2A' } })
const [{ store_id: store }] = await customer('my_addresses')

test('a closed store gives the time it next opens', async () => {
  // Opens an hour from now (India time) and closes an hour after that.
  await db.query(`update stores set opens_at = (now() at time zone 'Asia/Kolkata')::time + interval '1 hour',
                                    closes_at = (now() at time zone 'Asia/Kolkata')::time + interval '2 hours'
                  where id = $1`, [store])
  const [a] = await customer('my_addresses')
  const minutes = (new Date(a.next_open_at) - Date.now()) / 60000
  assert.ok(minutes > 55 && minutes <= 61, `opens in ${minutes} min, expected about 60`)
  assert.equal(a.eta_min, 12, 'the delivery time is still there for after opening')
})

test('an open store gives no opening time', async () => {
  await db.query(`update stores set opens_at = '00:00', closes_at = '23:59:59' where id = $1`, [store])
  const [a] = await customer('my_addresses')
  assert.equal(a.next_open_at, null)
})
