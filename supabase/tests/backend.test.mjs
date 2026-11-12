// End-to-end checks of the backend rules, run against the real migrations in PGlite.
// npm run test:db
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()

const BANER = { lat: 18.5620, lng: 73.7900 }
const BANER_STORE = { lat: 18.5590, lng: 73.7868 }
const MEGAPOLIS = { lat: 18.5802, lng: 73.6932 }
const HINJEWADI_STORE = { lat: 18.5880, lng: 73.7130 }
const KOREGAON_PARK = { lat: 18.5362, lng: 73.8940 }

const signUp = async (phone) => (await db.query('insert into auth.users (phone) values ($1) returning id', [phone])).rows[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)
const sql = async (q, p) => (await db.query(q, p)).rows
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})
const sku = async (title, size, colour) => (await sql(
  `select s.id, s.sku_code, s.barcode from skus s join products p on p.id = s.product_id
   where p.title = $1 and s.size = $2 and ($3::text is null or s.colour = $3)`, [title, size, colour ?? null]))[0]
const stock = async (storeCode, skuId) => (await sql(
  `select on_hand, reserved from inventory v join stores s on s.id = v.store_id where s.code = $1 and v.sku_id = $2`,
  [storeCode, skuId]))[0]

const admin = as(await signUp('919000000001'))
const manager = as(await signUp('919000000002'))
const riderId = await signUp('919000000004')
const rider = as(riderId)
const hjwRider = as(await signUp('919000000005'))
const brand = as(await signUp('919000000006'))
const asha = as(await signUp('919812345678'))
const vikram = as(await signUp('919823456789'))
const neha = as(await signUp('919834567890'))

const dress = await sku('Satin Slip Dress', 'M')
const lipTint = await sku('Matte Lip Tint', 'Free', 'Brick')
const tee = await sku('Oversized Graphic Tee', 'M', 'Washed Black')

let ashaAddress, ashaOrder, vikramAddress, nehaAddress

test('staff invites give roles on first login', async () => {
  assert.equal((await admin('me')).role, 'admin')
  const m = await manager('me')
  assert.equal(m.role, 'store_manager')
  assert.equal(m.store.code, 'PNQ-BAN-01')
  assert.equal((await rider('me')).rider.kyc_status, 'approved')
  assert.equal((await brand('me')).brands[0].name, 'Kesari Studio')
  const me = await asha('me')
  assert.equal(me.role, 'customer')
  assert.equal(me.settings.env, 'dev')
})

test('serviceability: Baner and Hinjewadi yes, Koregaon Park not yet', async () => {
  const baner = await asha('serviceability', { p_lat: BANER.lat, p_lng: BANER.lng })
  assert.equal(baner.serviceable, true)
  assert.equal(baner.store_name, 'Vestra Baner')
  assert.equal(baner.drone_available, false)
  const pad = await asha('serviceability', { p_lat: MEGAPOLIS.lat, p_lng: MEGAPOLIS.lng })
  assert.equal(pad.store_name, 'Vestra Hinjewadi')
  assert.equal(pad.drone_available, true)
  assert.equal((await asha('serviceability', { p_lat: KOREGAON_PARK.lat, p_lng: KOREGAON_PARK.lng })).serviceable, false)
  await fails(asha('serviceability', { p_lat: 200, p_lng: 0 }), 'BAD_LOCATION')
})

test('addresses are saved with their store and drone pad', async () => {
  await fails(asha('save_address', { p: { lat: BANER.lat, lng: BANER.lng, flat: ' ' } }), 'FLAT_REQUIRED')
  await asha('update_profile', { p_full_name: 'Asha Kulkarni', p_language: 'mr' })
  ashaAddress = await asha('save_address', { p: { ...BANER, label: 'Home', society: 'Sai Radiance', tower: 'B',
                                                  flat: '702', landmark: 'Near Baner Gaon' } })
  assert.equal(ashaAddress.serviceable, true)
  assert.equal(ashaAddress.is_default, true)
  vikramAddress = await vikram('save_address', { p: { ...BANER, flat: '12' } })
  nehaAddress = await neha('save_address', { p: { ...MEGAPOLIS, society: 'Megapolis Sparklet', flat: 'C-1104' } })
  assert.equal(nehaAddress.drone_available, true)
  assert.equal((await asha('my_addresses')).length, 1)
})

