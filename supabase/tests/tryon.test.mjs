// AI try-on jobs: brands set the flat-lay picture, shoppers start jobs from their own photos within a daily limit,
// a GPU worker claims and finishes them, and old photos are handed back for deletion.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const worker = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const shopperId = await user('919811101001')
const shopper = as(shopperId)
const [dress] = await sql(`select p.id, p.brand_id from products p where p.title = 'Satin Slip Dress'`)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const ownerId = await user('919811101002')
await sql(`insert into brand_users (brand_id, user_id, role) values ($1, $2, 'owner')`, [dress.brand_id, ownerId])
const owner = as(ownerId)
const photo = `${shopperId}/me.jpeg`

test('a brand sets the flat-lay picture; others cannot; the product then says it can be tried on', async () => {
  await fails(shopper('tryon_start', { p_product: dress.id, p_photo: photo }), 'NO_TRYON')
  await fails(shopper('brand_set_tryon', { p_product: dress.id, p_image: `${dress.brand_id}/flat.webp`, p_category: 'one-pieces' }), 'PRODUCT_NOT_FOUND')
  await fails(owner('brand_set_tryon', { p_product: dress.id, p_image: 'someone-else/flat.webp', p_category: 'one-pieces' }), 'BAD_IMAGE')
  await fails(owner('brand_set_tryon', { p_product: dress.id, p_image: `${dress.brand_id}/flat.webp`, p_category: 'shoes' }), 'BAD_CATEGORY')
  await owner('brand_set_tryon', { p_product: dress.id, p_image: `${dress.brand_id}/flat.webp`, p_category: 'one-pieces' })
  const pd = await shopper('product_detail', { p_product: dress.id, p_store: baner.id })
  assert.deepEqual([pd.tryon, pd.tryon_category], [true, 'one-pieces'])
})

let job
test('a shopper starts a try-on from their own photo; the worker claims it once and finishes it', async () => {
  await fails(shopper('tryon_start', { p_product: dress.id, p_photo: 'someone-else/me.jpeg' }), 'BAD_PHOTO')
  await fails(shopper('tryon_start', { p_product: dress.id, p_photo: `${shopperId}/../x.jpeg` }), 'BAD_PHOTO')
  job = await shopper('tryon_start', { p_product: dress.id, p_photo: photo })
  assert.deepEqual([job.status, job.ahead], ['queued', 0])
  assert.equal((await shopper('tryon_info', {})).last_photo, photo)

  await assert.rejects(shopper('tryon_claim', { p_worker: 'me' }), 'shoppers cannot act as the worker')
  await assert.rejects(shopper('tryon_finish', { p_job: job.id, p_result: `${shopperId}/fake.png` }))
  const claimed = await worker('tryon_claim', { p_worker: 'gpu-1' })
  assert.deepEqual([claimed.id, claimed.person_photo, claimed.garment_image, claimed.category],
    [job.id, photo, `${dress.brand_id}/flat.webp`, 'one-pieces'])
  assert.equal(await worker('tryon_claim', { p_worker: 'gpu-2' }), null, 'nothing else waiting')
  assert.equal((await shopper('tryon_job', { p_job: job.id })).status, 'running')

  await worker('tryon_finish', { p_job: job.id, p_result: `${shopperId}/results/${job.id}.png` })
  const done = await shopper('tryon_job', { p_job: job.id })
  assert.deepEqual([done.status, done.result], ['done', `${shopperId}/results/${job.id}.png`])
  const [note] = await sql(`select title, data from notifications where user_id = $1 and kind = 'tryon_ready'`, [shopperId])
  assert.equal(note.data.product, dress.id)
  await fails(as(await user('919811101003'))('tryon_job', { p_job: job.id }), 'TRYON_NOT_FOUND')
})

test('a job whose worker died is handed out again, and given up after 3 attempts', async () => {
  const j = await shopper('tryon_start', { p_product: dress.id, p_photo: photo })
  for (let attempt = 1; attempt <= 3; attempt++) {
    assert.equal((await worker('tryon_claim', { p_worker: `gpu-${attempt}` })).id, j.id)
    await sql(`update tryon_jobs set started_at = now() - interval '11 minutes' where id = $1`, [j.id])
  }
  assert.equal(await worker('tryon_claim', { p_worker: 'gpu-4' }), null)
  const gave = await shopper('tryon_job', { p_job: j.id })
  assert.equal(gave.status, 'failed')
  assert.match(gave.error, /clear, front-facing photo/)
})

test('the daily limit counts only try-ons that did not fail, and the switch turns it off', async () => {
  assert.equal((await shopper('tryon_info', {})).left_today, 4, 'one done, one failed')
  for (let i = 0; i < 4; i++) await shopper('tryon_start', { p_product: dress.id, p_photo: photo })
  await fails(shopper('tryon_start', { p_product: dress.id, p_photo: photo }), 'TRYON_LIMIT')
  await sql(`update app_config set value = 'false' where key = 'tryon_enabled'`)
  await fails(shopper('tryon_start', { p_product: dress.id, p_photo: photo }), 'TRYON_OFF')
  await sql(`update app_config set value = 'true' where key = 'tryon_enabled'`)
})

test('old photos are handed to the worker for deletion; a shopper can delete theirs now', async () => {
  await sql(`update tryon_jobs set created_at = now() - interval '31 days' where id = $1`, [job.id])
  const expired = await worker('tryon_expired', {})
  assert.deepEqual(expired.map((e) => e.id), [job.id])
  assert.deepEqual(expired[0].paths, [photo, `${shopperId}/results/${job.id}.png`])
  await worker('tryon_purge', { p_ids: [job.id] })
  assert.deepEqual(await worker('tryon_expired', {}), [])

  const gone = await shopper('tryon_forget', {})
  assert.ok(gone.length > 0 && gone.every((p) => p.startsWith(`${shopperId}/`)))
  assert.equal((await shopper('tryon_info', {})).last_photo, null)
})

test('only the payment Edge Function may record a gift card\'s Razorpay order', async () => {
  const card = await shopper('buy_gift_card', { p_amount: 50000, p_phone: '9811101009' })
  await assert.rejects(shopper('register_gift_card_payment', { p_card: card.gift_card_id, p_provider_order: 'order_EVIL' }))
  await worker('register_gift_card_payment', { p_card: card.gift_card_id, p_provider_order: 'order_OK' })
})
