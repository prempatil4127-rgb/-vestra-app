// Keep all / keep a few at the door, and product reactions.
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
const juhi = as(await user('919811101101'))
const kiran = as(await user('919811101102'))
const sku = async (title, size) => (await sql(`select s.id, s.barcode, s.product_id from skus s join products p on p.id = s.product_id
  where p.title = $1 and s.size = $2`, [title, size]))[0]

test('the shopper picks what goes back on their phone; the rider sees it and settles', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  const address = await juhi('save_address', { p: { lat: 18.562, lng: 73.79, flat: '5H' } })
  const dress = await sku('Satin Slip Dress', 'S'), top = await sku('Sequin Party Top', 'S')
  const placed = await juhi('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: true, p_payment: 'online',
    p_items: [{ sku_id: dress.id, qty: 1 }, { sku_id: top.id, qty: 1 }] })
  const o = placed.order_id
  await juhi('dev_pay', { p_order: o })
  const lines = await sql(`select i.id, i.sku_id from order_items i where i.order_id = $1`, [o])
  const dressLine = lines.find((l) => l.sku_id === dress.id).id

  await fails(juhi('door_choose', { p_order: o, p_returned: [] }), 'NOT_TRYING_ON')
  await rider('rider_accept', { p_order: o })
  await staff('floor_start', { p_order: o })
  await staff('floor_pack', { p_order: o, p_scanned: [dress.barcode, top.barcode], p_bag: 'B-1101' })
  await rider('rider_pickup', { p_order: o, p_code: 'B-1101' })
  await rider('rider_arrived', { p_order: o, ...DROP })
  await rider('rider_start_tryon', { p_order: o })

  await fails(kiran('door_choose', { p_order: o, p_returned: [] }), 'NOT_TRYING_ON')
  await fails(juhi('door_choose', { p_order: o, p_returned: [{ order_item_id: dressLine, qty: 2 }] }), 'BAD_CHOICE')
  await fails(juhi('door_choose', { p_order: o, p_returned: [{ order_item_id: crypto.randomUUID(), qty: 1 }] }), 'BAD_CHOICE')
  assert.deepEqual((await juhi('door_choose', { p_order: o, p_returned: [] })).door_choice, [], 'keep everything')
  const detail = await juhi('door_choose', { p_order: o, p_returned: [{ order_item_id: dressLine, qty: 1 }] })
  assert.deepEqual(detail.door_choice, [{ order_item_id: dressLine, qty: 1 }], 'changed their mind')
  const job = (await rider('rider_jobs', {})).active.find((j) => j.order_id === o)
  assert.deepEqual(job.door_choice, [{ order_item_id: dressLine, qty: 1 }])

  await rider('rider_finalize', { p_order: o, p_returned: job.door_choice })
  await fails(juhi('door_choose', { p_order: o, p_returned: [] }), 'ALREADY_SETTLED')
})

test('reactions: one per shopper per product, switch or take it off, counts for everyone', async () => {
  const { product_id: p } = await sku('Satin Slip Dress', 'M')
  assert.deepEqual(await juhi('react', { p_product: p, p_kind: 'fire' }), { counts: { fire: 1 }, mine: 'fire' })
  assert.deepEqual(await kiran('react', { p_product: p, p_kind: 'fire' }), { counts: { fire: 2 }, mine: 'fire' })
  assert.deepEqual(await juhi('react', { p_product: p, p_kind: 'heart' }), { counts: { fire: 1, heart: 1 }, mine: 'heart' })
  assert.deepEqual(await juhi('react', { p_product: p, p_kind: 'heart' }), { counts: { fire: 1 }, mine: null }, 'same again takes it off')
  await fails(juhi('react', { p_product: p, p_kind: 'angry' }), 'BAD_REACTION')
  const shown = await kiran('product_detail', { p_product: p, p_store: null })
  assert.deepEqual(shown.reactions, { counts: { fire: 1 }, mine: 'fire' })
})
