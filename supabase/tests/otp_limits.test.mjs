// Login code limits: otp_send_allowed (migration 141) and the send-sms hook, with Twilio faked.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'
import { handleSendSms, smsText, verifyHook } from '../functions/_shared/sms.ts'

const db = await createDb()
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const allowed = (phone) => service('otp_send_allowed', { p_phone: phone })
const age = (phone, minutes) => db.query(`update otp_sends set sent_at = sent_at - make_interval(mins => $2) where phone = $1`, [phone, minutes])

test('3 codes an hour per number, then blocked until the oldest leaves the hour', async () => {
  const phone = '919811100001'
  for (let i = 0; i < 3; i++) assert.deepEqual(await allowed(phone), { allowed: true, retry_after_seconds: 0 })
  await age(phone, 20) // The three were sent 20 minutes ago.
  const blocked = await allowed('+91 98111 00001') // Same number, written differently.
  assert.equal(blocked.allowed, false)
  assert.ok(blocked.retry_after_seconds > 39 * 60 && blocked.retry_after_seconds <= 40 * 60, `${blocked.retry_after_seconds}`)
  assert.equal((await db.query(`select count(*)::int as n from otp_sends where phone = $1`, [phone])).rows[0].n, 3)

  await age(phone, 41) // Now 61 minutes old.
  assert.equal((await allowed(phone)).allowed, true)
})

test('each number has its own limit', async () => {
  for (let i = 0; i < 3; i++) await allowed('919811100002')
  assert.equal((await allowed('919811100002')).allowed, false)
  assert.equal((await allowed('919811100003')).allowed, true)
})

test('the limit comes from app_config, and old rows are purged', async () => {
  await db.query(`update app_config set value = '1' where key = 'otp_sends_per_hour'`)
  try {
    assert.equal((await allowed('919811100004')).allowed, true)
    assert.equal((await allowed('919811100004')).allowed, false)
  } finally {
    await db.query(`update app_config set value = '3' where key = 'otp_sends_per_hour'`)
  }
  await age('919811100004', 25 * 60)
  await allowed('919811100005')
  assert.equal((await db.query(`select count(*)::int as n from otp_sends where phone = '919811100004'`)).rows[0].n, 0)
  const cfg = (await db.query(`select key, value, is_public from app_config where key like 'otp_%' order by key`)).rows
  assert.deepEqual(cfg, [{ key: 'otp_sends_per_hour', value: 3, is_public: false }, { key: 'otp_wrong_tries', value: 3, is_public: false }])
})

test('only the service role may call it; bad numbers are refused', async () => {
  const uid = (await db.query(`insert into auth.users (phone) values ('919811100009') returning id`)).rows[0].id
  await assert.rejects(rpc(db, { role: 'authenticated', sub: uid }, 'otp_send_allowed', { p_phone: '919811100009' }), (e) => e.status === 403)
  await assert.rejects(rpc(db, { role: 'anon' }, 'otp_send_allowed', { p_phone: '919811100009' }), (e) => e.status === 403)
  await assert.rejects(allowed('12'), /INVALID_PHONE/)
  const rls = (await db.query(`select relrowsecurity from pg_class where oid = 'public.otp_sends'::regclass`)).rows[0]
  assert.equal(rls.relrowsecurity, true)
})

// --- send-sms hook --------------------------------------------------------------------------------------------------

const KEY = Buffer.from('a test key of 32 bytes for hooks!').toString('base64')
const env = { hookSecret: `v1,whsec_${KEY}`, twilioSid: 'AC123', twilioToken: 'tok', twilioService: 'MG123' }

async function signed(body, { id = 'msg_1', ts = Math.floor(Date.now() / 1000), key = KEY } = {}) {
  const k = await crypto.subtle.importKey('raw', Buffer.from(key, 'base64'), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  const sig = Buffer.from(await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(`${id}.${ts}.${body}`))).toString('base64')
  return new Headers({ 'webhook-id': id, 'webhook-timestamp': String(ts), 'webhook-signature': `v1,${sig}` })
}

function twilio(status = 201) {
  const calls = []
  const send = async (url, init) => {
    calls.push({ url, init, form: Object.fromEntries(init.body) })
    return new Response(JSON.stringify(status < 300 ? { sid: 'SM1' } : { code: 21211, message: 'bad number' }), { status })
  }
  return { calls, send }
}

