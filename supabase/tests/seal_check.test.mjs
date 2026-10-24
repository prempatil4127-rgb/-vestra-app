// The dock checks a scanned seal before letting a truck in: yes or no, never the seal itself, and only at its store.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const code = (p) => p.then(() => 'OK', (e) => e.message)

const admin = as(await user('919000000001'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [hjw] = await sql(`select id from stores where code = 'PNQ-HJW-01'`)
const [item] = await sql(`select s.id, p.brand_id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
await admin('ops_store_add_person', { p_store: hjw.id, p_phone: '9811400301', p_role: 'store_staff', p_name: 'Hinjewadi Staff' })
const staff = as(await user('919000000003'))
const otherStore = as(await user('919811400301'))
const customer = as(await user('919811400302'))

test('a scanned seal is checked: right is yes, wrong is no, at its own store only', async () => {
  const t = await admin('ops_dispatch_truck', { p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 2 }],
    p_truck_plate: 'MH12SC1', p_driver_name: 'Ravi', p_driver_phone: '9811000003', p_seal_barcode: 'SEAL-A1' })
  assert.equal(await staff('picker_check_seal', { p_shipment: t.id, p_seal: ' seal-a1 ' }), true)
  assert.equal(await staff('picker_check_seal', { p_shipment: t.id, p_seal: 'SEAL-B2' }), false)
  assert.equal(await code(otherStore('picker_check_seal', { p_shipment: t.id, p_seal: 'SEAL-A1' })), 'SHIPMENT_NOT_FOUND')
  assert.notEqual(await code(customer('picker_check_seal', { p_shipment: t.id, p_seal: 'SEAL-A1' })), 'OK')
})