test('browse, search and product detail show only sellable stock', async () => {
  const store = ashaAddress.store_id
  const all = await asha('browse', { p_store: store, p_limit: 100 })
  const [{ live }] = await sql(`select count(*)::int as live from products where status = 'live'`)
  assert.equal(all.length, live, 'live products only (one is still in review)')
  assert.equal((await asha('browse', { p_store: store })).length, 40, 'a page is 40 by default')
  assert.ok(all.every((p) => p.in_stock))
  assert.deepEqual((await asha('browse', { p_store: store, p_category: 'beauty' })).map((p) => p.category).sort(),
    ['beauty-body', 'beauty-eyes-liner', 'beauty-eyes-liner', 'beauty-eyes-liner', 'beauty-eyes-shadow', 'beauty-face',
     'beauty-fragrance-perfume', 'beauty-lips-lipstick', 'beauty-lips-tint', 'beauty-nails', 'beauty-skin-cleanser',
     'beauty-skin-serum', 'beauty-skin-sunscreen', 'beauty-skin-sunscreen'], 'sub-categories count under their catalog')
  const typo = await asha('browse', { p_store: store, p_query: 'kajall' })
  assert.equal(typo[0].title, 'Smudge-proof Kajal')
  assert.ok((await asha('browse', { p_store: store, p_query: 'party' })).length >= 5)
  const detail = await asha('product_detail', { p_product: all.find((p) => p.title === 'Satin Slip Dress').id, p_store: store })
  assert.equal(detail.skus.find((s) => s.size === 'XS').available, 0, 'seeded sold-out size')
  assert.deepEqual(detail.skus.map((s) => s.size), ['XS', 'S', 'M', 'L'])
  const review = (await sql(`select id from products where status = 'in_review'`))[0].id
  await fails(asha('product_detail', { p_product: review }), 'PRODUCT_NOT_FOUND')
})

test('quote prices the bag on the server, with free delivery and coupons', async () => {
  const items = [{ sku_id: dress.id, qty: 1 }, { sku_id: lipTint.id, qty: 1 }]
  const q = await asha('quote_order', { p_address: ashaAddress.id, p_items: items, p_coupon: 'pune20' })
  assert.equal(q.subtotal, 129900 + 34900)
  assert.equal(q.delivery_fee, 0, 'free above Rs 999')
  assert.equal(q.discount, 30000, '20% capped at Rs 300')
  assert.equal(q.total, 134800)
  const small = await asha('quote_order', { p_address: ashaAddress.id, p_items: [{ sku_id: lipTint.id, qty: 1 }],
                                            p_coupon: 'WELCOME100' })
  assert.equal(small.delivery_fee, 2900)
  assert.match(small.coupon_error, /Add items worth Rs 450 more/)
  const greedy = await asha('quote_order', { p_address: ashaAddress.id, p_items: [{ sku_id: dress.id, qty: 9 }] })
  assert.equal(greedy.ok, false)
  assert.equal(greedy.lines[0].status, 'bad_qty')
})

test('a rider goes online; KYC and active orders are enforced', async () => {
  const jobs = await rider('rider_set_online', { p_online: true, p_lat: BANER_STORE.lat, p_lng: BANER_STORE.lng })
  assert.equal(jobs.online, true)
  await hjwRider('rider_set_online', { p_online: true, p_lat: HINJEWADI_STORE.lat, p_lng: HINJEWADI_STORE.lng })
  await sql(`update rider_profiles set kyc_status = 'pending' where user_id = $1`, [riderId])
  await fails(rider('rider_set_online', { p_online: true }), 'KYC_PENDING')
  await sql(`update rider_profiles set kyc_status = 'approved' where user_id = $1`, [riderId])
})

