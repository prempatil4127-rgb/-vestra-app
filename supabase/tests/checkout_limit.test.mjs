// Checkout spam limit (migration 170): per shopper, place_order 3 a minute and 20 an hour, quote_order 60 a minute,
// drop_status (and drop_join, which answers with it) 30 a minute; TOO_MANY_TRIES with the wait; counts are purged.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const tooMany = (promise, wait) => assert.rejects(promise, (e) => {
  assert.equal(e.message, 'TOO_MANY_TRIES', `got ${e.message} (${e.hint ?? ''})`)
  assert.match(e.hint, wait)
  return true
})

// The real limits (seed.sql relaxes them for the other tests).
await sql(`update app_config set value = (case key when 'order_rate_per_min' then '3' when 'order_rate_per_hour' then '20'
                                                 when 'quote_rate_per_min' then '60' else '30' end)::jsonb
           where key in ('order_rate_per_min', 'order_rate_per_hour', 'quote_rate_per_min', 'drop_rate_per_min')`)
const admin = as(await user('919000000001'))
const shopper = async (phone) => {
  const id = await user(phone)
  const who = as(id)
  return { id, who, home: await who('save_address', { p: { lat: 18.562, lng: 73.79, flat: phone.slice(-2) } }) }
}
const a = await shopper('919811180001')
const b = await shopper('919811180002')
const [sku] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Smudge-proof Kajal'`)
await sql('update inventory set on_hand = 200, reserved = 0 where sku_id = $1', [sku.id])
const bag = [{ sku_id: sku.id, qty: 1 }]
const place = (p) => p.who('place_order', { p_address: p.home.id, p_items: bag, p_mode: 'rider', p_try_at_door: false,
                                            p_payment: 'pay_at_door' })
const quote = (p) => p.who('quote_order', { p_address: p.home.id, p_items: bag })
const later = (p, action, by) => sql(`update checkout_rate set at = at - $3::interval where user_id = $1 and action = $2`,
                                     [p.id, action, by])

test('place_order: 3 a minute per shopper, then the wait in seconds; others are not affected', async () => {
  for (let i = 0; i < 3; i++) assert.ok((await place(a)).order_id)
  await tooMany(place(a), /^Too many tries\. Wait \d+ seconds and try again\.$/)
  assert.ok((await place(b)).order_id, 'another shopper still orders')
  await later(a, 'order', '30 seconds')
  await tooMany(place(a), /seconds/)  // the window slides: 30 seconds later the 3 still count
  await later(a, 'order', '31 seconds')
  assert.ok((await place(a)).order_id, '61 seconds later they do not')
})

test('place_order: 20 an hour', async () => {
  await later(a, 'order', '61 seconds')
  await sql(`insert into checkout_rate (user_id, action, at, calls) values ($1, 'order', date_trunc('second', now()) - interval '30 minutes', 16)`,
            [a.id])
  // 4 earlier + 16 = 20 in the hour: one more is too many.
  await tooMany(place(a), /^Too many orders in the last hour\. Wait \d+ minutes and try again\.$/)
  await sql(`update checkout_rate set at = at - interval '31 minutes' where user_id = $1 and action = 'order' and calls = 16`, [a.id])
  assert.ok((await place(a)).order_id, 'once the busy minute is over an hour old')
})

test('quote_order: 60 a minute', async () => {
  for (let i = 0; i < 60; i++) await quote(a)
  await tooMany(quote(a), /seconds/)
  assert.equal((await quote(b)).ok, true)
  await later(a, 'quote', '61 seconds')
  assert.equal((await quote(a)).ok, true)
})

test('drop_status and drop_join: 30 a minute together', async () => {
  const iso = (min) => new Date(Date.now() + min * 60000).toISOString()
  const drop = await admin('ops_drop_save', { p_name: 'Spam drop', p_starts_at: iso(-1), p_ends_at: iso(60),
                                              p_items: [{ sku_id: sku.id, drop_price: 100, units: 5 }], p_limit: 1 })
  await a.who('drop_join', { p_drop: drop.id })
  for (let i = 0; i < 29; i++) await a.who('drop_status', { p_drop: drop.id })
  await tooMany(a.who('drop_status', { p_drop: drop.id }), /seconds/)
  await tooMany(a.who('drop_join', { p_drop: drop.id }), /seconds/)
  assert.equal((await b.who('drop_join', { p_drop: drop.id })).status !== undefined, true)
})

test('old counts are purged by the hourly job', async () => {
  await sql(`insert into checkout_rate (user_id, action, at, calls) values ($1, 'quote', now() - interval '2 hours', 5)`, [b.id])
  await service('live_events_purge')
  const [{ old, recent }] = await sql(`select count(*) filter (where at < now() - interval '1 hour')::int as old,
                                              count(*) filter (where at >= now() - interval '1 hour')::int as recent
                                       from checkout_rate`)
  assert.equal(old, 0)
  assert.ok(recent > 0)
})

test('only ops change the limits, to whole numbers in range', async () => {
  await assert.rejects(a.who('ops_set_config', { p_key: 'order_rate_per_min', p_value: 50 }), /NOT_ALLOWED/)
  await assert.rejects(admin('ops_set_config', { p_key: 'order_rate_per_min', p_value: 0 }), /BAD_SETTING/)
  await assert.rejects(admin('ops_set_config', { p_key: 'quote_rate_per_min', p_value: 2.5 }), /BAD_SETTING/)
  await admin('ops_set_config', { p_key: 'order_rate_per_min', p_value: 5 })
  assert.equal((await sql(`select value from app_config where key = 'order_rate_per_min'`))[0].value, 5)
})

test('a bag of more than 10 lines is refused before anything is counted', async () => {
  const big = Array.from({ length: 11 }, () => ({ sku_id: sku.id, qty: 1 }))
  const order = (p) => p.who('place_order', { p_address: p.home.id, p_items: big, p_mode: 'rider', p_try_at_door: false,
                                              p_payment: 'pay_at_door' })
  await assert.rejects(a.who('quote_order', { p_address: a.home.id, p_items: big }), (e) => e.message === 'BAG_TOO_BIG')
  await assert.rejects(order(a), (e) => e.message === 'BAG_TOO_BIG')
  // Even past the limit, the size check answers first.
  await sql(`insert into checkout_rate (user_id, action, at, calls) values ($1, 'order', date_trunc('second', now()), 99)
             on conflict (user_id, action, at) do update set calls = 99`, [b.id])
  await assert.rejects(order(b), (e) => e.message === 'BAG_TOO_BIG')
  await sql(`update checkout_rate set calls = 0 where user_id = $1 and action = 'order'`, [b.id])
})

test('place_order gives one hint for any coupon problem; the quote keeps the detail', async () => {
  const c = await shopper('919811180003')
  const q = await c.who('quote_order', { p_address: c.home.id, p_items: bag, p_coupon: 'NO-SUCH-CODE' })
  assert.equal(q.coupon_error, "This coupon isn't valid.")
  await assert.rejects(c.who('place_order', { p_address: c.home.id, p_items: bag, p_mode: 'rider', p_try_at_door: false,
                                              p_payment: 'pay_at_door', p_coupon: 'NO-SUCH-CODE' }),
                       (e) => e.message === 'COUPON_INVALID' && e.hint === "That coupon can't be used on this order.")
})
