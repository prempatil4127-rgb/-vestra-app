// Sponsored products (migration 171): ops sponsor a product or brand for some days; page one of browse and search
// lists gets at most one "sponsored" card in every six, only relevant and in stock, never hiding an organic card.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { browseArgs } from '../functions/_shared/stylist.ts'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const me = as(await user('919811190001'))
const home = await me('save_address', { p: { lat: 18.562, lng: 73.79, flat: '9C' } })
const store = home.store_id
const [{ today, tomorrow, yesterday }] = await sql(`select _ist_day()::text as today, (_ist_day() + 1)::text as tomorrow,
                                                         (_ist_day() - 1)::text as yesterday`)
const [{ other }] = await sql('select id as other from stores where id <> $1 limit 1', [store])
const browse = (args = {}) => me('browse', { p_store: store, p_limit: 60, ...args })
const organic = (args = {}) => service('_browse', { p_store: store, p_limit: 60, ...args })
const ads = (cards) => cards.filter((c) => c.sponsored)
const ids = (cards) => cards.map((c) => c.id)
const sponsor = (args) => admin('ops_sponsored_save', { p_from: today, p_to: today, ...args })
const clear = () => sql('delete from sponsored')

const beauty = await organic({ p_category: 'beauty' })
assert.ok(beauty.length >= 6, 'enough beauty pieces to test with')
const last = beauty.at(-1)  // the organic card furthest down the page
const [homeItem] = await organic({ p_category: 'home' })

test('only ops list, save and delete sponsorships; bad ones are refused', async () => {
  await fails(me('ops_sponsored_save', { p_product: last.id, p_from: today, p_to: today }), 'NOT_ALLOWED')
  await fails(me('ops_sponsored'), 'NOT_ALLOWED')
  await fails(me('ops_sponsored_delete', { p_id: last.id }), 'NOT_ALLOWED')
  await assert.rejects(me('_sponsor_ids', { p_store: store }), 'helpers are not a customer API')
  const [{ brand_id: brand }] = await sql('select brand_id from products where id = $1', [last.id])
  await fails(sponsor({}), 'SPONSOR_TARGET')
  await fails(sponsor({ p_product: last.id, p_brand: brand }), 'SPONSOR_TARGET')
  await fails(sponsor({ p_product: last.id, p_from: today, p_to: yesterday }), 'BAD_DATES')
  await fails(sponsor({ p_product: last.id, p_weight: 0 }), 'BAD_WEIGHT')
  await fails(sponsor({ p_product: last.id, p_store_ids: [home.id] }), 'STORE_NOT_FOUND')
  const list = await sponsor({ p_product: last.id, p_weight: 5 })
  assert.equal(list.length, 1)
  assert.equal(list[0].product_title, last.title)
  assert.equal(list[0].running, true)
  const edited = await admin('ops_sponsored_save', { p_id: list[0].id, p_product: last.id, p_from: tomorrow, p_to: tomorrow })
  assert.equal(edited[0].running, false)
  assert.deepEqual(await admin('ops_sponsored_delete', { p_id: list[0].id }), [])
  await fails(admin('ops_sponsored_delete', { p_id: list[0].id }), 'NOT_FOUND')
})

test('a sponsored product moves up to the first card, labelled, and no organic card is lost', async () => {
  await clear()
  assert.equal(ads(await browse({ p_category: 'beauty' })).length, 0, 'nothing sponsored, nothing labelled')
  await sponsor({ p_product: last.id })
  const page = await browse({ p_category: 'beauty' })
  assert.equal(page[0].id, last.id)
  assert.equal(page[0].sponsored, true)
  assert.equal(page.length, beauty.length, 'moved up, not added twice')
  assert.deepEqual(new Set(ids(page)), new Set(ids(beauty)), 'every organic card is still there')
  assert.equal(ads(page).length, 1)
  // Not on sorted lists, brand pages, later pages or lists of given ids.
  assert.equal(ads(await browse({ p_category: 'beauty', p_sort: 'price_low' })).length, 0)
  assert.equal(ads(await browse({ p_brand: (await sql('select brand_id from products where id = $1', [last.id]))[0].brand_id })).length, 0)
  assert.equal(ads(await browse({ p_category: 'beauty', p_offset: 1 })).length, 0)
  assert.equal(ads(await browse({ p_ids: [last.id] })).length, 0)
})