test('pay-at-door order with try-on: store, rider, OTP and stock all line up', async () => {
  const before = await stock('PNQ-BAN-01', dress.id)
  const placed = await asha('place_order', {
    p_address: ashaAddress.id, p_items: [{ sku_id: dress.id, qty: 1 }, { sku_id: lipTint.id, qty: 1 }],
    p_mode: 'rider', p_try_at_door: true, p_payment: 'pay_at_door', p_coupon: 'PUNE20' })
  ashaOrder = placed.order_id
  assert.deepEqual([placed.status, placed.pay_now], ['placed', 5000], 'try at the door: the Rs 50 fee is paid online first')
  await asha('dev_pay', { p_order: ashaOrder })
  assert.equal((await asha('order_detail', { p_order: ashaOrder })).status, 'confirmed', 'then it confirms')
  assert.match(placed.order_no, /^VT-\d{6}$/)
  assert.equal((await stock('PNQ-BAN-01', dress.id)).reserved, before.reserved + 1)

  // Rider gets the offer and accepts.
  let jobs = await rider('rider_jobs')
  assert.equal(jobs.offer.order_no, placed.order_no)
  assert.ok(jobs.offer.pay.base > 0)
  jobs = await rider('rider_accept', { p_order: ashaOrder })
  assert.equal(jobs.active.length, 1)
  assert.equal(jobs.active[0].customer.phone_last4, '5678')
  assert.equal(jobs.active[0].drop.otp, undefined, 'riders never see the delivery code')

  // Store picks and packs; scans must match.
  const queue = await manager('store_queue')
  const entry = queue.find((o) => o.id === ashaOrder)
  assert.equal(entry.rider.status, 'assigned')
  await fails(rider('rider_pickup', { p_order: ashaOrder, p_code: placed.order_no }), 'NOT_PACKED')
  await manager('store_start_picking', { p_order: ashaOrder })
  await fails(manager('store_mark_packed', { p_order: ashaOrder, p_scanned: [dress.barcode] }), 'SCAN_MISMATCH')
  await fails(manager('store_mark_packed', { p_order: ashaOrder, p_scanned: [tee.barcode, lipTint.barcode] }), 'SCAN_MISMATCH')
  await manager('store_mark_packed', { p_order: ashaOrder, p_scanned: [dress.barcode, lipTint.sku_code.toLowerCase()] })

  // Rider scans the bag and leaves; stock leaves the store.
  await fails(rider('rider_pickup', { p_order: ashaOrder, p_code: 'VT-999999' }), 'WRONG_BAG')
  await rider('rider_pickup', { p_order: ashaOrder, p_code: placed.order_no.toLowerCase() })
  const after = await stock('PNQ-BAN-01', dress.id)
  assert.equal(after.on_hand, before.on_hand - 1)
  assert.equal(after.reserved, before.reserved)
  await rider('rider_ping', { p_lat: 18.5605, p_lng: 73.7880 })
  assert.ok((await asha('order_detail', { p_order: ashaOrder })).delivery.rider_location)

  // Arrival is checked against the address.
  await fails(rider('rider_arrived', { p_order: ashaOrder, p_lat: 18.5800, p_lng: 73.8100 }), 'TOO_FAR')
  await rider('rider_arrived', { p_order: ashaOrder, p_lat: BANER.lat, p_lng: BANER.lng })

  // Try-on: she keeps the dress and returns the lip tint.
  await rider('rider_start_tryon', { p_order: ashaOrder })
  const lipLine = jobs.active[0].items.find((i) => i.sku_id === lipTint.id)
  const bill = await rider('rider_finalize', { p_order: ashaOrder, p_returned: [{ order_item_id: lipLine.id, qty: 1 }] })
  assert.equal(bill.final_total, 129900 - 30000 + 5000, 'kept dress, free delivery, discount kept, plus the try-at-door fee')
  assert.equal(bill.amount_due, 99900, 'the fee was paid online before')
  await fails(rider('rider_finalize', { p_order: ashaOrder, p_returned: [] }), 'ALREADY_FINALIZED')

  // Hand-over needs the UPI payment, then the right OTP.
  await fails(rider('rider_complete', { p_order: ashaOrder, p_otp: '0000' }), 'PAYMENT_PENDING')
  await rider('dev_pay_door', { p_order: ashaOrder })
  const otp = (await asha('order_detail', { p_order: ashaOrder })).delivery.otp
  const wrong = await rider('rider_complete', { p_order: ashaOrder, p_otp: otp === '1111' ? '2222' : '1111' })
  assert.deepEqual(wrong, { ok: false, error: 'BAD_OTP', attempts_left: 4 })
  assert.deepEqual(await rider('rider_complete', { p_order: ashaOrder, p_otp: otp }), { ok: true })

  const done = await asha('order_detail', { p_order: ashaOrder })
  assert.equal(done.status, 'delivered')
  assert.equal(done.payment_status, 'paid')
  assert.equal(done.can_return, true)
  assert.deepEqual(done.timeline.map((t) => t.status),
    ['confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on', 'delivered'])
  const earnings = await rider('rider_earnings_summary')
  assert.ok(earnings.today >= 3500)
  assert.equal((await rider('rider_jobs')).active.length, 0)
})

