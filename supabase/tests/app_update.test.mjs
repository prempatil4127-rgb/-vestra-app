// "Update available" popup: the newest build and its download link reach the customer app as public settings.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const [{ id }] = await sql(`insert into auth.users (phone) values ('919811102001') returning id`)
const shopper = (fn, args) => rpc(db, { role: 'authenticated', sub: id }, fn, args)

test('latest build and update link start off and reach the app once ops set them', async () => {
  let s = (await shopper('me', {})).settings
  assert.deepEqual([s.latest_app_build, s.app_update_url], [0, ''])
  await sql(`update app_config set value = '3' where key = 'latest_app_build'`)
  await sql(`update app_config set value = '"https://www.vestranow.com/demo/vestra-demo-v3.apk"' where key = 'app_update_url'`)
  s = (await shopper('me', {})).settings
  assert.deepEqual([s.latest_app_build, s.app_update_url], [3, 'https://www.vestranow.com/demo/vestra-demo-v3.apk'])
})

test('Partner and Picker have their own newest build and link, off until ops set them', async () => {
  const s = (await shopper('me', {})).settings
  assert.deepEqual([s.partner_latest_build, s.partner_update_url, s.picker_latest_build, s.picker_update_url], [0, '', 0, ''])
})
