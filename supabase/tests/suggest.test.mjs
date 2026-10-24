// Product suggestions: similar items on the product page, and what shoppers buy together (product page and bag).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const shopper = as(await user('919811100501'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const product = async (title) => (await sql('select id from products where title = $1', [title]))[0].id
const stocked = async (title) => (await sql(`select s.id from skus s join products p on p.id = s.product_id
  join inventory v on v.sku_id = s.id and v.store_id = $2 where p.title = $1 and v.on_hand - v.reserved > 0 limit 1`,
  [title, baner.id]))[0].id
const titles = (cards) => cards.map((c) => c.title)

test('similar items share the category and gender, and never repeat the item itself', async () => {
  const dress = await product('Satin Slip Dress')
  const { similar } = await shopper('suggest', { p_store: baner.id, p_products: [dress] })
  assert.ok(titles(similar).includes('Tiered Midi Dress'))
  assert.ok(!titles(similar).includes('Satin Slip Dress'))
  const [{ slug }] = await sql('select c.slug from products p join categories c on c.id = p.category_id where p.id = $1', [dress])
  assert.ok(similar.every((c) => c.category === slug))
  assert.ok('best' in similar[0], 'cards are the shop\'s own cards')
})

test('"together" suggests other categories: first what shoppers ordered alongside, then the same occasion', async () => {
  const dress = await product('Satin Slip Dress')
  let { together } = await shopper('suggest', { p_store: baner.id, p_products: [dress] })
  const [{ slug }] = await sql('select c.slug from products p join categories c on c.id = p.category_id where p.id = $1', [dress])
  assert.ok(together.every((c) => c.category !== slug))
  assert.ok(titles(together).includes('Liquid Eyeliner'), 'a party item for a party dress')
  assert.ok(!titles(together).includes('Sunscreen Gel SPF 50'), 'no shared occasion and never bought together yet')

  const address = await shopper('save_address', { p: { lat: 18.562, lng: 73.79, flat: '5C' } })
  await shopper('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: await stocked('Satin Slip Dress'), qty: 1 }, { sku_id: await stocked('Sunscreen Gel SPF 50'), qty: 1 }] })
  ;({ together } = await shopper('suggest', { p_store: baner.id, p_products: [dress] }))
  assert.ok(titles(together).includes('Sunscreen Gel SPF 50'))

  // In the bag the items already there are left out.
  const sunscreen = await product('Sunscreen Gel SPF 50')
  const bag = await shopper('suggest', { p_store: baner.id, p_products: [dress, sunscreen] })
  assert.ok(!titles(bag.together).includes('Sunscreen Gel SPF 50'))
  assert.ok(!titles(bag.similar).includes('Satin Slip Dress'))
})