test('returned-at-door pieces go back on the shelf', async () => {
  const before = await stock('PNQ-BAN-01', lipTint.id)
  const returns = await manager('store_pending_returns')
  const r = returns.find((x) => x.kind === 'at_door')
  assert.equal(r.items.length, 1)
  await fails(manager('store_receive_return', { p_return: r.id, p_grades: [] }), 'BAD_GRADE')
  const res = await manager('store_receive_return', { p_return: r.id, p_grades: [{ return_item_id: r.items[0].id, grade: 'resell' }] })
  assert.equal(res.status, 'closed')
  assert.equal((await stock('PNQ-BAN-01', lipTint.id)).on_hand, before.on_hand + 1)
})

test('brand payouts: kept items minus commission, GST on commission, TCS and TDS', async () => {
  const today = (await sql(`select (now() at time zone 'Asia/Kolkata')::date::text as d`))[0].d
  const payouts = await admin('run_payouts', { p_start: today, p_end: today })
  const kesari = payouts.find((p) => p.brand === 'Kesari Studio')
  assert.equal(kesari.gross_sales, 129900)
  assert.equal(kesari.commission, 28578)
  assert.equal(kesari.tcs, 650)
  assert.equal(kesari.tds, 130)
  assert.equal(kesari.commission_gst, 5144)
  assert.equal(kesari.net, 129900 - 28578 - 5144 - 650 - 130)
  assert.ok(!payouts.find((p) => p.brand === 'Glow Ritual'), 'the returned lip tint earns nothing')
  await fails(brand('run_payouts', { p_start: today, p_end: today }), 'NOT_ALLOWED')
})

test('after-delivery return: refund starts when the store receives it', async () => {
  const detail = await asha('order_detail', { p_order: ashaOrder })
  const dressLine = detail.items.find((i) => i.sku_id === dress.id)
  await fails(asha('request_return', { p_order: ashaOrder, p_items: [{ order_item_id: dressLine.id, qty: 2 }], p_reason: 'Too big' }), 'BAD_RETURN_ITEM')
  await asha('request_return', { p_order: ashaOrder, p_items: [{ order_item_id: dressLine.id, qty: 1 }], p_reason: 'Too big' })
  const r = (await manager('store_pending_returns')).find((x) => x.kind === 'after_delivery')
  const res = await manager('store_receive_return', { p_return: r.id, p_grades: [{ return_item_id: r.items[0].id, grade: 'refresh' }] })
  assert.equal(res.refund, 129900)
  const after = await asha('order_detail', { p_order: ashaOrder })
  assert.equal(after.status, 'completed')
  assert.equal(after.refunds[0].status, 'processing')
})

