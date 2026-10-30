// Creator videos: likes, the creator's profile, and when each piece pops up in the video.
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
const admin = as(await user('919000000001'))
const id = async (title) => (await sql('select id from products where title = $1', [title]))[0].id
const riyaId = await user('919811100501')
const riya = as(riyaId)
await riya('creator_apply', { p: { handle: 'riya.reels', followers: 'under_10k', niches: ['fashion'], city: 'Pune' } })
await admin('ops_review_creator', { p_user: riyaId, p_approve: true })
const shopper = as(await user('919811100502'))
const pieces = [await id('Satin Slip Dress'), await id('Liquid Eyeliner')]
const VIDEO = { title: 'Get ready', product_ids: pieces, video: `${riyaId}/1.mp4` }
const posted = async (p) => (await riya('creator_save_look', { p })).looks.find((l) => l.title === p.title)

test('a video post says when each piece shows; a photo post has no times', async () => {
  await fails(riya('creator_save_look', { p: { ...VIDEO, piece_times: [3] } }), 'BAD_VALUE')
  await fails(riya('creator_save_look', { p: { ...VIDEO, piece_times: [3, 900] } }), 'BAD_VALUE')
  assert.deepEqual((await posted({ ...VIDEO, piece_times: [2, 7] })).piece_times, [2, 7])
  assert.equal((await posted({ title: 'Still', product_ids: pieces, piece_times: [2, 7] })).piece_times, null)
  const card = (await shopper('creator_feed')).find((l) => l.title === 'Get ready')
  assert.deepEqual(card.piece_times, [2, 7])
})

test('likes count once per shopper and can be taken back', async () => {
  const look = (await shopper('creator_feed')).find((l) => l.title === 'Get ready')
  assert.deepEqual([look.likes, look.liked], [0, false])
  await shopper('like_look', { p_look: look.id, p_like: true })
  assert.deepEqual(await shopper('like_look', { p_look: look.id, p_like: true }), { liked: true, likes: 1 })
  const again = (await shopper('creator_feed')).find((l) => l.title === 'Get ready')
  assert.deepEqual([again.likes, again.liked], [1, true])
  assert.equal((await riya('creator_feed')).find((l) => l.title === 'Get ready').liked, false)
  assert.deepEqual(await shopper('like_look', { p_look: look.id, p_like: false }), { liked: false, likes: 0 })
  await fails(shopper('like_look', { p_look: '00000000-0000-0000-0000-000000000000', p_like: true }), 'NOT_FOUND')
})

test('a creator\'s profile shows followers, likes and only their posts; a revoked creator has none', async () => {
  const look = (await shopper('creator_feed')).find((l) => l.title === 'Get ready')
  await shopper('like_look', { p_look: look.id, p_like: true })
  await shopper('creator_follow', { p_creator: riyaId, p_follow: true })
  const p = await shopper('creator_profile', { p_creator: riyaId })
  assert.deepEqual([p.handle, p.city, p.followers, p.following, p.likes], ['riya.reels', 'Pune', 1, true, 1])
  assert.deepEqual(p.looks.map((l) => l.title).sort(), ['Get ready', 'Still'])
  await admin('ops_review_creator', { p_user: riyaId, p_approve: false, p_note: 'Paused.' })
  assert.equal(await shopper('creator_profile', { p_creator: riyaId }), null)
})

test('a post counts each shopper who opened it once; the player suggests creators not yet followed', async () => {
  await admin('ops_review_creator', { p_user: riyaId, p_approve: true })
  const kabirId = await user('919811100503')
  await as(kabirId)('creator_apply', { p: { handle: 'kabir.reels', followers: 'under_10k', niches: ['fashion'] } })
  await admin('ops_review_creator', { p_user: kabirId, p_approve: true })
  const fan = as(await user('919811100504'))
  const look = (await fan('creator_feed')).find((l) => l.title === 'Get ready')
  await fan('creator_look_opened', { p_look: look.id })
  await fan('creator_look_opened', { p_look: look.id })
  await shopper('creator_look_opened', { p_look: look.id })
  assert.equal((await fan('creator_feed')).find((l) => l.title === 'Get ready').views, 2)
  assert.deepEqual((await fan('creators_to_follow')).map((c) => c.handle), ['riya.reels'], 'kabir has no posts yet')
  const [riyaCard] = await fan('creators_to_follow')
  assert.deepEqual([riyaCard.followers, riyaCard.posts], [1, 2])
  assert.deepEqual(await shopper('creators_to_follow'), [], 'already follows riya')
  assert.deepEqual(await riya('creators_to_follow'), [], 'never suggests yourself')
})

