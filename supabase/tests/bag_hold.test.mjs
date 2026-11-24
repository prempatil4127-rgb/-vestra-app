// Bag hold (migrations 156, 158): a saved bag holds its pieces at the shopper's store for bag_hold_min minutes.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const ashaId = await user('919811400001')
const asha = as(ashaId)
const ravi = as(await user('919811400002'))
const ashaHome = await asha('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '1' } })
const raviHome = await ravi('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '2' } })
const store = ashaHome.store_id
const skus = (await sql(`select s.id from skus s join products p on p.id = s.product_id
                         join inventory v on v.sku_id = s.id and v.store_id = $1
                         where s.is_active and p.status = 'live' order by s.id limit 7`, [store])).map((r) => r.id)
await sql('update inventory set on_hand = 10, reserved = 0 where store_id = $1 and sku_id = any ($2)', [store, skus])
const [tint] = skus
const stock = async (sku = tint) => (await sql('select on_hand, reserved from inventory where store_id = $1 and sku_id = $2', [store, sku]))[0]
const holds = async (uid = ashaId) => sql('select sku_id, qty, expires_at from bag_holds where user_id = $1 order by sku_id', [uid])
// Each test starts clean: no holds or cool-downs, and the test sizes at n pieces with nothing reserved.
const setStock = async (n) => {
  await sql('delete from bag_holds')
  await sql('delete from bag_hold_ends')
  await sql('update inventory set on_hand = $3, reserved = 0 where store_id = $1 and sku_id = any ($2)', [store, skus, n])
}
const line = (sku, qty) => ({ sku_id: sku, qty })
const order = (who, address, items) => who('place_order', {
  p_address: address.id, p_items: items, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })

test('held pieces are gone for other shoppers but still there for the holder', async () => {
  await setStock(2)
  await asha('save_bag', { p_items: [line(tint, 2)] })
  assert.deepEqual(await stock(), { on_hand: 2, reserved: 2 })

  const theirs = await ravi('quote_order', { p_address: raviHome.id, p_items: [line(tint, 1)] })
  assert.equal(theirs.ok, false)
  assert.equal(theirs.lines[0].available, 0)
  assert.equal(theirs.lines[0].status, 'out_of_stock')
  await fails(order(ravi, raviHome, [line(tint, 1)]), 'BAG_CHANGED')

  const mine = await asha('quote_order', { p_address: ashaHome.id, p_items: [line(tint, 2)] })
  assert.equal(mine.ok, true)
  assert.equal(mine.lines[0].available, 2)
})

test('the holder orders their held pieces; the hold becomes the order\'s reservation and other holds go back', async () => {
  await asha('save_bag', { p_items: [line(tint, 2), line(skus[1], 1)] })
  assert.equal((await stock(skus[1])).reserved, 1)
  const placed = await order(asha, ashaHome, [line(tint, 2)])
  assert.equal(placed.status, 'confirmed')
  assert.deepEqual(await stock(), { on_hand: 2, reserved: 2 }, 'reserved once, for the order')
  assert.equal((await stock(skus[1])).reserved, 0, 'the piece left in the bag is back on sale')
  assert.deepEqual(await holds(), [])
  await asha('cancel_order', { p_order: placed.order_id })
  assert.deepEqual(await stock(), { on_hand: 2, reserved: 0 })
})

test('taking a piece out of the bag gives it back; saving again keeps the hold\'s start time', async () => {
  await setStock(10)
  await asha('save_bag', { p_items: [line(tint, 1)] })
  const [first] = await holds()
  await asha('save_bag', { p_items: [line(tint, 3)] })
  const [again] = await holds()
  assert.equal(again.qty, 3)
  assert.equal(again.expires_at.getTime(), first.expires_at.getTime())
  assert.equal((await stock()).reserved, 3)
  await asha('save_bag', { p_items: [] })
  assert.equal((await stock()).reserved, 0)
  assert.deepEqual(await holds(), [])
})

test('a hold holds only what is free, and never more than 10 minutes by default', async () => {
  await setStock(1)
  await ravi('save_bag', { p_items: [line(tint, 1)] })
  await asha('save_bag', { p_items: [line(tint, 3)] })
  assert.deepEqual(await holds(), [])
  assert.deepEqual(await stock(), { on_hand: 1, reserved: 1 })

  const [h] = await sql('select extract(epoch from expires_at - now())::int as s from bag_holds')
  assert.ok(h.s > 590 && h.s <= 600, `expires in ${h.s} s`)
  await sql(`update bag_holds set expires_at = now() - interval '1 second'`)
  await service('redispatch_all')
  assert.deepEqual(await stock(), { on_hand: 1, reserved: 0 }, 'the minute job gave it back')
  assert.equal((await sql('select count(*)::int as n from bag_holds'))[0].n, 0)
})

test('caps: 5 a size and 20 pieces a shopper, first pieces first', async () => {
  await setStock(10)
  await fails(asha('save_bag', { p_items: [line(tint, 6)] }), 'BAD_BAG')
  await asha('save_bag', { p_items: [line(tint, 3), line(tint, 3)] })
  assert.equal((await holds())[0].qty, 5, 'the same size twice counts once, capped at 5')

  await asha('save_bag', { p_items: skus.slice(0, 5).map((s) => line(s, 5)) })
  const held = await holds()
  assert.equal(held.reduce((n, h) => n + h.qty, 0), 20)
  assert.equal(held.find((h) => h.sku_id === skus[4]), undefined, 'the fifth size, last in the bag, isn\'t held')
  assert.equal((await stock(skus[4])).reserved, 0)
  await asha('save_bag', { p_items: [] })
})

test('signing out and deleting the account give the pieces back; the bag itself stays saved on sign-out', async () => {
  await setStock(5)
  await asha('save_bag', { p_items: [line(tint, 2)] })
  await asha('release_bag_hold')
  assert.equal((await stock()).reserved, 0)
  assert.equal((await asha('my_bag')).length, 1)

  const gone = as(await user('919811400003'))
  await gone('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '3' } })
  await gone('save_bag', { p_items: [line(tint, 2)] })
  assert.equal((await stock()).reserved, 2)
  await gone('delete_my_account')
  assert.equal((await stock()).reserved, 0)
})

test('holds never block the store: a count only has to cover orders, and a write-off shrinks holds', async () => {
  await setStock(4)
  await asha('save_bag', { p_items: [line(tint, 3)] })
  await order(ravi, raviHome, [line(tint, 1)])
  assert.deepEqual(await stock(), { on_hand: 4, reserved: 4 })
  await fails(manager('store_count', { p_sku: tint, p_counted: 0 }), 'COUNT_BELOW_RESERVED')
  await manager('store_count', { p_sku: tint, p_counted: 2 })
  assert.deepEqual(await stock(), { on_hand: 2, reserved: 2 }, 'the order keeps 1, the hold shrinks to 1')
  assert.equal((await holds())[0].qty, 1)
  await sql('update inventory set on_hand = 1 where store_id = $1 and sku_id = $2', [store, tint])
  assert.deepEqual(await stock(), { on_hand: 1, reserved: 1 })
  assert.deepEqual(await holds(), [])
})

test('ops switch holds off with 0 (holds already made go back); bad values and shoppers are refused', async () => {
  await setStock(5)
  await asha('save_bag', { p_items: [line(tint, 2)] })
  await admin('ops_set_config', { p_key: 'bag_hold_min', p_value: 0 })
  await service('redispatch_all')
  assert.equal((await stock()).reserved, 0)
  await asha('save_bag', { p_items: [line(tint, 2)] })
  assert.equal((await stock()).reserved, 0, 'off: nothing is held')
  assert.equal((await asha('app_settings')).bag_hold_min, 0, 'the app can read it')

  for (const bad of [-1, 31, 2.5, '10']) {
    await fails(admin('ops_set_config', { p_key: 'bag_hold_min', p_value: bad }), 'BAD_SETTING')
  }
  await fails(asha('ops_set_config', { p_key: 'bag_hold_min', p_value: 10 }), 'NOT_ALLOWED')
  await admin('ops_set_config', { p_key: 'bag_hold_min', p_value: 10 })
  await sql('delete from bag_hold_ends')  // past the cool-down of the hold that switching off ended
  await asha('save_bag', { p_items: [line(tint, 2)] })
  assert.equal((await stock()).reserved, 2)
})

test('an ended hold is not renewed for bag_hold_min: saving after expiry holds nothing until the cool-down is over', async () => {
  await setStock(1)
  await asha('save_bag', { p_items: [line(tint, 1)] })
  await sql(`update bag_holds set expires_at = now() - interval '1 second'`)
  await asha('save_bag', { p_items: [line(tint, 1)] })
  assert.deepEqual(await holds(), [], 'the expired hold went and no new one started')
  assert.deepEqual(await stock(), { on_hand: 1, reserved: 0 })
  await asha('save_bag', { p_items: [line(tint, 1)] })
  assert.deepEqual(await holds(), [])
  await sql(`update bag_hold_ends set ended_at = now() - interval '11 minutes'`)
  await asha('save_bag', { p_items: [line(tint, 1)] })
  assert.equal((await holds()).length, 1, 'after the cool-down it can be held again')
})

test('only customers hold pieces', async () => {
  await setStock(5)
  await admin('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: 'HQ' } })
  await admin('save_bag', { p_items: [line(tint, 2)] })
  assert.equal((await stock()).reserved, 0)
})

test('a damage approval may take a held piece; the hold shrinks', async () => {
  await setStock(5)
  await admin('ops_store_add_person', { p_store: store, p_phone: '9811400091', p_role: 'store_staff', p_name: 'Kiran' })
  const kiran = as(await user('919811400091'))
  const [spot] = await sql(`select ss.sku_id, l.code as shelf from shelf_stock ss join store_locations l on l.id = ss.location_id
                            where l.store_id = $1 and l.kind = 'shelf' and ss.qty >= 2 order by ss.qty desc limit 1`, [store])
  await sql('update inventory set reserved = on_hand - 2 where store_id = $1 and sku_id = $2', [store, spot.sku_id])  // orders hold the rest
  await asha('save_bag', { p_items: [line(spot.sku_id, 2)] })
  const before = await stock(spot.sku_id)
  assert.equal(before.reserved, before.on_hand, 'nothing free: orders and the hold have it all')
  const id = (await kiran('store_damage_report', { p_sku: spot.sku_id, p_shelf: spot.shelf, p_qty: 1 })).id
  await admin('ops_variance_decide', { p_variance: id, p_action: 'approve' })
  assert.deepEqual(await stock(spot.sku_id), { on_hand: before.on_hand - 1, reserved: before.reserved - 1 })
  assert.equal((await holds()).find((h) => h.sku_id === spot.sku_id).qty, 1)
})
