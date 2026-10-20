// Inventory screens carry each item's main catalog photo: stock, pick lists, counts and the console's demand list.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const customer = as(await user('919811100096'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
// An item whose product has photos, and the one shown first.
const [item] = await sql(`select s.id, s.sku_code, p.id as product_id,
                                 (select file_path from product_images i where i.product_id = p.id order by sort limit 1) as photo
                          from skus s join products p on p.id = s.product_id join inventory v on v.sku_id = s.id and v.store_id = $1
                          where exists (select 1 from product_images i where i.product_id = p.id) and v.on_hand > 2
                          order by s.sku_code limit 1`, [baner.id])

test('the stock list, and so moves, put-away and low stock, shows the photo', async () => {
  assert.ok(item?.photo, 'the seed has products with photos')
  const [row] = await manager('store_stock', { p_query: item.sku_code })
  assert.equal(row.image, item.photo)
  assert.ok(row.category_slug)
})

test('pick lists and counts show it, and an item with no photo comes back without one', async () => {
  const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '6F' } })
  const { order_id } = await customer('place_order', { p_address: address.id, p_items: [{ sku_id: item.id, qty: 1 }],
                                                        p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  const [{ items }] = await sql('select _store_items_json($1, $2) as items', [order_id, baner.id])
  assert.equal(items[0].image, item.photo)

  const [task] = (await manager('store_counts')).to_count
  const started = await manager('store_count_start', { p_task: task.id })
  assert.ok(started.items.every((i) => 'image' in i))

  const report = await admin('ops_inventory_report', { p_days: 30 })
  const asked = report.stores.find((s) => s.id === baner.id).demand.find((d) => d.sku_id === item.id)
  assert.equal(asked.image, item.photo)

  await sql('delete from product_images where product_id = $1', [item.product_id])
  assert.equal((await manager('store_stock', { p_query: item.sku_code }))[0].image, null)
})
