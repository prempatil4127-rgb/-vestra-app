// The store's look reaches the customer app, and only Ops can change it.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const admin = as(await user('919000000001'))
const shopper = as(await user('919811100971'))

test('the app gets the look from its settings, Diwali for now; Ops can switch it, shoppers cannot', async () => {
  assert.equal((await shopper('me', {})).settings.store_theme, 'diwali')
  await admin('ops_set_config', { p_key: 'store_theme', p_value: 'default' })
  assert.equal((await shopper('me', {})).settings.store_theme, 'default')
  await assert.rejects(shopper('ops_set_config', { p_key: 'store_theme', p_value: 'diwali' }))
})

const day = (n) => new Date(Date.now() + 5.5 * 3600e3 + n * 864e5).toISOString().slice(0, 10) // n days from today in India
const look = async () => (await shopper('me', {})).settings.store_theme
const set = (key, value) => admin('ops_set_config', { p_key: key, p_value: value })
const fails = (p, code) => assert.rejects(p, (e) => (assert.equal(e.message, code), true))

test('the look shows only between its start and end dates; no dates means the switch alone decides', async () => {
  await set('store_theme', 'diwali')
  await set('store_theme_from', day(-2))
  await set('store_theme_to', day(3))
  assert.equal(await look(), 'diwali', 'inside the dates')
  await set('store_theme_to', day(-1))
  assert.equal(await look(), 'default', 'the festival is over')
  await fails(set('store_theme_from', day(2)), 'BAD_DATE') // would start after it ends
  await set('store_theme_to', day(5))
  await set('store_theme_from', day(2))
  await fails(set('store_theme_to', day(1)), 'BAD_DATE') // would end before it starts
  assert.equal(await look(), 'default', 'not started yet')
  await set('store_theme_from', null)
  await set('store_theme_to', null)
  assert.equal(await look(), 'diwali', 'no dates: on while switched on')
  await set('store_theme', 'default')
  assert.equal(await look(), 'default')
})

test('only real dates and known looks are kept, and only Ops can set them', async () => {
  await fails(set('store_theme_from', '20-10-2026'), 'BAD_DATE')
  await fails(set('store_theme_from', '2026-02-30'), 'BAD_DATE')
  await fails(set('store_theme_from', 5), 'BAD_DATE')
  await fails(set('store_theme', 'holi'), 'BAD_SETTING')
  await assert.rejects(shopper('ops_set_config', { p_key: 'store_theme_from', p_value: day(0) }))
  assert.equal((await shopper('me', {})).settings.store_theme_from, undefined, 'the dates stay on the server')
})
