// Ask Vestra, the stylist: the word reader, Claude's plan filled with real pieces in stock, and falling back.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { askStylist, browseArgs, readWords } from '../functions/_shared/stylist.ts'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const [{ id: uid }] = await sql(`insert into auth.users (phone) values ('919811100951') returning id`)
const shopper = (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const [{ id: store }] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const vocab = await shopper('stylist_vocab', {})
const search = (f) => shopper('browse', browseArgs(store, f))
// Stands in for the Anthropic client: answers with the given plan, or declines.
const claude = (plan) => ({
  beta: { messages: { create: async () => plan === 'refusal'
    ? { stop_reason: 'refusal', content: [] }
    : { stop_reason: 'end_turn', content: [{ type: 'text', text: JSON.stringify(plan) }] } } },
})

test('the word reader picks out colour, occasion, category and budget', () => {
  const plan = readWords('Black party dress under 2000', vocab)
  const f = plan.ideas[0].filters
  assert.deepEqual([f.colours, f.occasions, f.max_price], [['Black'], ['party'], 2000])
  assert.ok(plan.ideas.every((i) => /dress/.test(i.filters.category)), JSON.stringify(plan.ideas.map((i) => i.filters.category)))
  assert.ok(plan.follow_ups.length >= 2 && !plan.follow_ups.includes('Black'))
  assert.equal(readWords('something comfy', vocab).ideas[0].filters.query, 'something comfy')
})

test('without AI, an answer is real pieces in stock within the budget', async () => {
  const a = await askStylist({ message: 'party dress under 3000' }, { vocab, search })
  assert.equal(a.ai, false)
  assert.ok(a.ideas.length >= 1)
  for (const i of a.ideas) {
    assert.ok(i.products.length >= 1 && i.products.length <= 6)
    assert.ok(i.products.every((p) => p.in_stock && p.price <= 300000))
  }
})

test('Claude\'s ideas are filled from the catalogue; an idea that finds nothing is left out', async () => {
  const plan = {
    reply: 'Two easy looks.',
    follow_ups: ['Black', 'Under 1000'],
    ideas: [
      { title: 'Satin evening', line: 'Wine satin.', filters: { query: 'satin', category: null, colours: [], occasions: [], max_price: null } },
      { title: 'Nothing here', line: 'x', filters: { query: 'zzzz', category: null, colours: ['Ultraviolet'], occasions: [], max_price: 10 } },
    ],
  }
  const a = await askStylist({ message: 'date night' }, { vocab, search, client: claude(plan) })
  assert.equal(a.ai, true)
  assert.deepEqual(a.ideas.map((i) => i.title), ['Satin evening'])
  assert.ok(a.ideas[0].products.some((p) => /satin/i.test(p.title)))
  assert.deepEqual(a.follow_ups, ['Black', 'Under 1000'])
})

test('a declined or broken AI answer falls back to the word reader; a photo then says it needs AI', async () => {
  const declined = await askStylist({ message: 'kurta for festive' }, { vocab, search, client: claude('refusal') })
  assert.equal(declined.ai, false)
  assert.ok(declined.ideas.length >= 1)
  const photo = await askStylist({ message: '', image: { media_type: 'image/jpeg', data: 'AAAA' } }, { vocab, search, client: claude('refusal') })
  assert.deepEqual([photo.ai, photo.ideas], [false, []])
  assert.match(photo.reply, /Photo search/)
})

test('the stylist is limited to 10 questions a minute', async () => {
  for (let i = 0; i < 10; i++) await shopper('claim_provider_action', { p_action: 'stylist' })
  await assert.rejects(shopper('claim_provider_action', { p_action: 'stylist' }), { message: 'RATE_LIMITED' })
})

test('with nothing that matches every word, it shows the closest pieces in stock and says so', async () => {
  const a = await askStylist({ message: 'black party dress' }, { vocab, search: async (f) =>
    f.colours?.length ? [] : search(f) })
  assert.ok(a.ideas.length >= 1)
  assert.equal(a.ideas[0].line, 'Closest in stock near you.')
  assert.ok(a.ideas.every((i) => !/black/i.test(i.title)), 'the title drops the colour that is out of stock')
})

test('everyday words map to occasions: office is work, a wedding is festive', () => {
  assert.deepEqual(readWords('office wear under 1500', vocab).ideas[0].filters.occasions, ['work'])
  assert.deepEqual(readWords('something for a wedding', vocab).ideas[0].filters.occasions, ['festive'])
  assert.equal(readWords('linen under 900', vocab).ideas[0].filters.query, 'linen')
})

test('after a fallback, the answer is the last text, not the declining model\'s partial one', async () => {
  const plan = { reply: 'Fallback answer.', follow_ups: [], ideas: [
    { title: 'Satin', line: 'x', filters: { query: 'satin', category: null, colours: [], occasions: [], max_price: null } }] }
  const client = { beta: { messages: { create: async () => ({ stop_reason: 'end_turn', content: [
    { type: 'text', text: '{"reply": "half' },
    { type: 'fallback', from: { model: 'claude-opus-5-5' }, to: { model: 'claude-opus-5' } },
    { type: 'text', text: JSON.stringify(plan) },
  ] }) } } }
  const a = await askStylist({ message: 'satin' }, { vocab, search, client })
  assert.deepEqual([a.ai, a.reply], [true, 'Fallback answer.'])
})
