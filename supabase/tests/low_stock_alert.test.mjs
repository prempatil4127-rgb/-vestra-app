// Low-stock alerts (migration 168): store_load_check tells a store's managers and assistant managers once (kind
// low_stock, data {store_id, sku_id}) when a selling piece's free stock is at or under low_stock_alert_at; at most once
// per store and SKU a day; dead stock and other stores' people are left alone; a failure never breaks the job.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const managerId = await user('919000000002') // Baner's store manager in the seed
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
await sql(`update stores set opens_at = '00:00', closes_at = '23:59:59'`)
const person = async (store, phone, role) => {
  await admin('ops_store_add_person', { p_store: store, p_phone: phone, p_role: role, p_name: role })
  return user('91' + phone)
}
const assistantId = await person(baner.id, '9811400201', 'assistant_store_manager')
const staffId = await person(baner.id, '9811400202', 'store_staff')
const otherManagerId = await person(hjw.id, '9811400203', 'assistant_store_manager') // HJW's manager seat is taken
const sku = async (title) => (await sql(`select s.id from skus s join products p on p.id = s.product_id
                                         where p.title = $1 order by s.size limit 1`, [title]))[0].id
const kajal = await sku('Smudge-proof Kajal')
const liner = await sku('Liquid Eyeliner')
// Free stock (on_hand - reserved) at Baner set to n.
const free = (id, n) => sql(`update inventory set on_hand = reserved + $3 where store_id = $1 and sku_id = $2`, [baner.id, id, n])
const alerts = async (uid, id) => (await sql(`select data from notifications where user_id = $1 and kind = 'low_stock'
                                              and data ->> 'sku_id' = $2`, [uid, id])).map((r) => r.data)
const customerId = await user('919811100290')
const customer = as(customerId)
const address = await customer('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2A' } })
await sql(`update inventory set on_hand = on_hand + 20 where sku_id = $1`, [kajal])
await customer('place_order', { p_address: address.id, p_items: [{ sku_id: kajal, qty: 1 }], p_mode: 'rider',
                                p_try_at_door: false, p_payment: 'pay_at_door' })
// The eyeliner hasn't sold at Baner for 8 days.
await sql(`update orders set placed_at = now() - interval '8 days'
           where store_id = $1 and id in (select order_id from order_items where sku_id = $2)`, [baner.id, liner])

test('above the line: nothing; bag holds are still on the shelf, so held pieces count as free', async () => {
  await free(kajal, 3)
  await service('store_load_check')
  assert.deepEqual(await alerts(managerId, kajal), [])
  // 1 free plus 2 held in someone's bag: 3 on the shelf.
  const holder = customerId
  await sql(`insert into bag_holds (user_id, store_id, sku_id, qty, expires_at) values ($1, $2, $3, 2, now() + interval '10 minutes')`,
            [holder, baner.id, kajal])
  await sql(`update inventory set reserved = reserved + 2, on_hand = reserved + 3 where store_id = $1 and sku_id = $2`,
            [baner.id, kajal])
  await service('store_load_check')
  assert.deepEqual(await alerts(managerId, kajal), [])
  await sql('delete from bag_holds where user_id = $1', [holder])
  await sql(`update inventory set reserved = reserved - 2 where store_id = $1 and sku_id = $2`, [baner.id, kajal])
})

test('at the line, a selling piece is sent once to that store\'s managers and assistant managers only', async () => {
  await free(kajal, 2)
  await service('store_load_check')
  const want = [{ store_id: baner.id, sku_id: kajal }]
  assert.deepEqual(await alerts(managerId, kajal), want)
  assert.deepEqual(await alerts(assistantId, kajal), want)
  assert.deepEqual(await alerts(staffId, kajal), [])
  assert.deepEqual(await alerts(otherManagerId, kajal), [])
  const [{ title, body }] = await sql(`select title, body from notifications where user_id = $1 and kind = 'low_stock'
                                       and data ->> 'sku_id' = $2`, [managerId, kajal])
  assert.match(title, /^Low stock: Smudge-proof Kajal, size /)
  assert.equal(body, 'Only 2 left at PNQ-BAN-01. Restock it soon.')
})

test('throttled: not again within 24 hours, even sold out; again after', async () => {
  await free(kajal, 0)
  await service('store_load_check')
  await service('store_load_check')
  assert.equal((await alerts(managerId, kajal)).length, 1)
  await sql(`update notifications set created_at = now() - interval '25 hours' where kind = 'low_stock'`)
  await service('store_load_check')
  assert.equal((await alerts(managerId, kajal)).length, 2)
  const [{ body }] = await sql(`select body from notifications where user_id = $1 and kind = 'low_stock'
                                order by created_at desc limit 1`, [managerId])
  assert.equal(body, 'Sold out at PNQ-BAN-01. Restock it soon.')
})

test('dead stock (no sale in 7 days) is left alone', async () => {
  await free(liner, 1)
  await service('store_load_check')
  assert.deepEqual(await alerts(managerId, liner), [])
})

test('the setting: a whole number 0 to 50 set by ops; a broken value never breaks the load check', async () => {
  for (const bad of [-1, 51, 1.5, 'few']) {
    await fails(admin('ops_set_config', { p_key: 'low_stock_alert_at', p_value: bad }), 'BAD_SETTING')
  }
  await fails(as(managerId)('ops_set_config', { p_key: 'low_stock_alert_at', p_value: 5 }), 'NOT_ALLOWED')
  await sql(`update app_config set value = '"lots"' where key = 'low_stock_alert_at'`)
  await assert.rejects(sql('select _low_stock_alerts()'), 'the alerts themselves fail')
  const r = await service('store_load_check')
  assert.ok('paused' in r)
  await assert.rejects(as(managerId)('store_load_check'))
})
