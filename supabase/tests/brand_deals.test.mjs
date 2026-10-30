// Each brand says its biggest discount on pieces in stock at the shopper's store.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const [{ id }] = await sql(`insert into auth.users (phone) values ('919811100291') returning id`)
const shopper = (fn, args) => rpc(db, { role: 'authenticated', sub: id }, fn, args)
const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)

test('a brand shows its biggest discount, rounded down to a whole percent', async () => {
  const kesari = (await shopper('shop_brands', { p_store: store })).find((b) => b.name === 'Kesari Studio')
  const [{ off }] = await sql(`select floor(max((s.mrp - s.price) * 100.0 / s.mrp))::int as off
    from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id
    join inventory v on v.sku_id = s.id and v.store_id = $1 and v.on_hand - v.reserved > 0
    where b.name = 'Kesari Studio' and p.status = 'live' and s.is_active`, [store])
  assert.ok(off > 0)
  assert.equal(kesari.off, off)
})

test('no discount means 0', async () => {
  await sql(`update skus s set mrp = s.price from products p join brands b on b.id = p.brand_id
             where p.id = s.product_id and b.name = 'Kesari Studio'`)
  const kesari = (await shopper('shop_brands', { p_store: store })).find((b) => b.name === 'Kesari Studio')
  assert.equal(kesari.off, 0)
})
