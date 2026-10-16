// Express shelf: an all-Express bag gets the fast promise, anything else gets the full-catalog time.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const sku = async (title) => (await sql(`select s.id, p.id as product_id from skus s join products p on p.id = s.product_id
                                         where p.title = $1 order by s.size, s.colour limit 1`, [title]))[0]

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const customer = as(await user('919811100021'))
const tee = await sku('Oversized Graphic Tee')
const kajal = await sku('Smudge-proof Kajal')
const dress = await sku('Satin Slip Dress')
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)

// Inner ring: 0.5 km from the Baner store. Outer ring: about 4 km away (Pashan side).
const inner = await customer('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '11' } })
const outer = await customer('save_address', { p: { lat: 18.5320, lng: 73.8100, flat: '3B' } })
const quote = (address, items) => customer('quote_order', { p_address: address.id, p_items: items })

test('an all-Express bag gets the Express time; adding a non-Express piece slows it to the catalog time', async () => {
  let q = await quote(inner, [{ sku_id: tee.id, qty: 1 }, { sku_id: kajal.id, qty: 2 }])
  assert.equal(q.express, true)
  assert.equal(q.eta_min, 12)
  assert.ok(q.lines.every((l) => l.is_express))

  q = await quote(inner, [{ sku_id: tee.id, qty: 1 }, { sku_id: dress.id, qty: 1 }])
  assert.equal(q.express, false)
  assert.equal(q.eta_min, 45)
  assert.equal(q.express_eta_min, 12)
  assert.equal(q.catalog_eta_min, 45)
})

test('the outer ring has its own, slower Express time', async () => {
  assert.equal(outer.serviceable, true)
  assert.equal(outer.eta_min, 22)
  const q = await quote(outer, [{ sku_id: tee.id, qty: 1 }])
  assert.equal(q.express, true)
  assert.equal(q.eta_min, 22)
  const s = await customer('serviceability', { p_lat: 18.5320, p_lng: 73.8100 })
  assert.deepEqual([s.eta_min, s.catalog_eta_min], [22, 50])
})

test('an Express piece out of stock at the store loses the Express time', async () => {
  await sql(`update inventory set on_hand = 0, reserved = 0 where store_id = $1 and sku_id = $2`, [baner.id, kajal.id])
  const q = await quote(inner, [{ sku_id: tee.id, qty: 1 }, { sku_id: kajal.id, qty: 1 }])
  assert.equal(q.ok, false)
  assert.equal(q.express, false)
  const low = await manager('store_express_stock')
  assert.ok(low.low.some((l) => l.sku_id === kajal.id && l.available === 0 && l.short_by === 3))
  assert.ok(low.low.every((l) => l.store === 'PNQ-BAN-01'), 'a store sees only its own gaps')
})

test('the order remembers it was Express and promises the Express time', async () => {
  const placed = await customer('place_order', { p_address: inner.id, p_items: [{ sku_id: tee.id, qty: 1 }],
                                                 p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  const [o] = await sql(`select is_express, round(extract(epoch from eta_at - placed_at) / 60) as mins
                         from orders where id = $1`, [placed.order_id])
  assert.deepEqual([o.is_express, Number(o.mins)], [true, 12])
})

test('customers can browse just the Express shelf', async () => {
  const express = await customer('browse', { p_store: baner.id, p_express: true })
  assert.ok(express.length >= 5)
  assert.ok(express.every((p) => p.is_express))
  const all = await customer('browse', { p_store: baner.id })
  assert.ok(all.length > express.length)
  assert.equal((await customer('product_detail', { p_product: tee.product_id, p_store: baner.id })).is_express, true)
})

test('ops pick the Express shelf and set both times on a zone', async () => {
  const res = await admin('ops_set_express', { p_products: [dress.product_id], p_express: true })
  assert.equal(res.changed, 1)
  const q = await quote(inner, [{ sku_id: dress.id, qty: 1 }])
  assert.equal(q.express, true)
  await assert.rejects(manager('ops_set_express', { p_products: [dress.product_id], p_express: false }),
    (e) => e.message === 'NOT_ALLOWED')
  await assert.rejects(manager('ops_express_stock', { p_store: null }), (e) => e.message === 'NOT_ALLOWED')

  const zone = (await admin('ops_zones')).find((z) => z.store === 'PNQ-BAN-01' && z.rider_eta_min === 12)
  const saved = await admin('ops_save_zone', { p: { id: zone.id, area: JSON.stringify(zone.area), catalog_eta_min: 40 } })
  assert.equal(saved.catalog_eta_min, 40)
})
