// Occasions on the customer home: ops edit them in Console, shoppers see the ones in season that have something to show.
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
const raj = as(await user('919811101901'))
const day = (n) => new Date(Date.now() + 5.5 * 3600e3 + n * 864e5).toISOString().slice(0, 10) // n days from today in India
const shown = async () => (await raj('storefront', {})).occasions

test('shoppers see live occasions with a photo, festivals in season first', async () => {
  await sql('delete from occasions')
  await admin('ops_save_occasion', { p: { title: 'Party tonight', tag: 'party', sort: 1 } })
  await admin('ops_save_occasion', { p: { title: 'Diwali nights', line: 'Lights, family, a little sparkle.', tag: 'festive',
    starts_on: day(-1), ends_on: day(3), sort: 9 } })
  await admin('ops_save_occasion', { p: { title: 'Holi', tag: 'festive', starts_on: day(20), ends_on: day(22) } })
  await admin('ops_save_occasion', { p: { title: 'Ski trip', tag: 'snow' } }) // nothing tagged snow
  const list = await admin('ops_save_occasion', { p: { title: 'Brunch', tag: 'brunch', is_active: false } })
  assert.equal(list.length, 5, 'Console lists every occasion, switched off ones too')

  const occasions = await shown()
  assert.deepEqual(occasions.map((o) => o.title), ['Diwali nights', 'Party tonight'])
  assert.equal(occasions[0].seasonal, true)
  assert.equal(occasions[0].line, 'Lights, family, a little sparkle.')
  const [cover] = await sql(`select i.file_path from products p join product_images i on i.product_id = p.id
    where p.status = 'live' and 'festive' = any (p.occasions) order by p.created_at desc, i.sort limit 1`)
  assert.equal(occasions[0].image, cover?.file_path ?? null, 'no photo of its own: the newest product photo')
})

test('an occasion\'s own photo wins, and edits show straight away', async () => {
  const [party] = (await admin('ops_occasions', {})).filter((o) => o.title === 'Party tonight')
  await admin('ops_save_occasion', { p: { ...party, title: 'Out tonight', image: 'https://cdn.vestra.in/out.jpg' } })
  const out = (await shown()).find((o) => o.id === party.id)
  assert.deepEqual([out.title, out.image], ['Out tonight', 'https://cdn.vestra.in/out.jpg'])
})

test('a festival in season hides the everyday occasion with the same tag, so no two tiles open the same list', async () => {
  await admin('ops_save_occasion', { p: { title: 'Festive', tag: 'festive', sort: 20 } })
  let titles = (await shown()).map((o) => o.title)
  assert.ok(titles.includes('Diwali nights') && !titles.includes('Festive'), titles.join(', '))

  const [diwali] = (await admin('ops_occasions', {})).filter((o) => o.title === 'Diwali nights')
  await admin('ops_save_occasion', { p: { ...diwali, starts_on: day(-5), ends_on: day(-2) } }) // the festival is over
  titles = (await shown()).map((o) => o.title)
  assert.ok(titles.includes('Festive') && !titles.includes('Diwali nights'), titles.join(', '))
})

test('only ops edit occasions, and bad values are refused', async () => {
  await fails(raj('ops_save_occasion', { p: { title: 'Mine', tag: 'party' } }), 'NOT_ALLOWED')
  await fails(raj('ops_occasions', {}), 'NOT_ALLOWED')
  await fails(admin('ops_save_occasion', { p: { title: 'Hi', tag: 'party' } }), 'BAD_VALUE')
  await fails(admin('ops_save_occasion', { p: { title: 'Two words', tag: 'two words' } }), 'BAD_VALUE')
  await fails(admin('ops_save_occasion', { p: { title: 'Backwards', tag: 'party', starts_on: day(5), ends_on: day(1) } }), 'BAD_VALUE')
})
