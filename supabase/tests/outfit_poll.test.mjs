// Outfit poll: friends vote fire or no on the pieces of a collection, by code.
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

const tiaId = await user('919811101701')
const tia = as(tiaId), uma = as(await user('919811101702')), vee = as(await user('919811101703'))
await sql(`update profiles set full_name = 'Tia Rao' where id = $1`, [tiaId])
const [dress] = await sql(`select id from products where title = 'Satin Slip Dress'`)
const [top] = await sql(`select id from products where title = 'Sequin Party Top'`)

test('a poll from a collection: friends vote, change or take back votes, the owner sees the tally', async () => {
  const [col] = await tia('collection_create', { p_name: 'Diwali party', p_product: dress.id })
  await tia('collection_toggle', { p_collection: col.id, p_product: top.id })
  const poll = await tia('poll_create', { p_collection: col.id })
  assert.match(poll.code, /^[A-HJ-NP-Z2-9]{6}$/)
  assert.deepEqual([poll.title, poll.mine, poll.open, poll.items.length], ['Diwali party', true, true, 2])
  const twice = await Promise.all([1, 2].map(() => tia('poll_create', { p_collection: col.id })))
  assert.deepEqual(twice.map((p) => p.code), [poll.code, poll.code], 'asking again gives back the open poll')

  const seen = await uma('poll_view', { p_code: ` ${poll.code.toLowerCase()} ` })
  assert.deepEqual([seen.owner, seen.mine], ['Tia', false])
  await uma('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: 1 })
  await vee('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: 1 })
  await vee('poll_vote', { p_code: poll.code, p_product: top.id, p_vote: -1 })
  let after = await uma('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: -1 })
  const tally = (v) => Object.fromEntries(v.items.map((i) => [i.title, [i.up, i.down]]))
  assert.deepEqual(tally(after), { 'Satin Slip Dress': [1, 1], 'Sequin Party Top': [0, 1] }, 'uma changed her mind')
  after = await uma('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: -1 })
  assert.equal(after.items.find((i) => i.id === dress.id).my_vote, null, 'the same vote again takes it back')

  const mine = await tia('poll_view', { p_code: poll.code })
  assert.deepEqual([mine.voters, tally(mine)['Satin Slip Dress']], [1, [1, 0]], 'uma took hers back; vee still counts')
  assert.deepEqual((await tia('my_polls', {})).map((p) => p.code), [poll.code])
  await tia('collection_toggle', { p_collection: col.id, p_product: top.id })
  assert.notEqual((await tia('poll_create', { p_collection: col.id })).code, poll.code, 'new pieces, new poll')
})

test('no voting on your own poll, on pieces outside it, after it closes, or with a wrong code', async () => {
  const [col] = await tia('my_collections', {})
  const poll = await tia('poll_create', { p_collection: col.id })
  await fails(tia('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: 1 }), 'OWN_POLL')
  await fails(uma('poll_vote', { p_code: poll.code, p_product: crypto.randomUUID(), p_vote: 1 }), 'BAD_VOTE')
  await fails(uma('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: 2 }), 'BAD_VOTE')
  await fails(uma('poll_view', { p_code: 'ZZZZZZ' }), 'POLL_NOT_FOUND')
  await fails(uma('poll_create', { p_collection: col.id }), 'COLLECTION_NOT_FOUND')
  await sql(`update polls set closes_at = now() - interval '1 minute' where code = $1`, [poll.code])
  await fails(uma('poll_vote', { p_code: poll.code, p_product: dress.id, p_vote: 1 }), 'POLL_CLOSED')
  assert.equal((await uma('poll_view', { p_code: poll.code })).open, false)

  const [empty] = await tia('collection_create', { p_name: 'Empty' })
  await fails(tia('poll_create', { p_collection: empty.id }), 'POLL_EMPTY')
})
