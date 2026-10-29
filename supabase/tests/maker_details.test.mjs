// Who made it, packed it and imported it, and where: saved by the brand, required before review, shown to shoppers.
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

const brand = as(await user('919000000006'))
const admin = as(await user('919000000001'))
const shopper = as(await user('919811100261'))
const MAKER = 'Kesari Studio Pvt. Ltd., 12 Laxmi Road, Pune 411030'
const product = (extra) => ({
  title: 'Mul Cotton Kurta', category_slug: 'women-tops', gender: 'women',
  skus: [{ size: 'M', colour: 'Indigo', colour_hex: '#2B3A67', mrp: 149900, price: 119900 }], ...extra,
})

test('a draft without a manufacturer saves, but can\'t go to review', async () => {
  const p = await brand('brand_save_product', { p: product() })
  assert.equal(p.country_of_origin, 'India', 'made in India unless the brand says otherwise')
  assert.equal(p.manufacturer, null)
  await fails(brand('brand_submit_product', { p_product: p.id }), 'NEED_MAKER')

  const saved = await brand('brand_save_product', { p: product({ id: p.id, manufacturer: MAKER, packer: MAKER, skus: p.skus }) })
  assert.equal(saved.manufacturer, MAKER)
  assert.equal((await brand('brand_submit_product', { p_product: p.id })).status, 'in_review')
})

test('made abroad needs the importer too', async () => {
  const p = await brand('brand_save_product', { p: product({ title: 'Linen Shirt Dress', country_of_origin: 'Bangladesh', manufacturer: 'Dhaka Weaves Ltd., Dhaka 1207' }) })
  await fails(brand('brand_submit_product', { p_product: p.id }), 'NEED_IMPORTER')
  await brand('brand_save_product', { p: product({ id: p.id, title: 'Linen Shirt Dress', country_of_origin: 'Bangladesh',
    manufacturer: 'Dhaka Weaves Ltd., Dhaka 1207', importer: MAKER, skus: p.skus }) })
  assert.equal((await brand('brand_submit_product', { p_product: p.id })).status, 'in_review')
})

test('too long a name and address is refused', async () => {
  await fails(brand('brand_save_product', { p: product({ title: 'Long Maker Top', manufacturer: 'x'.repeat(401) }) }), 'BAD_MAKER')
})

test('the bulk upload takes the same columns', async () => {
  const r = await brand('brand_bulk_import', { p_rows: [{ title: 'Block Print Stole', category_slug: 'women-tops', size: 'Free',
    colour: 'Red', mrp: '899', price: '699', manufacturer: MAKER, country_of_origin: 'India' }] })
  assert.equal(r.ok, true)
  const made = (await brand('brand_products', { p_status: 'draft' })).find((p) => p.title === 'Block Print Stole')
  assert.equal(made.manufacturer, MAKER)
})

test('shoppers see where it was made and who made it', async () => {
  const [p] = await sql(`select id from products where title = 'Mul Cotton Kurta'`)
  await admin('ops_review_product', { p_product: p.id, p_approve: true })
  const d = await shopper('product_detail', { p_product: p.id })
  assert.deepEqual(d.origin, { country: 'India', manufacturer: MAKER, packer: MAKER, importer: null })
})
