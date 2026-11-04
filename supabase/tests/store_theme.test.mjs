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
