// Push notifications: device tokens in the database, and the FCM sender with Google faked.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { fcmMessage, googleAccessToken, sendPush } from '../functions/_shared/push.ts'

const db = await createDb()
const user = async (phone) => (await db.query('insert into auth.users (phone) values ($1) returning id', [phone])).rows[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const aId = await user('919800000001')
const bId = await user('919800000002')
const [a, b] = [as(aId), as(bId)]
const TOKEN = 'fcm-token-for-one-phone-0123456789'

test('a phone token belongs to whoever signed in last, and only the server can read tokens', async () => {
  await a('register_push_token', { p_token: TOKEN, p_platform: 'android' })
  assert.deepEqual(await service('push_targets', { p_user: aId }), [TOKEN])
  await b('register_push_token', { p_token: TOKEN, p_platform: 'android' })
  assert.deepEqual(await service('push_targets', { p_user: aId }), [])
  assert.deepEqual(await service('push_targets', { p_user: bId }), [TOKEN])
  await assert.rejects(a('push_targets', { p_user: bId }), (e) => e.status === 403)
  await a('unregister_push_token', { p_token: TOKEN })
  assert.deepEqual(await service('push_targets', { p_user: bId }), [TOKEN], 'someone else can\'t remove it')
  await b('unregister_push_token', { p_token: TOKEN })
  assert.deepEqual(await service('push_targets', { p_user: bId }), [])
})

test('rider offers are urgent and short-lived; data values are strings', () => {
  const offer = fcmMessage('t', { user_id: 'u', kind: 'delivery_offer', title: 'New order', body: 'Accept', data: { order_id: 7 } })
  assert.equal(offer.android.priority, 'high')
  assert.equal(offer.android.ttl, '30s')
  assert.deepEqual(offer.data, { kind: 'delivery_offer', order_id: '7' })
  assert.equal(fcmMessage('t', { user_id: 'u', kind: 'delivered', title: 'Delivered', body: '' }).android.priority, 'normal')
})

test('phones FCM no longer knows are removed; other failures keep the phone', async () => {
  const replies = {
    ok: [200, { name: 'm1' }],
    gone: [404, { error: { message: 'not found' } }],
    stale: [400, { error: { message: 'x', details: [{ errorCode: 'UNREGISTERED' }] } }],
    flaky: [500, { error: { message: 'busy' } }],
  }
  const fetchFn = async (_url, init) => {
    const [status, body] = replies[JSON.parse(init.body).message.token]
    return new Response(JSON.stringify(body), { status })
  }
  const dropped = []
  const sent = await sendPush({ user_id: 'u', kind: 'delivered', title: 'Delivered', body: '' }, {
    tokens: Object.keys(replies), projectId: 'vestra', accessToken: 'at', fetchFn, drop: async (t) => dropped.push(t),
  })
  assert.equal(sent, 1)
  assert.deepEqual(dropped, ['gone', 'stale'])
})

test('the Google token request is a correctly signed JWT, and the token is reused', async () => {
  const keys = await crypto.subtle.generateKey({ name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify'])
  const pkcs8 = Buffer.from(await crypto.subtle.exportKey('pkcs8', keys.privateKey)).toString('base64')
  const account = { client_email: 'push@vestra.iam.gserviceaccount.com', project_id: 'vestra', private_key: `-----BEGIN PRIVATE KEY-----\n${pkcs8}\n-----END PRIVATE KEY-----\n` }
  let calls = 0
  let assertion
  const fetchFn = async (_url, init) => {
    calls++
    assertion = new URLSearchParams(init.body.toString()).get('assertion')
    return new Response(JSON.stringify({ access_token: 'ya29.test' }), { status: 200 })
  }
  assert.equal(await googleAccessToken(account, fetchFn), 'ya29.test')
  assert.equal(await googleAccessToken(account, fetchFn), 'ya29.test')
  assert.equal(calls, 1, 'cached')
  const [h, p, s] = assertion.split('.')
  const ok = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', keys.publicKey, Buffer.from(s, 'base64url'), new TextEncoder().encode(`${h}.${p}`))
  assert.ok(ok, 'signature verifies with the account\'s public key')
  const claims = JSON.parse(Buffer.from(p, 'base64url').toString())
  assert.equal(claims.iss, account.client_email)
  assert.equal(claims.scope, 'https://www.googleapis.com/auth/firebase.messaging')
})
