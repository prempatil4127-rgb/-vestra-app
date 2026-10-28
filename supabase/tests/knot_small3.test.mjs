// Non-returnable pieces, exchange and delete reasons, the WhatsApp support setting.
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

const STORE = { p_lat: 18.5590, p_lng: 73.7868 }
const DROP = { p_lat: 18.562, p_lng: 73.79 }
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const oviId = await user('919811101501')
const ovi = as(oviId)
const sku = async (title, size) => (await sql(`select s.id, s.barcode, s.product_id from skus s join products p on p.id = s.product_id
  where p.title = $1 and s.size = $2`, [title, size]))[0]

let bag = 1500
async function deliver(order, barcodes, returned = []) {
  const code = `B-${++bag}`
  await rider('rider_accept', { p_order: order })
  await staff('floor_start', { p_order: order })
  await staff('floor_pack', { p_order: order, p_scanned: barcodes, p_bag: code })
  await rider('rider_pickup', { p_order: order, p_code: code })
  await rider('rider_arrived', { p_order: order, ...DROP })
  if (returned.length) await rider('rider_start_tryon', { p_order: order })
  return rider('rider_finalize', { p_order: order, p_returned: returned })
}
async function finish(order) {
  await rider('dev_pay_door', { p_order: order }).catch(() => {})
  const [{ otp }] = await sql('select otp from deliveries where order_id = $1', [order])
  await rider('rider_complete', { p_order: order, p_otp: otp })
  await rider('rider_back_at_store', STORE)
}

let s, m, address
test('a no-returns piece says so, and can\'t be handed back at the door', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  s = await sku('Satin Slip Dress', 'S'), m = await sku('Satin Slip Dress', 'M')
  await sql('update products set no_returns = true where id = $1', [s.product_id])
  assert.equal((await ovi('product_detail', { p_product: s.product_id, p_store: null })).no_returns, true)
  address = await ovi('save_address', { p: { lat: 18.562, lng: 73.79, flat: '3E' } })
  const o = (await ovi('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: true, p_payment: 'online',
    p_items: [{ sku_id: s.id, qty: 1 }] })).order_id
  await ovi('dev_pay', { p_order: o })
  const [line] = await sql('select id from order_items where order_id = $1', [o])
  assert.equal((await ovi('order_detail', { p_order: o })).items[0].no_returns, true)
  await fails(deliver(o, [s.barcode], [{ order_item_id: line.id, qty: 1 }]), 'NO_RETURN')
  await rider('rider_finalize', { p_order: o, p_returned: [] })
  await finish(o)
  await fails(ovi('request_return', { p_order: o, p_items: [{ order_item_id: line.id, qty: 1 }], p_reason: 'Too big' }), 'NO_RETURN')
  await fails(ovi('request_exchange', { p_order: o, p_order_item: line.id, p_sku: m.id }), 'NO_RETURN')
  await sql('update products set no_returns = false where id = $1', [s.product_id])
})

test('an exchange keeps its reason for the brand', async () => {
  const o = (await ovi('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: s.id, qty: 1 }] })).order_id
  await deliver(o, [s.barcode])
  await finish(o)
  const [line] = await sql('select id from order_items where order_id = $1', [o])
  await ovi('request_exchange', { p_order: o, p_order_item: line.id, p_sku: m.id, p_reason: 'Too tight' })
  const [r] = await sql('select reason from returns where order_id = $1', [o])
  assert.match(r.reason, /^Exchange for .+ M: Too tight$/)
})

test('a deleted account leaves only its reason, and the WhatsApp number is a public setting', async () => {
  const pia = as(await user('919811101502'))
  await pia('delete_my_account', { p_reason: 'Too few brands' })
  assert.deepEqual((await sql('select reason from account_deletions')).map((r) => r.reason), ['Too few brands'])
  assert.equal((await ovi('me', {})).settings.whatsapp_support, null)
})