test('online payment: confirmed only by the verified webhook, idempotent, amount checked', async () => {
  const placed = await vikram('place_order', { p_address: vikramAddress.id, p_items: [{ sku_id: tee.id, qty: 2 }],
                                               p_mode: 'rider', p_try_at_door: false, p_payment: 'online' })
  assert.equal(placed.status, 'placed')
  assert.equal(placed.total, 119800, 'Rs 599 x 2, free delivery above Rs 999')
  await assert.rejects(vikram('confirm_payment', { p_provider_order: 'x', p_provider_payment: 'y', p_method: 'upi',
                                                   p_amount: 1 }), (e) => e.status === 403, 'customers can\'t confirm payments')
  const begin = await vikram('begin_online_payment', { p_order: placed.order_id })
  assert.equal(begin.amount, 119800)
  await service('register_payment_order', { p_order: placed.order_id, p_provider_order: 'order_RZP1' })
  await fails(service('confirm_payment', { p_provider_order: 'order_RZP1', p_provider_payment: 'pay_1', p_method: 'upi', p_amount: 100 }), 'AMOUNT_MISMATCH')
  assert.deepEqual(await service('confirm_payment', { p_provider_order: 'order_RZP1', p_provider_payment: 'pay_1', p_method: 'upi', p_amount: 119800 }), { ok: true })
  assert.deepEqual(await service('confirm_payment', { p_provider_order: 'order_RZP1', p_provider_payment: 'pay_1', p_method: 'upi', p_amount: 119800 }), { ok: true, duplicate: true })
  const d = await vikram('order_detail', { p_order: placed.order_id })
  assert.equal(d.status, 'confirmed')
  assert.equal(d.payment_status, 'paid')

  // Cancelling a paid order releases stock and starts a refund.
  const reserved = (await stock('PNQ-BAN-01', tee.id)).reserved
  const cancelled = await vikram('cancel_order', { p_order: placed.order_id })
  assert.equal(cancelled.status, 'cancelled')
  assert.equal(cancelled.refunds[0].amount, 119800)
  assert.equal((await stock('PNQ-BAN-01', tee.id)).reserved, reserved - 2)
  await fails(vikram('cancel_order', { p_order: placed.order_id }), 'BAD_STATUS')

  // Refund processed by the Edge Function updates the order.
  const [todo] = (await service('refunds_to_process')).filter((r) => r.order_no === placed.order_no)
  assert.equal(todo.provider_payment_id, 'pay_1')
  await service('mark_refund', { p_refund: todo.refund_id, p_status: 'processed', p_provider_refund: 'rfnd_1' })
  assert.equal((await vikram('order_detail', { p_order: placed.order_id })).payment_status, 'refunded')
})

test('stock can never be oversold', async () => {
  await sql(`update inventory set on_hand = 1, reserved = 0 where sku_id = $1
             and store_id = (select id from stores where code = 'PNQ-BAN-01')`, [tee.id])
  await vikram('place_order', { p_address: vikramAddress.id, p_items: [{ sku_id: tee.id, qty: 1 }], p_mode: 'rider',
                                p_try_at_door: false, p_payment: 'pay_at_door' })
  await fails(asha('place_order', { p_address: ashaAddress.id, p_items: [{ sku_id: tee.id, qty: 1 }], p_mode: 'rider',
                                    p_try_at_door: false, p_payment: 'pay_at_door' }), 'BAG_CHANGED')
  await assert.rejects(sql(`update inventory set reserved = 5 where sku_id = $1`, [tee.id]), /check constraint/)
})