test('the hook signature is checked before anything else', async () => {
  const body = JSON.stringify({ user: { phone: '919811100010' }, sms: { otp: '482913' } })
  assert.equal(await verifyHook(body, await signed(body), env.hookSecret), true)
  assert.equal(await verifyHook(body + ' ', await signed(body), env.hookSecret), false)
  assert.equal(await verifyHook(body, await signed(body, { key: Buffer.from('another key').toString('base64') }), env.hookSecret), false)
  assert.equal(await verifyHook(body, await signed(body, { ts: Math.floor(Date.now() / 1000) - 600 }), env.hookSecret), false)
  assert.equal(await verifyHook(body, new Headers(), env.hookSecret), false)
  assert.equal(await verifyHook(body, await signed(body), ''), false)

  const t = twilio()
  const r = await handleSendSms(body, new Headers({ 'webhook-id': 'x', 'webhook-timestamp': '1', 'webhook-signature': 'v1,AAAA' }), env, service, t.send)
  assert.equal(r.status, 401)
  assert.equal(t.calls.length, 0)
  assert.equal((await db.query(`select count(*)::int as n from otp_sends where phone = '919811100010'`)).rows[0].n, 0)
})

test('the hook sends the DLT text through Twilio, 3 times, then answers 429 with minutes left', async () => {
  const body = JSON.stringify({ user: { phone: '919811100011' }, sms: { otp: '482913' } })
  const t = twilio()
  for (let i = 0; i < 3; i++) {
    const r = await handleSendSms(body, await signed(body), env, service, t.send)
    assert.deepEqual(r, { status: 200, body: {} })
  }
  assert.equal(t.calls.length, 3)
  assert.equal(t.calls[0].url, 'https://api.twilio.com/2010-04-01/Accounts/AC123/Messages.json')
  assert.equal(t.calls[0].init.headers.authorization, 'Basic ' + btoa('AC123:tok'))
  assert.deepEqual(t.calls[0].form, { To: '+919811100011', MessagingServiceSid: 'MG123', Body: '482913 is your Vestra login code. Don\'t share it with anyone.' })
  assert.equal(smsText('1'), '1 is your Vestra login code. Don\'t share it with anyone.')

  const r = await handleSendSms(body, await signed(body), env, service, t.send)
  assert.deepEqual(r, { status: 429, body: { error: { http_code: 429, message: 'Too many codes. Try again in 60 minutes.' } } })
  assert.equal(t.calls.length, 3)
})

test('the hook reports a Twilio failure without leaking the number', async () => {
  const body = JSON.stringify({ user: { phone: '919811100012' }, sms: { otp: '111222' } })
  const logged = []
  const original = console.error
  console.error = (...a) => logged.push(a.join(' '))
  try {
    const r = await handleSendSms(body, await signed(body), env, service, twilio(400).send)
    assert.equal(r.status, 502)
    assert.equal(r.body.error.http_code, 502)
  } finally {
    console.error = original
  }
  assert.ok(logged.length && logged.every((l) => !l.includes('9811100012') && !l.includes('111222') && !l.includes('tok')), logged.join('\n'))
  const bad = JSON.stringify({ user: { phone: '' }, sms: { otp: '1' } })
  assert.equal((await handleSendSms(bad, await signed(bad), env, service, twilio().send)).status, 400)
})

test('with MSG91 keys set, the hook sends through MSG91\'s DLT template instead of Twilio', async () => {
  const m91 = { ...env, msg91Key: 'm91key', msg91Template: 'tpl123' }
  const calls = []
  const reply = (type) => async (url, init) => {
    calls.push({ url, init })
    return new Response(JSON.stringify({ type, message: type === 'success' ? 'req-1' : 'Invalid template 919811100013' }), { status: 200 })
  }
  const body = JSON.stringify({ user: { phone: '919811100013' }, sms: { otp: '654321' } })
  assert.deepEqual(await handleSendSms(body, await signed(body), m91, service, reply('success')), { status: 200, body: {} })
  assert.equal(calls[0].url, 'https://control.msg91.com/api/v5/flow')
  assert.equal(calls[0].init.headers.authkey, 'm91key')
  assert.deepEqual(JSON.parse(calls[0].init.body), { template_id: 'tpl123', short_url: '0', recipients: [{ mobiles: '919811100013', otp: '654321' }] })

  // MSG91 answers 200 with type "error" when it refuses: that is a failed send, logged without the number or code.
  const logged = []
  const original = console.error
  console.error = (...a) => logged.push(a.join(' '))
  try {
    const r = await handleSendSms(body, await signed(body), m91, service, reply('error'))
    assert.equal(r.status, 502)
  } finally {
    console.error = original
  }
  assert.ok(logged.length && logged.every((l) => !l.includes('9811100013') && !l.includes('654321') && !l.includes('m91key')), logged.join('\n'))
})
