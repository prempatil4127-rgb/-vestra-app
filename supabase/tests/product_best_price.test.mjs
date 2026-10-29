// The product page shows what each size costs with the shopper's best coupon, the same price the cards show.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const rajId = await user('919811102001')
const raj = as(rajId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)

test('each size carries the best coupon price, matching the product card', async () => {
  const [product] = await sql(`select p.id from products p join skus s on s.product_id = p.id
    where p.status = 'live' group by p.id order by max(s.price) desc limit 1`)
  const detail = await raj('product_detail', { p_product: product.id, p_store: baner.id })
  for (const s of detail.skus) {
    const [{ best }] = await sql('select _best_price($1, $2) as best', [rajId, s.price])
    assert.deepEqual(s.best, best, `size ${s.size}`)
  }
  assert.ok(detail.skus.some((s) => s.best), 'a seeded coupon applies to the priciest product')

  const [card] = await raj('browse', { p_store: baner.id, p_ids: [product.id] })
  const cheapest = detail.skus.reduce((a, b) => (a.price <= b.price ? a : b))
  assert.deepEqual(card.best, cheapest.best, 'the card shows the price the page starts from')
})
