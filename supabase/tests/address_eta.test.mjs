// A saved address tells the app both delivery times: the quick Express one and the catalogue one an order really gets.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const [{ id }] = (await db.query(`insert into auth.users (phone) values ('919811100181') returning id`)).rows
const customer = (fn, args) => rpc(db, { role: 'authenticated', sub: id }, fn, args)

test('a saved address carries the Express and the catalogue delivery time', async () => {
  await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '8H' } })
  const [a] = await customer('my_addresses')
  assert.equal(a.eta_min, 12)
  assert.ok(a.catalog_eta_min > a.eta_min, `catalogue ${a.catalog_eta_min} should be slower than Express ${a.eta_min}`)
})
