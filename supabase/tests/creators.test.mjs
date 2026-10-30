// Vestra influencers: apply, Ops review, approved creators post looks, Explore shows them.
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
const riyaId = await user('919811100301')
const riya = as(riyaId)
const other = as(await user('919811100302'))
const id = async (title) => (await sql('select id from products where title = $1', [title]))[0].id
const APPLY = { handle: '@riya.styles', followers: '10k_100k', niches: ['fashion', 'beauty'], city: 'Pune', about: 'Work wear.' }

test('applying needs a real handle, followers and at least one niche', async () => {
  await fails(riya('creator_apply', { p: { ...APPLY, handle: 'riya styles!' } }), 'BAD_VALUE')
  await fails(riya('creator_apply', { p: { ...APPLY, niches: [] } }), 'BAD_VALUE')
  const c = await riya('creator_apply', { p: APPLY })
  assert.equal(c.handle, 'riya.styles', 'the @ is dropped')
  assert.equal(c.status, 'pending')
  await fails(other('creator_apply', { p: { ...APPLY, handle: 'RIYA.STYLES' } }), 'HANDLE_TAKEN')
})

test('a pending creator can\'t post; only Ops review; a rejection says why', async () => {
  const pieces = [await id('Satin Slip Dress'), await id('Liquid Eyeliner')]
  await fails(riya('creator_save_look', { p: { title: 'Date night', product_ids: pieces } }), 'NOT_CREATOR')
  await fails(riya('ops_review_creator', { p_user: riyaId, p_approve: true }), 'NOT_ALLOWED')
  await fails(admin('ops_review_creator', { p_user: riyaId, p_approve: false }), 'NOTE_REQUIRED')
  await admin('ops_review_creator', { p_user: riyaId, p_approve: false, p_note: 'Add your Instagram link in your bio.' })
  assert.equal((await riya('my_creator')).review_note, 'Add your Instagram link in your bio.')
  assert.equal((await riya('creator_apply', { p: APPLY })).status, 'pending', 'they can apply again')
  await admin('ops_review_creator', { p_user: riyaId, p_approve: true })
  const [n] = await sql(`select title from notifications where user_id = $1 order by created_at desc limit 1`, [riyaId])
  assert.equal(n.title, 'You\'re a Vestra creator')
})

test('an approved creator posts with their own photo; Explore shows it, home doesn\'t', async () => {
  const pieces = [await id('Satin Slip Dress'), await id('Liquid Eyeliner')]
  await fails(riya('creator_save_look', { p: { title: 'Date night', image: 'someone-else/x.jpeg', product_ids: pieces } }), 'BAD_PHOTO')
  const me = await riya('creator_save_look', { p: { title: 'Date night', line: 'Satin and a sharp wing.',
    image: `${riyaId}/1.jpeg`, product_ids: pieces } })
  assert.equal(me.looks.length, 1)
  const feed = await other('creator_feed')
  const post = feed.find((l) => l.title === 'Date night')
  assert.deepEqual(post.product_ids, pieces)
  assert.equal(post.creator.handle, 'riya.styles')
  assert.equal(post.creator_photo, `${riyaId}/1.jpeg`)
  assert.equal((await other('storefront')).looks.some((l) => l.title === 'Date night'), false)
})

test('nobody else can edit the post; a revoked creator\'s posts leave Explore', async () => {
  const [look] = (await riya('my_creator')).looks
  await fails(other('creator_save_look', { p: { id: look.id, title: 'Mine now', product_ids: look.product_ids } }), 'NOT_CREATOR')
  await admin('ops_review_creator', { p_user: riyaId, p_approve: false, p_note: 'Paused while we check a complaint.' })
  assert.equal((await other('creator_feed')).some((l) => l.title === 'Date night'), false)
})
