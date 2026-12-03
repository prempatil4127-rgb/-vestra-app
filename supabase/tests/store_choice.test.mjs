// Stock-aware store choice (migration 158): with two stores covering an address, the bag goes to the best one by
// distance, stock, load and free riders; with one store the quote is exactly what it was before.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const ashaId = await user('919811300001')
const asha = as(ashaId)
const ravi = as(await user('919811300002'))
const [tint] = await sql(`select s.id, s.price from skus s join products p on p.id = s.product_id
                          where p.title = 'Matte Lip Tint' and s.colour = 'Brick'`)
const bag = [{ sku_id: tint.id, qty: 1 }]
const quote = (who, address) => who('quote_order', { p_address: address.id, p_items: bag, p_mode: 'rider' })
const order = (who, address) => who('place_order', {
  p_address: address.id, p_items: bag, p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })

// Two test stores 2 km apart, far from the seed's Pune stores. S1's zone is the faster one, so it is the usual store.
const [s1, s2] = await sql(`
  insert into stores (code, name, address, location, opens_at, closes_at) values
    ('TST-S1', 'Test North', 'Test road 1', st_setsrid(st_makepoint(73.89, 18.70), 4326)::geography, '00:00', '24:00'),
    ('TST-S2', 'Test South', 'Test road 2', st_setsrid(st_makepoint(73.91, 18.70), 4326)::geography, '00:00', '24:00')
  returning id`)
await db.exec(`
  insert into zones (store_id, name, area, rider_eta_min)
  select id, code, st_buffer(location, 3000)::geography, case code when 'TST-S1' then 10 else 12 end
  from stores where code like 'TST-%';
  insert into inventory (store_id, sku_id, on_hand) values ('${s1.id}', '${tint.id}', 0), ('${s2.id}', '${tint.id}', 10);`)

test('with one store covering the address, the quote is exactly the old one', async () => {
  // Load the previous _quote (migration 154) under another name and compare its JSON with today's, byte for byte.
  const old = readFileSync(new URL('../migrations/20261124000154_busy_eta.sql', import.meta.url), 'utf8')
  const start = old.indexOf('create or replace function public._quote(')
  const body = old.slice(start, old.indexOf('\nend $$;', start) + '\nend $$;'.length)
  await db.exec(body.replace('public._quote(', 'public._quote_v154('))
  const home = await asha('save_address', { p: { lat: 18.5620, lng: 73.7900, flat: '1' } })
  const pad = await asha('save_address', { p: { lat: 18.5802, lng: 73.6932, society: 'Megapolis Sparklet', flat: 'C-1' } })
  for (const [address, mode] of [[home, 'rider'], [pad, 'rider'], [pad, 'drone']]) {
    // Keys new for every quote are left out here: the payment switch's (migration 170) and the geofence's (175).
    const [r] = await sql(`select (_quote($1, $2, $3, $4, null) - array['online_pay_down', 'online_pay_msg', 'area_reason',
                                    'area_msg', 'ring_min', 'area_fee', 'rain_fee', 'cod_allowed', 'drone_reason',
                                    'pass_active', 'pass_saved'])::text as now,
                                  _quote_v154($1, $2, $3, $4, null)::text as before`,
                          [ashaId, address.id, JSON.stringify(bag), mode])
    assert.equal(r.now, r.before, `${mode} quote changed`)
  }
  const q = await quote(asha, home)
  assert.equal(q.store_changed, undefined, 'no new keys with one store')
})

test('the store with the bag in stock wins over a slightly closer one without it', async () => {
  const near1 = await asha('save_address', { p: { lat: 18.70, lng: 73.899, flat: '2' } })
  assert.equal(near1.store_id, s1.id, 'the address\'s usual store is the closer, faster S1')
  const q = await quote(asha, near1)
  assert.equal(q.ok, true)
  assert.equal(q.store_id, s2.id)
  assert.equal(q.store_changed, true)
  assert.equal(q.default_store_id, s1.id)
  assert.equal(q.store_name, 'Test South')
  assert.equal(q.lines[0].price, tint.price, 'prices are the same at every store')
  assert.equal(q.lines[0].available, 10)

  const placed = await order(asha, near1)
  const [o] = await sql('select store_id, zone_id from orders where id = $1', [placed.order_id])
  assert.equal(o.store_id, s2.id)
  assert.equal(o.zone_id, q.zone_id)
  const [v] = await sql('select reserved from inventory where store_id = $1 and sku_id = $2', [s2.id, tint.id])
  assert.equal(v.reserved, 1)
  await asha('cancel_order', { p_order: placed.order_id })
})

