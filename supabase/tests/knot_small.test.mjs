// Size charts, back-in-stock and price-drop alerts, the trends page and swipe to discover.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const shopperId = await user('919811100601')
const shopper = as(shopperId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const product = async (title) => (await sql('select id from products where title = $1', [title]))[0].id
const notes = async (kind) => sql('select title, body, data from notifications where user_id = $1 and kind = $2', [shopperId, kind])

test('a dress shows the women\'s chart from its parent category; beauty has none', async () => {
  const dress = await shopper('product_detail', { p_product: await product('Satin Slip Dress'), p_store: baner.id })
  assert.equal(dress.size_chart.columns[1], 'Bust (in)')
  assert.ok(dress.size_chart.rows.some((r) => r[0] === 'XS'))
  const chinos = await shopper('product_detail', { p_product: await product('Stretch Chinos'), p_store: baner.id })
  assert.equal(chinos.size_chart.columns[1], 'Waist (in)', 'the closer men-bottoms chart wins over men')
  const kajal = await shopper('product_detail', { p_product: await product('Smudge-proof Kajal'), p_store: baner.id })
  assert.equal(kajal.size_chart, null)
})

test('"notify me" on a sold-out size sends one push when it comes back, then forgets the alert', async () => {
  const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id
                           where p.title = 'Satin Slip Dress' and s.size = 'M' limit 1`)
  await sql('update inventory set on_hand = reserved where sku_id = $1 and store_id = $2', [sku.id, baner.id])
  assert.equal(await shopper('notify_me', { p_sku: sku.id, p_store: baner.id }), true)
  const pd = await shopper('product_detail', { p_product: await product('Satin Slip Dress'), p_store: baner.id })
  assert.equal(pd.skus.find((s) => s.id === sku.id).alert, true)

  await sql('update inventory set on_hand = reserved + 3 where sku_id = $1 and store_id = $2', [sku.id, baner.id])
  await sql('update inventory set on_hand = reserved + 4 where sku_id = $1 and store_id = $2', [sku.id, baner.id])
  const back = await notes('back_in_stock')
  assert.equal(back.length, 1, 'only the restock itself, not later top-ups')
  assert.match(back[0].body, /Satin Slip Dress in size M is back/)
  assert.equal(back[0].data.product, await product('Satin Slip Dress'))
  assert.equal((await sql('select count(*)::int as n from stock_alerts where sku_id = $1', [sku.id]))[0].n, 0)
})

test('a cheaper price on a hearted item sends one push a day; a price rise sends none', async () => {
  const top = await product('Sequin Party Top')
  await shopper('wishlist_toggle', { p_product: top })
  await sql('update skus set price = price + 1000 where product_id = $1', [top])
  assert.equal((await notes('price_drop')).length, 0)
  await sql('update skus set price = price - 5000 where product_id = $1', [top])
  await sql('update skus set price = price - 1000 where product_id = $1', [top])
  const drops = await notes('price_drop')
  assert.equal(drops.length, 1, 'several sizes and a second drop the same day make one push')
  assert.match(drops[0].body, /Sequin Party Top in size \w+ is now Rs .* \(was Rs .*\)/)
})

test('trends put the most-ordered item first, and an occasion narrows the page', async () => {
  const address = await shopper('save_address', { p: { lat: 18.562, lng: 73.79, flat: '6D' } })
  const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id join inventory v on v.sku_id = s.id
    and v.store_id = $1 where p.title = 'Ceramic Planter' and v.on_hand - v.reserved > 0 limit 1`, [baner.id])
  await shopper('place_order', { p_address: address.id, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door',
    p_items: [{ sku_id: sku.id, qty: 1 }] })
  const all = await shopper('trending', { p_store: baner.id })
  assert.equal(all[0].title, 'Ceramic Planter')
  const party = await shopper('trending', { p_store: baner.id, p_occasion: 'party' })
  assert.ok(party.length > 0 && party.every((c) => c.occasions.includes('party')))
})

test('swiping right hearts an item, every swipe leaves the deck, and undo takes the heart back', async () => {
  const fresh = as(await user('919811100602'))
  const deck = await fresh('discover_deck', { p_store: baner.id })
  assert.ok(deck.length >= 5 && deck.every((c) => c.in_stock))
  // The disliked card is from another category: a dislike lowers its whole category in the deck, and with a same-category
  // pair the undone card could sink below the 20 shown (whether the first two cards share one was down to random ids).
  const [a] = deck
  const b = deck.find((c) => c.category !== a.category)
  assert.ok(b, 'the deck has a card from another category')
  await fresh('discover_swipe', { p_product: a.id, p_liked: true })
  await fresh('discover_swipe', { p_product: b.id, p_liked: false })
  assert.deepEqual(await fresh('my_wishlist_ids', {}), [a.id])
  const next = (await fresh('discover_deck', { p_store: baner.id })).map((c) => c.id)
  assert.ok(!next.includes(a.id) && !next.includes(b.id))

  await fresh('discover_undo', { p_product: a.id })
  assert.deepEqual(await fresh('my_wishlist_ids', {}), [])
  assert.ok((await fresh('discover_deck', { p_store: baner.id })).some((c) => c.id === a.id))
})
