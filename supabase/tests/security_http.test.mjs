import { test } from 'node:test'
import assert from 'node:assert/strict'
import { requirePost, isServiceRequest, readText, readJson, uuid } from '../functions/_shared/request.ts'
import { validSignature } from '../functions/_shared/razorpay.ts'

const req = (body, headers = {}) => new Request('https://example.test', {
  method: 'POST', body, headers: { 'content-type': 'application/json', ...headers }
})

test('mutations require POST and a configured service credential', () => {
  assert.equal(requirePost(new Request('https://example.test')).status, 405)
  assert.equal(requirePost(req('{}')), null)
  assert.equal(isServiceRequest(req('{}', { authorization: 'Bearer undefined' }), undefined), false)
  assert.equal(isServiceRequest(req('{}', { authorization: 'Bearer ' }), ''), false)
  assert.equal(isServiceRequest(req('{}', { authorization: 'Bearer correct' }), 'correct'), true)
  assert.equal(isServiceRequest(req('{}', { authorization: 'Bearer wrong' }), 'correct'), false)
})

test('request size enforced on actual bytes even without content-length', async () => {
  await assert.rejects(readText(req('12345'), 4), { status: 413 })
  await assert.rejects(readText(req('ééé'), 4), { status: 413 })
  await assert.rejects(readText(req('{}', { 'content-length': '100000' }), 4), { status: 413 })
  assert.equal(await readText(req('éé'), 4), 'éé')
})

test('JSON body and identifiers are validated before provider calls', async () => {
  for (const body of ['null', '[]', '1', '"string"', '{']) await assert.rejects(readJson(req(body)), { status: 400 })
  await assert.rejects(readJson(req('{}', { 'content-type': 'text/plain' })), { status: 415 })
  assert.deepEqual(await readJson(req('{"ok":true}')), { ok: true })
  for (const value of [undefined, null, {}, '../other', '']) assert.throws(() => uuid(value), { status: 400 })
  assert.equal(uuid('00000000-0000-0000-0000-000000000001'), '00000000-0000-0000-0000-000000000001')
})

test('missing webhook secrets fail closed', async () => {
  assert.equal(await validSignature('{}', '0'.repeat(64), ''), false)
  assert.equal(await validSignature('{}', 'malformed', 'secret'), false)
})