test('unpaid online orders expire and give their stock back', async () => {
  const placed = await asha('place_order', { p_address: ashaAddress.id, p_items: [{ sku_id: lipTint.id, qty: 2 }],
                                             p_mode: 'rider', p_try_at_door: false, p_payment: 'online' })
  const reserved = (await stock('PNQ-BAN-01', lipTint.id)).reserved
  await sql(`update orders set placed_at = now() - interval '20 minutes' where id = $1`, [placed.order_id])
  assert.equal(await service('expire_unpaid_orders'), 1)
  assert.equal((await stock('PNQ-BAN-01', lipTint.id)).reserved, reserved - 2)
  assert.equal((await asha('order_detail', { p_order: placed.order_id })).cancel_reason, 'Payment not completed')
})

test('drone order falls back to a rider when the flight is cancelled', async () => {
  const sunscreen = await sku('Sunscreen Gel SPF 50', 'Free')
  await fails(neha('place_order', { p_address: nehaAddress.id, p_items: [{ sku_id: sunscreen.id, qty: 1 }],
                                    p_mode: 'drone', p_try_at_door: true, p_payment: 'online' }), 'TRY_ON_RIDER_ONLY')
  await fails(neha('place_order', { p_address: nehaAddress.id, p_items: [{ sku_id: sunscreen.id, qty: 1 }],
                                    p_mode: 'drone', p_try_at_door: false, p_payment: 'pay_at_door' }), 'PAY_ONLINE_FOR_DRONE')
  const placed = await neha('place_order', { p_address: nehaAddress.id, p_items: [{ sku_id: sunscreen.id, qty: 1 }],
                                             p_mode: 'drone', p_try_at_door: false, p_payment: 'online' })
  assert.equal(placed.total, 39900 + 4900, 'drone fee always applies')
  await neha('dev_pay', { p_order: placed.order_id })
  let d = await neha('order_detail', { p_order: placed.order_id })
  assert.equal(d.status, 'confirmed')
  assert.equal(d.drone.status, 'requested')
  await neha('dev_drone', { p_order: placed.order_id, p_status: 'cancelled' })
  d = await neha('order_detail', { p_order: placed.order_id })
  assert.equal(d.delivery_mode, 'rider')
  assert.equal((await hjwRider('rider_jobs')).offer.order_no, placed.order_no, 'Hinjewadi rider gets the fallback')
})

test('access rules keep each person to their own data', async () => {
  await fails(vikram('order_detail', { p_order: ashaOrder }), 'ORDER_NOT_FOUND')
  const asUser = async (uid, q) => db.transaction(async (tx) => {
    await tx.query(`select set_config('request.jwt.claim.sub', $1, true)`, [uid])
    await tx.exec('set local role authenticated')
    return (await tx.query(q)).rows
  })
  const vikramId = (await vikram('me')).id
  const brandId = (await brand('me')).id
  assert.ok((await asUser(vikramId, 'select customer_id from orders')).every((o) => o.customer_id === vikramId))
  assert.equal((await asUser(vikramId, 'select * from deliveries d join orders o on o.id = d.order_id where o.customer_id <> auth.uid()')).length, 0)
  assert.equal((await asUser(vikramId, 'select * from brands')).length, 0, 'GSTIN and bank details stay private')
  assert.equal((await asUser(brandId, 'select * from orders')).length, 0)
  assert.equal((await asUser(brandId, 'select * from brands')).length, 1)
  await assert.rejects(asUser(vikramId, 'update inventory set on_hand = 999'), /permission denied/)
  await assert.rejects(asUser(vikramId, `update profiles set role = 'admin'`), /permission denied/)
  await assert.rejects(rpc(db, { role: 'anon' }, 'browse', { p_store: ashaAddress.store_id }), (e) => e.status === 403)
  await assert.rejects(vikram('_refund', { p_order: ashaOrder, p_amount: 1, p_reason: 'x' }), (e) => e.status === 403)
  await fails(vikram('store_queue'), 'NOT_ALLOWED')
  await fails(rider('ops_dashboard'), 'NOT_ALLOWED')
})

