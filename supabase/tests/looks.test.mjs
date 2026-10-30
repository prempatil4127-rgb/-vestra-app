// Shop the look: Ops make looks, the home shows the ones with at least two pieces on sale.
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
const shopper = as(await user('919811100281'))
const id = async (title) => (await sql('select id from products where title = $1', [title]))[0].id
const looks = async () => (await shopper('storefront')).looks

test('the home gets the demo looks, pieces in order, each with a photo', async () => {
  const party = (await looks()).find((l) => l.title === 'Party, done')
  assert.deepEqual(party.product_ids, [await id('Sequin Party Top'), await id('Cropped Denim Jacket'),
    await id('Glitter Eyeshadow Stick'), await id('Matte Lip Tint')])
  assert.ok(party.image, 'falls back to the first piece\'s photo')
})

test('Ops make a look; one piece is not a look', async () => {
  const pieces = [await id('Satin Slip Dress'), await id('Liquid Eyeliner')]
  await fails(admin('ops_save_look', { p: { title: 'Date night', product_ids: pieces.slice(0, 1) } }), 'BAD_VALUE')
  await admin('ops_save_look', { p: { title: 'Date night', line: 'Satin and a sharp wing.', product_ids: pieces, sort: 5 } })
  const made = (await looks()).find((l) => l.title === 'Date night')
  assert.deepEqual(made.product_ids, pieces)
  const listed = (await admin('ops_looks')).find((l) => l.title === 'Date night')
  assert.deepEqual(listed.products.map((p) => p.title), ['Satin Slip Dress', 'Liquid Eyeliner'])
})

test('a look hides when switched off, or when fewer than two pieces are on sale', async () => {
  const brunch = (await admin('ops_looks')).find((l) => l.title === 'Weekend brunch')
  await sql(`update products set status = 'draft' where title = 'Stretch Chinos'`)
  assert.equal((await looks()).some((l) => l.title === 'Weekend brunch'), false, 'only one piece left on sale')
  await sql(`update products set status = 'live' where title = 'Stretch Chinos'`)
  await admin('ops_save_look', { p: { ...brunch, is_active: false } })
  assert.equal((await looks()).some((l) => l.title === 'Weekend brunch'), false)
})

test('only Ops make looks', async () => {
  await fails(shopper('ops_save_look', { p: { title: 'Mine', product_ids: [await id('Satin Slip Dress'), await id('Liquid Eyeliner')] } }), 'NOT_ALLOWED')
})
