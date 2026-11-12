// Storefront: home banners and coupons, complaints and refunds, and the console tools that manage them.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const brand = as(await user('919000000006'))
const asha = as(await user('919812345678'))
const ravi = as(await user('919823456789'))

const address = await asha('save_address', { p: { lat: 18.562, lng: 73.79, flat: '4B' } })
const [cushion] = await sql(`select s.id from skus s join products p on p.id = s.product_id
                             where p.title = 'Hand-block Print Cushion Cover' and s.colour = 'Indigo'`)
let order

test('ops edit the search words customers see; a bad list is refused', async () => {
  assert.equal((await asha('me')).settings.search_hints[0], 'kurta')
  await admin('ops_set_config', { p_key: 'search_hints', p_value: ['saree', 'linen shirt'] })
  assert.deepEqual((await asha('me')).settings.search_hints, ['saree', 'linen shirt'])
  await fails(admin('ops_set_config', { p_key: 'popular_searches', p_value: 42 }), 'BAD_WORDS')
  await fails(admin('ops_set_config', { p_key: 'popular_searches', p_value: [] }), 'BAD_WORDS')
  await fails(admin('ops_set_config', { p_key: 'popular_searches', p_value: ['kurta', ' '] }), 'BAD_WORDS')
  await fails(asha('ops_set_config', { p_key: 'search_hints', p_value: ['hacked'] }), 'NOT_ALLOWED')
  assert.equal((await asha('me')).settings.popular_searches.length, 9, 'refused lists leave the old one in place')
})

test('home has banners, sections with pictures, and the coupons this customer can use', async () => {
  const front = await asha('storefront')
  assert.equal(front.offers.length, 6)
  assert.deepEqual(front.categories.map((c) => c.slug), ['women', 'men', 'beauty', 'home', 'footwear', 'accessories', 'jewellery'],
    'only groups with live products')
  assert.ok(front.categories.every((c) => c.image && c.children.every((k) => k.image)), 'every category has a picture')
  assert.deepEqual(front.coupons.map((c) => c.code), ['WELCOME100', 'PUNE20'])
  const decor = await asha('browse', { p_store: address.store_id, p_category: 'home' })
  assert.equal(decor.length, 22)
  assert.ok(decor.every((p) => p.image.startsWith('https://')))
})

test('a coupon the customer has used leaves their list', async () => {
  order = (await asha('place_order', { p_address: address.id, p_items: [{ sku_id: cushion.id, qty: 2 }], p_mode: 'rider',
                                       p_try_at_door: false, p_payment: 'online', p_coupon: 'WELCOME100' })).order_id
  await asha('dev_pay', { p_order: order })
  assert.deepEqual((await asha('storefront')).coupons.map((c) => c.code), ['PUNE20'])
  assert.deepEqual((await ravi('storefront')).coupons.map((c) => c.code), ['WELCOME100', 'PUNE20'])
})

test('a complaint names what went wrong and the customer\'s own order', async () => {
  await fails(asha('create_ticket', { p_subject: 'Damaged', p_message: 'Torn', p_kind: 'damaged' }), 'ORDER_REQUIRED')
  await fails(asha('create_ticket', { p_subject: 'x', p_message: 'y', p_order: order, p_kind: 'lost' }), 'BAD_KIND')
  await fails(ravi('create_ticket', { p_subject: 'x', p_message: 'y', p_order: order, p_kind: 'damaged' }), 'ORDER_NOT_FOUND')
  await asha('create_ticket', { p_subject: 'Damaged item', p_message: 'One cover has a broken zip', p_order: order,
                                p_kind: 'damaged' })
  const [mine] = await asha('my_tickets')
  assert.equal(mine.kind, 'damaged')
  assert.match(mine.order_no, /^VT-/)
})

