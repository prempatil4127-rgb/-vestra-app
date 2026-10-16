// A production database gets migrations only (no seed). This checks it's usable from day one:
// sensible settings, categories, and stores / zones / drone pads created from the console.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb({ seed: false, dev: false })
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

// The first admin is invited in the SQL editor before they sign in (see README).
await sql(`update app_config set value = '{"919811122233": {"role": "admin", "name": "Founder"}}' where key = 'staff_invites'`)
const admin = as(await user('919811122233'))
const customer = as(await user('919822233344'))

test('production starts in production mode with safe defaults', async () => {
  const settings = (await customer('me')).settings
  assert.equal(settings.env, 'production')
  assert.equal(settings.drone_enabled, false, 'drones stay off until a partner is signed')
  assert.deepEqual((await customer('categories_tree')).map((c) => c.slug), ['women', 'men', 'kids', 'beauty', 'home', 'footwear', 'accessories', 'jewellery'])
  assert.equal((await sql('select count(*)::int as n from products'))[0].n, 0, 'no sample products')
  await assert.rejects(customer('dev_pay', { p_order: '00000000-0000-0000-0000-000000000000' }), (e) => e.status === 404,
    'test-payment helpers are not installed')
})

test('ops set up a store, a delivery zone and a drone pad from the console', async () => {
  assert.equal((await admin('me')).role, 'admin')
  await assert.rejects(admin('ops_save_store', { p: { code: 'baner', name: 'X', address: 'Y', lat: 18.56, lng: 73.78 } }),
    (e) => e.message === 'BAD_CODE')
  const store = await admin('ops_save_store', { p: { code: 'pnq-ban-01', name: 'Vestra Baner', address: 'Baner Road, Pune',
                                                     lat: 18.5590, lng: 73.7868, opens_at: '00:00', closes_at: '24:00' } })
  assert.equal(store.code, 'PNQ-BAN-01')
  await assert.rejects(admin('ops_add_zone', { p_store: store.id, p_name: 'Too big', p_radius_m: 20000 }), (e) => e.message === 'BAD_RADIUS')
  const zone = await admin('ops_add_zone', { p_store: store.id, p_name: 'Baner-Balewadi', p_radius_m: 3000 })
  assert.ok(zone.area_km2 > 25 && zone.area_km2 < 30, 'about pi x 3 km squared')
  assert.equal((await customer('serviceability', { p_lat: 18.5620, p_lng: 73.7900 })).serviceable, true)

  const home = await customer('save_address', { p: { lat: 18.5625, lng: 73.7905, flat: 'A-1', society: 'Sai Radiance' } })
  assert.equal(home.drone_available, false)
  const pad = await admin('ops_save_pad', { p: { society: 'Sai Radiance', lat: 18.5624, lng: 73.7904 } })
  assert.equal(pad.served, true)
  await admin('ops_set_config', { p_key: 'drone_enabled', p_value: true })
  const after = (await customer('my_addresses'))[0]
  assert.equal(after.drone_available, true, 'existing addresses near a new pad can choose drones')
  assert.equal(after.pad_society, 'Sai Radiance')
})

test('a login for an account that no longer exists counts as signed out everywhere', async () => {
  const goneId = await user('919833344455')
  const gone = as(goneId)
  assert.equal((await gone('me')).role, 'customer')
  await sql('delete from auth.users where id = $1', [goneId])
  for (const [fn, args] of [['me', {}], ['my_orders', {}], ['rider_jobs', {}], ['store_queue', {}], ['ops_dashboard', {}]]) {
    await assert.rejects(gone(fn, args), (e) => e.message === 'NOT_SIGNED_IN', `${fn} should say NOT_SIGNED_IN`)
  }
})
