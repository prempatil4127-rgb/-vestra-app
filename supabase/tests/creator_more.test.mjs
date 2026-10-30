// Creators, part two: following, commission on pieces bought from a post, and video posts.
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
const admin = as(await user('919000000001'))
const staff = as(await user('919000000003'))
const rider = as(await user('919000000004'))
const id = async (title) => (await sql('select id from products where title = $1', [title]))[0].id

const creator = async (phone, handle) => {
  const uid = await user(phone)
  await as(uid)('creator_apply', { p: { handle, followers: 'under_10k', niches: ['fashion'] } })
  await admin('ops_review_creator', { p_user: uid, p_approve: true })
  return uid
}
const riyaId = await creator('919811100401', 'riya.styles')
const riya = as(riyaId)
const kabirId = await creator('919811100402', 'kabir.fits')
const kabir = as(kabirId)
const shopperId = await user('919811100403')
const shopper = as(shopperId)
const eyeliner = await id('Liquid Eyeliner')
const pieces = [await id('Satin Slip Dress'), eyeliner]
const post = async (who, title, extra = {}) =>
  (await who('creator_save_look', { p: { title, product_ids: pieces, ...extra } })).looks.find((l) => l.title === title)
const riyaLook = await post(riya, 'Riya date night')
await post(kabir, 'Kabir date night')

test('following puts a creator\'s posts first and counts followers', async () => {
  assert.equal((await shopper('creator_feed'))[0].title, 'Kabir date night', 'newest first before following')
  await fails(shopper('creator_follow', { p_creator: shopperId, p_follow: true }), 'NOT_FOUND')
  await fails(riya('creator_follow', { p_creator: riyaId, p_follow: true }), 'OWN_PROFILE')
  assert.deepEqual(await shopper('creator_follow', { p_creator: riyaId, p_follow: true }), { following: true, followers: 1 })
  assert.deepEqual(await shopper('creator_follow', { p_creator: riyaId, p_follow: true }), { following: true, followers: 1 })
  const [first] = await shopper('creator_feed')
  assert.equal(first.title, 'Riya date night')
  assert.deepEqual(first.creator, { id: riyaId, handle: 'riya.styles', following: true, followers: 1 })
  assert.equal((await riya('my_creator')).followers, 1)
  await shopper('creator_follow', { p_creator: riyaId, p_follow: false })
  assert.equal((await shopper('creator_feed'))[0].title, 'Kabir date night')
})

test('a post can carry a video, only from the creator\'s own folder', async () => {
  await fails(post(riya, 'Clip', { video: `${kabirId}/1.mp4` }), 'BAD_VIDEO')
  await fails(post(riya, 'Clip', { video: `${riyaId}/1.exe` }), 'BAD_VIDEO')
  await post(riya, 'Clip', { video: `${riyaId}/1.mp4` })
  assert.equal((await shopper('creator_feed')).find((l) => l.title === 'Clip').video, `${riyaId}/1.mp4`)
})

test('a piece bought after opening a post pays the creator once the order completes, on what was kept', async () => {
  await rider('rider_set_online', { p_online: true, ...STORE })
  await staff('floor_shift', { p_action: 'online' })
  await riya('creator_look_opened', { p_look: riyaLook.id }) // a creator opening their own post records nothing
  await shopper('creator_look_opened', { p_look: riyaLook.id })
  const address = await shopper('save_address', { p: { lat: 18.562, lng: 73.79, flat: '2C' } })
  const [sku] = await sql('select id, price from skus where product_id = $1 limit 1', [eyeliner])
  const placed = await shopper('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false,
    p_payment: 'pay_at_door', p_items: [{ sku_id: sku.id, qty: 2 }] })
  const o = placed.order_id
  await sql(`update orders set status = 'delivered' where id = $1`, [o])
  assert.equal((await riya('my_creator')).earned, 0, 'nothing until the return window ends')
  await sql(`update order_items set returned_qty = 1 where order_id = $1`, [o])
  await sql(`update orders set status = 'completed' where id = $1`, [o])
  const pay = Math.floor(Number(sku.price) * 5 / 100)
  const me = await riya('my_creator')
  assert.deepEqual([me.earned, me.sales], [pay, 1], '5% of the one piece kept')
  assert.equal((await riya('my_wallet', {})).balance, pay)
  assert.equal((await kabir('my_creator')).earned, 0, 'the post the shopper never opened earns nothing')
})

test('an old visit or a revoked creator earns nothing', async () => {
  const [sku] = await sql('select id from skus where product_id = $1 limit 1', [eyeliner])
  const address = (await shopper('my_addresses', {}))[0]
  const buy = async () => {
    const { order_id } = await shopper('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false,
      p_payment: 'pay_at_door', p_items: [{ sku_id: sku.id, qty: 1 }] })
    await sql(`update orders set status = 'delivered' where id = $1`, [order_id])
    await sql(`update orders set status = 'completed' where id = $1`, [order_id])
  }
  const before = (await riya('my_creator')).earned
  await sql(`update look_visits set opened_at = now() - interval '8 days' where user_id = $1`, [shopperId])
  await buy()
  assert.equal((await riya('my_creator')).earned, before, 'the 7 days ran out')
  await shopper('creator_look_opened', { p_look: riyaLook.id })
  await admin('ops_review_creator', { p_user: riyaId, p_approve: false, p_note: 'Paused.' })
  await buy()
  assert.equal((await riya('my_creator')).earned, before)
})
