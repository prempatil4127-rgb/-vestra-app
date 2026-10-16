// Vendor portal: brand sign-up and documents, the brand team, payout statements and returns by product.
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
const kesari = as(await user('919000000006'))
const riya = as(await user('919000000003'))  // store staff
const tanviId = await user('919845678901')
const tanvi = as(tanviId)
const docs = ['gst_certificate', 'pan_card', 'cancelled_cheque', 'brand_authorisation', 'signed_agreement']
const application = {
  full_name: 'Tanvi Kulkarni', name: 'Paithani Lane', legal_name: 'Paithani Lane LLP',
  gstin: '27ABCDE1234F1Z5', pan: 'ABCDE1234F', email: 'tanvi@paithanilane.in', city: 'Pune',
}
let brandId

test('a new number applies to sell on Vestra and becomes the owner of a pending brand', async () => {
  await fails(tanvi('brand_apply', { p: { ...application, gstin: '27ABCDE1234F1Z' } }), 'BAD_GSTIN')
  await fails(tanvi('brand_apply', { p: { ...application, pan: 'ZZZZZ9999Z' } }), 'PAN_MISMATCH')
  await fails(tanvi('brand_apply', { p: { ...application, name: 'kesari studio' } }), 'NAME_TAKEN')
  await fails(tanvi('brand_apply', { p: { ...application, email: 'tanvi' } }), 'BAD_EMAIL')
  await fails(riya('brand_apply', { p: application }), 'NOT_ALLOWED', 'store staff can\'t turn into a brand')

  const b = await tanvi('brand_apply', { p: { ...application, gstin: '27abcde1234f1z5 ' } })
  brandId = b.id
  assert.equal(b.status, 'pending')
  assert.equal(b.gstin, '27ABCDE1234F1Z5')
  assert.deepEqual(b.required, docs)
  const me = await tanvi('me')
  assert.equal(me.role, 'brand_user')
  assert.equal(me.brands[0].name, 'Paithani Lane')
  assert.equal((await tanvi('brand_profile')).is_owner, true)
  await fails(tanvi('brand_apply', { p: { ...application, name: 'Second Brand' } }), 'NOT_ALLOWED')
  assert.ok((await admin('my_notifications')).some((n) => n.title === 'New brand: Paithani Lane'))
})

test('the owner fills in bank details and uploads their own documents', async () => {
  await fails(tanvi('brand_update_profile', { p: { bank_ifsc: 'HDFC1234' } }), 'BAD_IFSC')
  const p = await tanvi('brand_update_profile', { p: { bank_account_name: 'Paithani Lane LLP', bank_ifsc: 'hdfc0001234',
                                                       bank_account_last4: '4321', address: 'Shop 4, Laxmi Road' } })
  assert.equal(p.bank_ifsc, 'HDFC0001234')
  assert.equal(p.legal_name, 'Paithani Lane LLP', 'fields left out keep their value')

  await fails(tanvi('brand_save_document', { p_type: 'gst_certificate', p_path: '00000000-0000-0000-0000-000000000000/g.jpg' }), 'BAD_FILE')
  await fails(tanvi('brand_save_document', { p_type: 'aadhaar', p_path: `${tanviId}/a.jpg` }), 'BAD_DOC')
  for (const t of docs.slice(0, 4)) await tanvi('brand_save_document', { p_type: t, p_path: `${tanviId}/${t}.jpg` })
  assert.equal((await tanvi('brand_profile')).docs_done, 4)
  await fails(kesari('ops_brand_profile', { p_brand: brandId }), 'NOT_ALLOWED')
  await fails(kesari('brand_save_document', { p_type: 'pan_card', p_path: `${tanviId}/pan_card.jpg` }), 'BAD_FILE')
})

