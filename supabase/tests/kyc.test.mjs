// Rider KYC uploads and review, and photos on complaints. Files must sit in the uploader's own folder.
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
const imranId = await user('919000000008')
const imran = as(imranId)
const ashaId = await user('919812345678')
const asha = as(ashaId)
const docs = ['selfie', 'aadhaar', 'pan', 'driving_licence', 'vehicle_rc', 'vehicle_photo', 'bank']
const doc = async (type) => (await admin('ops_riders')).find((r) => r.user_id === imranId).documents[type]

test('a new rider sees what to upload and can\'t go online yet', async () => {
  const k = await imran('rider_kyc')
  assert.equal(k.kyc_status, 'pending')
  assert.deepEqual(k.required, docs)
  assert.deepEqual(k.documents, {})
  await fails(imran('rider_set_online', { p_online: true }), 'KYC_PENDING')
  await fails(asha('rider_kyc'), 'NOT_ALLOWED')
})

test('documents must be the rider\'s own uploads, and the vehicle number must look real', async () => {
  await fails(imran('rider_save_kyc_doc', { p_type: 'aadhaar', p_path: `${ashaId}/a.jpg` }), 'BAD_FILE')
  await fails(imran('rider_save_kyc_doc', { p_type: 'aadhaar', p_path: `${imranId}/../x.jpg` }), 'BAD_FILE')
  await fails(imran('rider_save_kyc_doc', { p_type: 'gst', p_path: `${imranId}/p.jpg` }), 'BAD_DOC')
  await fails(imran('rider_set_vehicle', { p_vehicle_no: 'my bike' }), 'BAD_VEHICLE')
  assert.equal((await imran('rider_set_vehicle', { p_vehicle_no: 'mh 12 ab 1234' })).vehicle_no, 'MH12AB1234')
  assert.equal((await imran('rider_set_vehicle', { p_vehicle_no: '22 BH 1234 AB' })).vehicle_no, '22BH1234AB')
})

test('ops approve only a complete set; a rejected document sends the rider back with a note', async () => {
  for (const t of docs.slice(1)) await imran('rider_save_kyc_doc', { p_type: t, p_path: `${imranId}/${t}.jpg` })
  await fails(admin('ops_set_rider_kyc', { p_user: imranId, p_status: 'approved' }), 'DOCS_MISSING')
  const k = await imran('rider_save_kyc_doc', { p_type: 'selfie', p_path: `${imranId}/selfie.jpg` })
  assert.equal(Object.keys(k.documents).length, 7)

  await fails(admin('ops_review_kyc_doc', { p_doc: (await doc('bank')).id, p_status: 'rejected' }), 'NOTE_REQUIRED')
  await admin('ops_review_kyc_doc', { p_doc: (await doc('bank')).id, p_status: 'rejected', p_note: 'Name is cut off' })
  const mine = await imran('rider_kyc')
  assert.equal(mine.kyc_status, 'rejected')
  assert.equal(mine.documents.bank.note, 'Name is cut off')
  assert.equal((await imran('my_notifications'))[0].title, 'Upload your bank proof again')
  await fails(admin('ops_set_rider_kyc', { p_user: imranId, p_status: 'approved' }), 'DOCS_MISSING')

  const fixed = await imran('rider_save_kyc_doc', { p_type: 'bank', p_path: `${imranId}/bank-2.jpg` })
  assert.equal(fixed.kyc_status, 'pending', 'back in the review queue')
  assert.equal(fixed.documents.bank.note, null)
  await fails(admin('ops_set_rider_kyc', { p_user: imranId, p_status: 'approved' }), 'BIO_MISSING')
  await imran('rider_save_bio', { p: { date_of_birth: '1998-04-12', address: '12 Sus Road, Baner, Pune 411045', emergency_name: 'Farida Khan', emergency_phone: '9822012345', blood_group: 'B+' } })
  await admin('ops_set_rider_kyc', { p_user: imranId, p_status: 'approved' })
  const done = await imran('rider_kyc')
  assert.equal(done.kyc_status, 'approved')
  assert.ok(docs.every((t) => done.documents[t].status === 'approved'))
  await fails(imran('rider_save_kyc_doc', { p_type: 'bank', p_path: `${imranId}/bank-3.jpg` }), 'ALREADY_APPROVED')
  await fails(imran('rider_set_vehicle', { p_vehicle_no: 'MH12CD5678' }), 'LOCKED')
  assert.equal((await imran('rider_set_online', { p_online: true })).online, true)
})

test('complaints carry up to 3 of the customer\'s own photos; Vestra replies stay text', async () => {
  const photo = (n) => `${ashaId}/c${n}.jpg`
  await fails(asha('create_ticket', { p_subject: 'x', p_message: 'Torn', p_photos: [`${imranId}/a.jpg`] }), 'BAD_PHOTOS')
  await fails(asha('create_ticket', { p_subject: 'x', p_message: 'Torn', p_photos: [1, 2, 3, 4].map(photo) }), 'BAD_PHOTOS')
  const t = await asha('create_ticket', { p_subject: 'Payment', p_message: 'Charged twice', p_kind: 'payment',
                                          p_photos: [photo(1)] })
  assert.deepEqual(t.messages[0].photos, [photo(1)])
  const r = await asha('reply_ticket', { p_ticket: t.id, p_message: '', p_photos: [photo(2)] })
  assert.deepEqual(r.messages[1].photos, [photo(2)], 'a photo alone is a reply')
  await fails(asha('reply_ticket', { p_ticket: t.id, p_message: ' ' }), 'MESSAGE_REQUIRED')
  const ops = await admin('reply_ticket', { p_ticket: t.id, p_message: 'Refund on the way', p_photos: [photo(3)] })
  assert.deepEqual(ops.messages[2].photos, [])
})