test('when both have it, a store with orders waiting for a rider loses a tie', async () => {
  await sql('update inventory set on_hand = 10 where store_id = $1 and sku_id = $2', [s1.id, tint.id])
  const middle = await asha('save_address', { p: { lat: 18.70, lng: 73.90, flat: '3' } })
  assert.equal((await quote(asha, middle)).store_id, s1.id, 'quiet: the usual store keeps it')
  assert.equal((await quote(asha, middle)).store_changed, false)

  const onlyS1 = await ravi('save_address', { p: { lat: 18.70, lng: 73.87, flat: '4' } })
  const busy = await order(ravi, onlyS1)
  assert.equal((await sql('select store_id from orders where id = $1', [busy.order_id]))[0].store_id, s1.id)

  const q = await quote(asha, middle)
  assert.equal(q.store_id, s2.id)
  assert.equal(q.store_changed, true)
})

test('a closed or paused store is only chosen when no covering store is open', async () => {
  const middle = await asha('save_address', { p: { lat: 18.70, lng: 73.90, flat: '3' } })
  assert.equal((await quote(asha, middle)).store_id, s2.id, 'S1 is still busy from the last test')
  await sql(`update stores set paused_at = now(), pause_reason = 'no_riders' where id = $1`, [s2.id])
  assert.equal((await quote(asha, middle)).store_id, s1.id, 'paused S2 loses even though S1 is busy')
  await sql(`update stores set paused_at = now(), pause_reason = 'load' where id = $1`, [s1.id])
  assert.ok([s1.id, s2.id].includes((await quote(asha, middle)).store_id), 'both paused: still a store')
  await sql(`update stores set paused_at = null, pause_reason = null where id = any ($1)`, [[s1.id, s2.id]])
})

test('an order from the other store can still move to an address inside its own zone', async () => {
  const near1 = await asha('save_address', { p: { lat: 18.70, lng: 73.899, flat: '5' } })
  const middle = await asha('save_address', { p: { lat: 18.70, lng: 73.90, flat: '6' } })
  const placed = await order(asha, middle)
  assert.equal((await sql('select store_id from orders where id = $1', [placed.order_id]))[0].store_id, s2.id)
  await asha('order_change_address', { p_order: placed.order_id, p_address: near1.id })
  assert.equal((await sql('select address_id from orders where id = $1', [placed.order_id]))[0].address_id, near1.id)
  const far = await asha('save_address', { p: { lat: 18.70, lng: 73.87, flat: '7' } })
  await assert.rejects(asha('order_change_address', { p_order: placed.order_id, p_address: far.id }),
                       (e) => e.message === 'OTHER_AREA')
  await asha('cancel_order', { p_order: placed.order_id })
})

test('a second order to the same address goes to the first one\'s store and rides with it', async () => {
  for (const o of await sql(`select id, customer_id from orders where status not in ('cancelled', 'delivered')`)) {
    await sql(`update orders set status = 'cancelled' where id = $1`, [o.id])
    await sql(`update deliveries set status = 'cancelled' where order_id = $1`, [o.id])
  }
  const riderId = await user('919000000004')
  await sql('update rider_profiles set home_store_id = $1 where user_id = $2', [s2.id, riderId])
  const rider = as(riderId)
  await rider('rider_set_online', { p_online: true, p_lat: 18.70, p_lng: 73.91 })
  const home = await asha('save_address', { p: { lat: 18.70, lng: 73.90, flat: '8' } })
  const first = await order(asha, home)
  assert.equal((await sql('select store_id from orders where id = $1', [first.order_id]))[0].store_id, s2.id,
               'the free rider wins S2 the first order')
  await rider('rider_accept', { p_order: first.order_id })
  const q = await quote(asha, home)
  assert.equal(q.store_id, s2.id, 'without the pin a tie would go back to S1')
  const second = await order(asha, home)
  const [d] = await sql(`select o.store_id, d.combined_with from orders o join deliveries d on d.order_id = o.id
                         where o.id = $1`, [second.order_id])
  assert.deepEqual(d, { store_id: s2.id, combined_with: first.order_id })
})