test('ops approve a brand only once every document is approved; a rejection asks the owner to re-upload', async () => {
  await fails(admin('ops_set_brand', { p_brand: brandId, p_status: 'approved' }), 'DOCS_MISSING')
  await tanvi('brand_save_document', { p_type: 'signed_agreement', p_path: `${tanviId}/agreement.jpg` })
  const row = (await admin('ops_brands')).find((b) => b.id === brandId)
  assert.equal(row.docs_to_review, 5)

  let p = await admin('ops_brand_profile', { p_brand: brandId })
  await fails(admin('ops_review_brand_doc', { p_doc: p.documents.cancelled_cheque.id, p_status: 'rejected' }), 'NOTE_REQUIRED')
  await admin('ops_review_brand_doc', { p_doc: p.documents.cancelled_cheque.id, p_status: 'rejected', p_note: 'Account number is blurred' })
  for (const t of docs.filter((d) => d !== 'cancelled_cheque')) {
    await admin('ops_review_brand_doc', { p_doc: p.documents[t].id, p_status: 'approved' })
  }
  await fails(admin('ops_set_brand', { p_brand: brandId, p_status: 'approved' }), 'DOCS_MISSING')
  assert.equal((await tanvi('my_notifications'))[0].title, 'Upload your cancelled cheque again')
  assert.equal((await tanvi('brand_profile')).documents.cancelled_cheque.note, 'Account number is blurred')
  await fails(tanvi('brand_save_document', { p_type: 'pan_card', p_path: `${tanviId}/pan-2.jpg` }), 'ALREADY_APPROVED')

  await tanvi('brand_save_document', { p_type: 'cancelled_cheque', p_path: `${tanviId}/cheque-2.jpg` })
  p = await admin('ops_brand_profile', { p_brand: brandId })
  assert.equal(p.documents.cancelled_cheque.status, 'pending')
  await admin('ops_review_brand_doc', { p_doc: p.documents.cancelled_cheque.id, p_status: 'approved' })
  const b = await admin('ops_set_brand', { p_brand: brandId, p_status: 'approved' })
  assert.equal(b.status, 'approved')
  assert.ok(b.approved_at)
  assert.equal((await tanvi('my_notifications'))[0].title, 'Paithani Lane is live on Vestra')
})

test('once approved, registration details are locked but bank details can change', async () => {
  await fails(tanvi('brand_update_profile', { p: { gstin: '27ABCDE1234F2Z4' } }), 'LOCKED')
  await fails(tanvi('brand_update_profile', { p: { name: 'Paithani Lane Studio' } }), 'LOCKED')
  assert.equal((await tanvi('brand_update_profile', { p: { bank_account_last4: '9876' } })).bank_account_last4, '9876')
  // Brands Vestra added by hand have no GSTIN yet: they can fill it in once.
  await kesari('brand_update_profile', { p: { gstin: '27AAKFK1234L1Z2', pan: 'AAKFK1234L', email: 'hello@kesari.in' } })
  await fails(kesari('brand_update_profile', { p: { pan: 'AAKFK1234M', gstin: '27AAKFK1234M1Z2' } }), 'LOCKED')
})

test('owners build a team; staff can work but not manage the team, documents or statements', async () => {
  await fails(tanvi('brand_invite', { p_phone: '98456', p_name: 'Om' }), 'BAD_PHONE')
  let t = await tanvi('brand_invite', { p_phone: '9856789012', p_name: 'Om Shinde', p_role: 'staff' })
  assert.deepEqual(t.invited.map((i) => [i.phone, i.role]), [['919856789012', 'staff']])
  await fails(tanvi('brand_invite', { p_phone: '9000000003', p_name: 'Riya' }), 'NOT_AVAILABLE')
  await fails(kesari('brand_invite', { p_phone: '9856789012', p_name: 'Om' }), 'ALREADY_INVITED')

  const omId = await user('919856789012')
  const om = as(omId)
  assert.equal((await om('me')).brands[0].name, 'Paithani Lane')
  t = await tanvi('brand_team')
  assert.equal(t.members.find((m) => m.user_id === omId).role, 'staff')
  assert.equal(t.invited.length, 0)
  assert.equal((await om('brand_profile')).is_owner, false)
  await fails(om('brand_invite', { p_phone: '9867890123', p_name: 'X' }), 'OWNER_ONLY')
  await fails(om('brand_save_document', { p_type: 'pan_card', p_path: `${omId}/p.jpg` }), 'OWNER_ONLY')
  await fails(om('brand_update_profile', { p: { city: 'Mumbai' } }), 'OWNER_ONLY')
  assert.ok(Array.isArray(await om('brand_payouts')))

  // A shopper's number joins straight away; removing them makes it a shopper account again.
  const shopperId = await user('919867890123')
  await tanvi('brand_invite', { p_phone: '+91 98678 90123', p_name: 'Sana', p_role: 'owner' })
  assert.equal((await as(shopperId)('me')).role, 'brand_user')
  await fails(tanvi('brand_remove_member', { p_phone: '919845678901' }), 'CANT_REMOVE_SELF')
  t = await tanvi('brand_remove_member', { p_phone: '919867890123' })
  assert.ok(!t.members.some((m) => m.user_id === shopperId))
  assert.equal((await as(shopperId)('me')).role, 'customer')
})