test('ops refund a complaint up to what was paid, and the customer sees the refund', async () => {
  const [t] = await admin('ops_tickets')
  assert.ok(t.refundable > 49900)
  await fails(asha('ops_refund_order', { p_order: order, p_amount: 100, p_reason: 'x' }), 'NOT_ALLOWED')
  await fails(admin('ops_refund_order', { p_order: order, p_amount: t.refundable + 1, p_reason: 'Damaged' }), 'BAD_AMOUNT')
  const r = await admin('ops_refund_order', { p_order: order, p_amount: 49900, p_reason: 'Damaged item', p_ticket: t.id })
  assert.equal(r.status, 'processing')
  assert.deepEqual((await asha('my_refunds')).map((x) => x.amount), [49900])
  assert.equal((await admin('ops_tickets')).length, 0, 'the complaint is resolved')
  const [done] = await admin('ops_tickets', { p_status: 'resolved' })
  assert.equal(done.refundable, t.refundable - 49900)
  assert.match(done.messages.at(-1).text, /refund of Rs 499/)
})

test('ops manage coupons, banners and categories', async () => {
  await fails(asha('ops_save_coupon', { p: { code: 'HOME15', kind: 'percent', value: 15 } }), 'NOT_ALLOWED')
  await fails(admin('ops_save_coupon', { p: { code: 'HOME15', kind: 'percent', value: 95 } }), 'BAD_VALUE')
  await admin('ops_save_coupon', { p: { code: 'home15', title: '15% off decor', kind: 'percent', value: 15, min_order: 99900 } })
  assert.ok((await ravi('storefront')).coupons.some((c) => c.code === 'HOME15'))
  await admin('ops_save_coupon', { p: { code: 'HOME15', kind: 'percent', value: 15, is_public: false } })
  assert.ok(!(await ravi('storefront')).coupons.some((c) => c.code === 'HOME15'), 'hidden coupons work but are not listed')

  await fails(admin('ops_save_offer', { p: { title: 'Bad link', link: 'nowhere' } }), 'BAD_LINK')
  await fails(admin('ops_save_offer', { p: { title: 'No coupon', coupon_code: 'NOPE' } }), 'BAD_COUPON')
  await fails(admin('ops_save_offer', { p: { title: 'Odd colour', colour: 'pink' } }), 'BAD_VALUE')
  const offers = await admin('ops_save_offer', { p: { title: 'Diwali decor', link: 'home-accents', coupon_code: 'home15' } })
  const diwali = offers.find((o) => o.title === 'Diwali decor')
  assert.equal(diwali.coupon_code, 'HOME15')
  await admin('ops_save_offer', { p: { ...diwali, is_active: false } })
  assert.ok(!(await ravi('storefront')).offers.some((o) => o.title === 'Diwali decor'))

  const tree = await admin('ops_save_category', { p: { name: 'Festive Torans', parent_slug: 'home' } })
  assert.ok(tree.find((c) => c.slug === 'home').children.some((k) => k.slug === 'home-festive-torans'))
  await fails(admin('ops_save_category', { p: { name: 'Festive torans', parent_slug: 'home' } }), 'DUPLICATE_CATEGORY')
  await fails(brand('ops_save_category', { p: { name: 'Toys' } }), 'NOT_ALLOWED')
})

test('brands set photos only on their own products that are still drafts', async () => {
  const draft = await brand('brand_save_product', { p: { title: 'Block Print Kaftan', category_slug: 'women-dresses',
    skus: [{ size: 'M', colour: 'Indigo', mrp: 199900, price: 149900 }] } })
  const photos = ['kesari/front.jpg', 'https://images.unsplash.com/photo-1?w=800']
  assert.deepEqual(await brand('brand_set_images', { p_product: draft.id, p_images: photos }), photos)
  await fails(brand('brand_set_images', { p_product: draft.id, p_images: ['../secret'] }), 'BAD_IMAGES')
  const [live] = await sql(`select p.id from products p join brands b on b.id = p.brand_id
                            where b.name = 'Kesari Studio' and p.status = 'live' limit 1`)
  await fails(brand('brand_set_images', { p_product: live.id, p_images: [] }), 'LOCKED')
  const [other] = await sql(`select p.id from products p join brands b on b.id = p.brand_id where b.name = 'Aangan Home' limit 1`)
  await fails(brand('brand_set_images', { p_product: other.id, p_images: [] }), 'PRODUCT_NOT_FOUND')
})
