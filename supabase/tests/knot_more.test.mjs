// Knot batch 2: brands page, collections, notification settings, style quiz, maintenance / minimum app build.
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

const hemaId = await user('919811101001')
const hema = as(hemaId)
const ira = as(await user('919811101002'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [dress] = await sql(`select p.id, p.brand_id from products p where p.title = 'Satin Slip Dress'`)
const [liner] = await sql(`select id from products where title = 'Liquid Eyeliner'`)

test('the brands page lists approved brands with pieces in stock here, A to Z', async () => {
  const brands = await hema('shop_brands', { p_store: baner.id })
  assert.ok(brands.length > 0)
  const names = brands.map((b) => b.name)
  assert.deepEqual(names, [...names].sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase())))
  assert.ok(brands.find((b) => b.id === dress.brand_id).pieces >= 1)
  await sql(`update brands set status = 'suspended' where id = $1`, [dress.brand_id])
  assert.equal((await hema('shop_brands', { p_store: baner.id })).some((b) => b.id === dress.brand_id), false)
  await sql(`update brands set status = 'approved' where id = $1`, [dress.brand_id])
})

test('collections: make one with a piece, add and remove pieces, rename, delete; only your own', async () => {
  let list = await hema('collection_create', { p_name: '  Goa trip ', p_product: dress.id })
  assert.equal(list.length, 1)
  const goa = list[0]
  assert.deepEqual([goa.name, goa.product_ids], ['Goa trip', [dress.id]])
  assert.ok(goa.cover, 'the cover is the newest piece\'s photo')

  assert.equal(await hema('collection_toggle', { p_collection: goa.id, p_product: liner.id }), true)
  assert.deepEqual((await hema('my_collections', {}))[0].product_ids, [liner.id, dress.id], 'newest first')
  assert.equal(await hema('collection_toggle', { p_collection: goa.id, p_product: liner.id }), false)

  await fails(hema('collection_create', { p_name: '   ' }), 'BAD_NAME')
  await fails(hema('collection_rename', { p_collection: goa.id, p_name: 'x'.repeat(41) }), 'BAD_NAME')
  assert.equal((await hema('collection_rename', { p_collection: goa.id, p_name: 'Goa 2026' }))[0].name, 'Goa 2026')

  await fails(ira('collection_toggle', { p_collection: goa.id, p_product: liner.id }), 'COLLECTION_NOT_FOUND')
  await fails(ira('collection_delete', { p_collection: goa.id }), 'COLLECTION_NOT_FOUND')
  assert.deepEqual(await ira('my_collections', {}), [])

  assert.deepEqual(await hema('collection_delete', { p_collection: goa.id }), [])
  assert.equal((await sql('select count(*)::int as n from collection_items'))[0].n, 0)
})

test('switched-off alerts are not sent; order messages can\'t be switched off', async () => {
  const notes = async (kind) => (await sql('select count(*)::int as n from notifications where user_id = $1 and kind = $2',
    [hemaId, kind]))[0].n
  assert.deepEqual(await hema('set_alert', { p_kind: 'price_drop', p_on: false }), ['price_drop'])
  assert.deepEqual(await hema('set_alert', { p_kind: 'price_drop', p_on: false }), ['price_drop'], 'no duplicates')
  await sql(`select _notify($1, 'price_drop', 'Price drop', 'Cheaper now')`, [hemaId])
  await sql(`select _notify($1, 'back_in_stock', 'Back', 'In stock')`, [hemaId])
  assert.deepEqual([await notes('price_drop'), await notes('back_in_stock')], [0, 1])
  await fails(hema('set_alert', { p_kind: 'order_confirmed', p_on: false }), 'ALERT_FIXED')
  assert.deepEqual(await hema('set_alert', { p_kind: 'price_drop', p_on: true }), [])
  await sql(`select _notify($1, 'price_drop', 'Price drop', 'Cheaper now')`, [hemaId])
  assert.equal(await notes('price_drop'), 1)
  assert.deepEqual((await hema('me', {})).muted_alerts, [])
})

test('the style quiz saves who you shop for and your vibes', async () => {
  assert.equal((await hema('me', {})).shop_for, null, 'not asked yet')
  const me = await hema('set_style', { p_shop_for: 'women', p_vibes: ['party', 'work'] })
  assert.deepEqual([me.shop_for, me.vibes], ['women', ['party', 'work']])
  await fails(hema('set_style', { p_shop_for: 'kids' }), 'BAD_STYLE')
  await fails(hema('set_style', { p_shop_for: 'all', p_vibes: ['Party!'] }), 'BAD_STYLE')
  assert.deepEqual((await hema('set_style', { p_shop_for: 'all' })).vibes, [])
})

test('maintenance and the minimum app build reach the app as public settings', async () => {
  const s = (await hema('me', {})).settings
  assert.deepEqual([s.maintenance, s.min_app_build], [false, 0])
  assert.match(s.maintenance_message, /Back in a few minutes/)
})