test('payouts take 18% GST on commission; the statement lists every kept item; returns show per product', async () => {
  const [{ store, zone, customer }] = await sql(`select s.id as store, z.id as zone, p.id as customer
    from stores s join zones z on z.store_id = s.id, profiles p where s.code = 'PNQ-BAN-01' and p.phone = '919845678901' limit 1`)
  const skus = await sql(`select s.id, s.size, s.price, p.id as product from skus s join products p on p.id = s.product_id
                          join brands b on b.id = p.brand_id where b.name = 'Kesari Studio' and p.title = 'Satin Slip Dress'
                          order by s.size`)
  const today = (await sql(`select (now() at time zone 'Asia/Kolkata')::date::text as d`))[0].d
  const order = async (lines) => {
    const sub = lines.reduce((a, [s, q]) => a + s.price * q, 0)
    const [{ id }] = await sql(`insert into orders (customer_id, store_id, zone_id, address_snapshot, delivery_mode,
      payment_method, payment_status, status, subtotal, total, eta_at, delivered_at)
      values ($1, $2, $3, '{}', 'rider', 'online', 'paid', 'delivered', $4, $4, now(), now()) returning id`,
      [customer, store, zone, sub])
    const items = []
    for (const [s, q, ret] of lines) {
      items.push((await sql(`insert into order_items (order_id, sku_id, qty, unit_price, returned_qty)
                             values ($1, $2, $3, $4, $5) returning id`, [id, s.id, q, s.price, ret ?? 0]))[0].id)
    }
    return { id, items }
  }
  await order([[skus[0], 2]])
  const o2 = await order([[skus[1], 1, 1]])
  const [{ id: rid }] = await sql(`insert into returns (order_id, kind, reason) values ($1, 'at_door', 'Too tight') returning id`, [o2.id])
  await sql(`insert into return_items (return_id, order_item_id, qty) values ($1, $2, 1)`, [rid, o2.items[0]])

  const [x] = (await admin('run_payouts', { p_start: today, p_end: today })).filter((p) => p.brand === 'Kesari Studio')
  const gross = skus[0].price * 2
  const comm = Math.round(gross * 0.22)
  assert.equal(x.gross_sales, gross)
  assert.equal(x.commission_gst, Math.round(comm * 0.18))
  assert.equal(x.net, gross - comm - x.commission_gst - x.tcs - x.tds)
  assert.equal(x.invoice_no, null, 'no invoice number while it is a draft')
  await admin('ops_mark_payout', { p_payout: x.id, p_status: 'approved' })

  const s = await kesari('brand_payout_statement', { p_payout: x.id })
  assert.match(s.payout.invoice_no, /^VST\/\d{4}-\d{2}\/00001$/)
  assert.equal(s.lines.length, 1, 'the returned dress is not on the statement')
  assert.equal(s.lines[0].amount, gross)
  assert.equal(s.gst.cgst + s.gst.sgst, x.commission_gst, 'Maharashtra brand: CGST + SGST')
  await fails(tanvi('brand_payout_statement', { p_payout: x.id }), 'PAYOUT_NOT_FOUND')

  const sales = await kesari('brand_sales', { p_days: 30 })
  const dress = sales.by_product.find((p) => p.title === 'Satin Slip Dress')
  assert.equal(dress.sold, 3)
  assert.equal(dress.returned, 1)
  assert.equal(dress.return_rate, 33.3)
  assert.equal(dress.top_reason, 'Too tight')
  assert.deepEqual(dress.sizes_returned, { [skus[1].size]: 1 })
})