test('irrelevant or out-of-stock products are not shown', async () => {
  await clear()
  await sponsor({ p_product: homeItem.id })
  const page = await browse({ p_category: 'beauty' })
  assert.equal(ads(page).length, 0, 'a home piece is not an ad on the beauty page')
  assert.ok(!ids(page).includes(homeItem.id))
  await clear()
  await sponsor({ p_product: last.id })
  await sql(`update inventory set reserved = on_hand
             where store_id = $1 and sku_id in (select id from skus where product_id = $2)`, [store, last.id])
  assert.equal(ads(await browse({ p_category: 'beauty' })).length, 0, 'out of stock here')
  await sql(`update inventory set reserved = 0
             where store_id = $1 and sku_id in (select id from skus where product_id = $2)`, [store, last.id])
})

test('only on the sponsored days and at the chosen stores', async () => {
  await clear()
  await sponsor({ p_product: last.id, p_from: tomorrow, p_to: tomorrow })
  assert.equal(ads(await browse({ p_category: 'beauty' })).length, 0, 'not started')
  await clear()
  await sponsor({ p_product: last.id, p_from: yesterday, p_to: yesterday })
  assert.equal(ads(await browse({ p_category: 'beauty' })).length, 0, 'over')
  await clear()
  await sponsor({ p_product: last.id, p_store_ids: [other] })
  assert.equal(ads(await browse({ p_category: 'beauty' })).length, 0, 'another store only')
  await clear()
  await sponsor({ p_product: last.id, p_from: yesterday, p_to: tomorrow, p_store_ids: [store] })
  assert.equal(ads(await browse({ p_category: 'beauty' }))[0]?.id, last.id, 'running here today')
})

test('at most one sponsored card in every six', async () => {
  await clear()
  for (const b of await sql(`select id from brands`)) await sponsor({ p_brand: b.id })
  for (const limit of [1, 5, 6, 7, 12, 30, 60]) {
    const page = await browse({ p_limit: limit })
    const at = page.map((c, i) => (c.sponsored ? i : -1)).filter((i) => i >= 0)
    assert.equal(at[0], 0, `limit ${limit}: the first card is an ad`)
    if (limit >= 12) assert.ok(at.length >= 2, `limit ${limit}: more than one ad on a long page`)
    assert.ok(at.length <= Math.ceil(Math.min(limit, page.length) / 6), `limit ${limit}: ${at.length} ads`)
    for (let i = 1; i < at.length; i++) assert.ok(at[i] - at[i - 1] >= 6, `limit ${limit}: ads ${at} too close`)
    const plain = await organic({ p_limit: limit })
    assert.ok(ids(plain).every((id) => ids(page).includes(id)), `limit ${limit}: no organic card lost`)
    assert.equal(new Set(ids(page)).size, page.length, `limit ${limit}: no card twice`)
  }
})

test('search: a sponsored match moves up; a sponsored non-match is not shown', async () => {
  await clear()
  const search = (q) => me('search_products', { p_store: store, p_query: q, p_log: false })
  const plain = (await search('Glow Ritual')).results
  assert.ok(plain.length >= 3)
  const pick = plain.at(-1)
  await sponsor({ p_product: pick.id })
  const got = (await search('Glow Ritual')).results
  assert.equal(got[0].id, pick.id)
  assert.equal(got[0].sponsored, true)
  assert.deepEqual(new Set(ids(got)), new Set(ids(plain)))
  const other = (await search('kurta')).results
  assert.ok(other.length > 0)
  assert.equal(ads(other).length, 0, 'a lipstick brand is not an ad for kurtas')
})

test('no ads where p_ads is false: the stylist never shows one', async () => {
  await clear()
  for (const b of await sql(`select id from brands`)) await sponsor({ p_brand: b.id })
  assert.ok(ads(await browse({ p_category: 'beauty' })).length > 0, 'ads by default')
  assert.equal(ads(await browse({ p_category: 'beauty', p_ads: false })).length, 0)
  const picks = await me('browse', browseArgs(store, { category: 'beauty' }))
  assert.ok(picks.length > 0)
  assert.equal(ads(picks).length, 0, 'the stylist passes p_ads: false')
})