test('brand portal: bulk upload, review, approval and stock shipment', async () => {
  const bad = await brand('brand_bulk_import', { p_rows: [
    { title: 'Ok', category_slug: 'women-tops', size: 'M', colour: 'Red', mrp: '999', price: '799' },
    { title: 'Ikat Wrap Skirt', category_slug: 'women-capes', size: 'M', colour: 'Rust', mrp: '1299', price: '1499' },
  ] })
  assert.equal(bad.ok, false)
  assert.deepEqual(bad.errors.map((e) => `${e.row}:${e.field}`), ['1:title', '2:category_slug', '2:price'])
  assert.equal((await brand('brand_products', { p_status: 'draft' })).length, 0, 'nothing imported')

  const good = await brand('brand_bulk_import', { p_rows: [
    { title: 'Ikat Wrap Skirt', category_slug: 'women-bottoms', size: 'S', colour: 'Rust', colour_hex: '#A4462B',
      mrp: '1499', price: '1099.50', occasions: 'brunch|festive', barcode: '8909990000011',
      manufacturer: 'Kesari Studio Pvt. Ltd., 12 Laxmi Road, Pune 411030' },
    { title: 'Ikat Wrap Skirt', category_slug: 'women-bottoms', size: 'M', colour: 'Rust', colour_hex: '#A4462B',
      mrp: '1499', price: '1099.50', occasions: 'brunch|festive' },
  ] })
  assert.deepEqual(good, { ok: true, products: 1, skus: 2 })
  const [draft] = await brand('brand_products', { p_status: 'draft' })
  assert.equal(draft.skus[0].price, 109950)
  assert.deepEqual(draft.occasions, ['brunch', 'festive'])

  await brand('brand_submit_product', { p_product: draft.id })
  await fails(admin('ops_review_product', { p_product: draft.id, p_approve: false }), 'NOTE_REQUIRED')
  await admin('ops_review_product', { p_product: draft.id, p_approve: true })
  const store = ashaAddress.store_id
  const card = (await asha('browse', { p_store: store, p_query: 'ikat' }))[0]
  assert.equal(card.title, 'Ikat Wrap Skirt')
  assert.equal(card.in_stock, false, 'live but not stocked yet')

  const ship = await brand('brand_create_shipment', { p_store: store, p_items: draft.skus.map((s) => ({ sku_id: s.id, qty: 5 })) })
  const pending = (await manager('store_pending_shipments')).find((s) => s.id === ship.shipment_id)
  const got = await manager('store_receive_shipment', { p_shipment: pending.id, p_items: pending.items.map((i, n) => ({
    sku_id: i.sku_id, received: n === 0 ? 5 : 4, damaged: n === 0 ? 0 : 1 })) })
  assert.deepEqual(got, { received: 9, damaged: 1 })
  assert.equal((await asha('browse', { p_store: store, p_query: 'ikat' }))[0].in_stock, true)
  await fails(brand('brand_save_product', { p: { id: draft.id, title: 'Renamed', category_slug: 'women-bottoms',
                                                 skus: [{ size: 'S', colour: 'Rust', mrp: 1, price: 1 }] } }), 'LOCKED')
})

