// Colour and occasion filters, and the list of colours and occasions the filter sheet offers.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const [{ id }] = (await db.query(`insert into auth.users (phone) values ('919811100272') returning id`)).rows
const shopper = (fn, args) => rpc(db, { role: 'authenticated', sub: id }, fn, args)
const [{ id: store }] = (await db.query(`select id from stores where code = 'PNQ-BAN-01'`)).rows
const titles = async (args) => (await shopper('browse', { p_store: store, p_limit: 100, ...args })).map((p) => p.title)

test('the filter sheet gets the colours and occasions on live products', async () => {
  const f = await shopper('shop_facets')
  assert.ok(f.colours.length > 0 && f.colours.length <= 24, 'the most common colours, up to 24')
  for (const c of f.colours) assert.match(c.hex, /^#[0-9A-F]{6}$/i, c.name)
  assert.equal(new Set(f.colours.map((c) => c.name.toLowerCase())).size, f.colours.length, 'each colour once')
  assert.ok(f.colours.every((c) => !/^[0-9]/.test(c.name)), 'no sizes like 30 ml')
  assert.ok(f.occasions.includes('party'))
})

test('a colour filter keeps pieces sold in that colour, whatever the case', async () => {
  assert.deepEqual(await titles({ p_colours: ['WINE'] }), ['Satin Slip Dress'])
  const two = await titles({ p_colours: ['wine', 'indigo'] })
  assert.ok(two.length > 1 && two.includes('Satin Slip Dress'))
})

test('an occasion filter keeps pieces tagged with any of them', async () => {
  const all = await titles({})
  const party = await titles({ p_occasions: ['party'] })
  assert.ok(party.length > 0 && party.length < all.length)
  const both = await titles({ p_occasions: ['party', 'work'] })
  assert.ok(both.length >= party.length)
})

test('no colours or occasions means no filter', async () => {
  assert.equal((await titles({ p_colours: [], p_occasions: [] })).length, (await titles({})).length)
})