test('the hub\'s tabs: following shows followed creators only, saved shows saved posts only', async () => {
  const kabirId = (await sql(`select user_id from creators where handle = 'kabir.reels'`))[0].user_id
  await as(kabirId)('creator_save_look', { p: { title: 'Kabir fit', product_ids: pieces } })
  const viewer = as(await user('919811100505'))
  assert.deepEqual(await viewer('creator_tab', { p_tab: 'following' }), [])
  await viewer('creator_follow', { p_creator: kabirId, p_follow: true })
  assert.deepEqual((await viewer('creator_tab', { p_tab: 'following' })).map((l) => l.title), ['Kabir fit'])
  const all = await viewer('creator_tab', { p_tab: 'for_you' })
  assert.equal(all[0].title, 'Kabir fit', 'followed first')
  assert.ok(all.length >= 3)
  const ready = all.find((l) => l.title === 'Get ready')
  assert.equal(ready.saved, false)
  assert.deepEqual(await viewer('save_look', { p_look: ready.id, p_save: true }), { saved: true })
  const saved = await viewer('creator_tab', { p_tab: 'saved' })
  assert.deepEqual([saved.map((l) => l.title), saved[0].saved], [['Get ready'], true])
  await viewer('save_look', { p_look: ready.id, p_save: false })
  assert.deepEqual(await viewer('creator_tab', { p_tab: 'saved' }), [])
  await fails(viewer('save_look', { p_look: '00000000-0000-0000-0000-000000000000', p_save: true }), 'NOT_FOUND')
})

test('views count each phone once, even with two accounts on it', async () => {
  const look = (await shopper('creator_feed')).find((l) => l.title === 'Kabir fit')
  const one = as(await user('919811100506'))
  const two = as(await user('919811100507'))
  await one('creator_look_opened', { p_look: look.id, p_device: 'phone-aaaa-1111' })
  await two('creator_look_opened', { p_look: look.id, p_device: 'phone-aaaa-1111' })
  assert.equal((await one('creator_feed')).find((l) => l.title === 'Kabir fit').views, 1)
  await shopper('creator_look_opened', { p_look: look.id, p_device: 'phone-bbbb-2222' })
  await shopper('creator_look_opened', { p_look: look.id, p_device: 'bad id!' }) // ignored: keeps the good one
  assert.equal((await one('creator_feed')).find((l) => l.title === 'Kabir fit').views, 2)
})

test('a product page gets the creator posts that feature it and a look to complete', async () => {
  const dress = pieces[0]
  const r = await shopper('product_looks', { p_product: dress })
  assert.ok(r.creators.length >= 1)
  assert.ok(r.creators.every((l) => l.product_ids.includes(dress)))
  assert.ok(r.look.product_ids.includes(dress))
  const [{ id: other }] = await sql(`select id from products where title = 'Liquid Eyeliner'`)
  const [{ id: lonely }] = await sql(`select p.id from products p where p.status = 'live'
    and not exists (select 1 from looks l where p.id = any (l.product_ids)) limit 1`)
  assert.deepEqual(await shopper('product_looks', { p_product: lonely }), { creators: [], look: null })
  assert.ok((await shopper('product_looks', { p_product: other })).creators.length >= 1)
})

test('product cards carry their rating: average and count, or nothing when unreviewed', async () => {
  const [{ store }] = await sql(`select id as store from stores where code = 'PNQ-BAN-01'`)
  const card = async () => (await shopper('browse', { p_store: store, p_ids: [pieces[0]], p_limit: 1 }))[0]
  assert.equal((await card()).rating, null)
  // Two reviews straight into the table; skipping the order rows they normally hang off.
  const [{ uid }] = await sql(`select id as uid from profiles limit 1`)
  await sql('set session_replication_role = replica')
  await sql(`insert into reviews (order_item_id, product_id, user_id, rating) values
    (gen_random_uuid(), $1, $2, 5), (gen_random_uuid(), $1, $2, 4)`, [pieces[0], uid])
  await sql('set session_replication_role = origin')
  assert.deepEqual((await card()).rating, { avg: 4.5, count: 2 })
})