test('ops tools: dashboard, KYC, zones, settings and staff invites', async () => {
  const dash = await admin('ops_dashboard')
  assert.equal(dash.stores.length, 2)
  assert.ok(dash.today.orders >= 3)
  const zones = await admin('ops_zones')
  const z = zones[0]
  await fails(admin('ops_save_zone', { p: { ...z, area: { type: 'Point', coordinates: [73.7, 18.5] } } }), 'BAD_AREA')
  const saved = await admin('ops_save_zone', { p: { ...z, area: z.area, delivery_fee: 1900 } })
  assert.equal(saved.delivery_fee, 1900)
  await fails(admin('ops_set_config', { p_key: 'staff_invites', p_value: {} }), 'NOT_ALLOWED')
  await admin('ops_set_config', { p_key: 'offer_seconds', p_value: 25 })
  assert.deepEqual(await admin('admin_set_role', { p_phone: '98765 43210', p_role: 'rider', p_store_code: 'pnq-ban-01', p_name: 'Imran' }), { invited: true })
  const newRider = as(await signUp('919876543210'))
  assert.equal((await newRider('me')).rider.kyc_status, 'pending')
  await fails(newRider('rider_set_online', { p_online: true }), 'KYC_PENDING')
  const newRiderId = (await newRider('me')).id
  for (const t of ['selfie', 'aadhaar', 'pan', 'driving_licence', 'vehicle_rc', 'vehicle_photo', 'bank']) {
    await newRider('rider_save_kyc_doc', { p_type: t, p_path: `${newRiderId}/${t}.jpg` })
  }
  await newRider('rider_save_bio', { p: { date_of_birth: '1998-04-12', address: '12 Sus Road, Baner, Pune 411045', emergency_name: 'Farida Khan', emergency_phone: '9822012345', blood_group: 'B+' } })
  await admin('ops_set_rider_kyc', { p_user: newRiderId, p_status: 'approved' })
  assert.equal((await newRider('rider_set_online', { p_online: true })).online, true)
  await fails(manager('admin_set_role', { p_phone: '9876543210', p_role: 'admin' }), 'NOT_ALLOWED')
})

test('support tickets and notifications', async () => {
  const t = await asha('create_ticket', { p_subject: 'Refund', p_message: 'When will my refund arrive?', p_order: ashaOrder })
  await admin('reply_ticket', { p_ticket: t.id, p_message: 'It reaches your UPI within 2 hours.' })
  const [mine] = await asha('my_tickets')
  assert.equal(mine.messages.length, 2)
  assert.equal(mine.status, 'pending')
  const notes = await asha('my_notifications')
  assert.ok(notes.some((n) => n.kind === 'support_reply'))
  assert.ok(notes.some((n) => n.kind === 'delivered'))
  await asha('mark_notifications_read')
  assert.ok((await asha('my_notifications')).every((n) => n.read))
})

test('a free rider who comes back picks up an order that was waiting for a rider', async () => {
  await sql(`update rider_profiles set last_seen_at = now() - interval '10 minutes'
             where home_store_id = (select id from stores where code = 'PNQ-BAN-01')`)
  const kajal = await sku('Smudge-proof Kajal', 'Free')
  const placed = await vikram('place_order', { p_address: vikramAddress.id, p_items: [{ sku_id: kajal.id, qty: 1 }],
                                               p_mode: 'rider', p_try_at_door: false, p_payment: 'pay_at_door' })
  assert.notEqual((await rider('rider_jobs')).offer?.order_no, placed.order_no, 'nobody looked active, so nobody was asked')
  await rider('rider_ping', { p_lat: BANER_STORE.lat, p_lng: BANER_STORE.lng })
  await rider('rider_back_at_store', { p_lat: BANER_STORE.lat, p_lng: BANER_STORE.lng }) // back after the last delivery
  const [oldest] = await sql(`select o.order_no from orders o join deliveries d on d.order_id = o.id
                              where (d.status = 'pending' or d.offered_to = $1)
                                and o.store_id = (select id from stores where code = 'PNQ-BAN-01')
                              order by o.placed_at limit 1`, [riderId])
  assert.equal((await rider('rider_jobs')).offer?.order_no, oldest.order_no, 'the longest-waiting order goes first')
})
