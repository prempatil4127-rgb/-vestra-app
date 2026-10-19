// Store Console phase 3: cycle counts. A daily shelf list, blind counts, a recount by someone else on a mismatch, and
// approval (assistant manager for small differences, store manager for any) before stock changes.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001'))
const manager = as(await user('919000000002'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, role, name) => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: role, p_name: name })
  return as(await user('91' + phone))
}
const asha = await person('9811400031', 'store_staff', 'Asha')
const dev = await person('9811400032', 'store_staff', 'Dev')
const priya = await person('9811400033', 'assistant_store_manager', 'Priya')
const [item] = await sql(`select s.id, s.barcode, s.price from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'`)
const [{ bin_code: shelf }] = await sql('select bin_code from inventory where store_id = $1 and sku_id = $2', [baner.id, item.id])
const onShelf = async () => (await sql(`select ss.sku_id, ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id
                                         where l.store_id = $1 and l.code = $2 and ss.qty > 0`, [baner.id, shelf]))
const qtyHere = async () => (await onShelf()).find((r) => r.sku_id === item.id).qty
const onHand = async () => (await sql('select on_hand from inventory where store_id = $1 and sku_id = $2', [baner.id, item.id]))[0].on_hand
const task = async (who) => (await who('store_counts')).to_count.find((t) => t.shelf === shelf)
const exact = async () => (await onShelf()).map((r) => ({ sku_id: r.sku_id, qty: r.qty }))
const balanced = async () => assert.deepEqual(await admin('ops_stock_mismatches', { p_store: baner.id }), [])

test('the daily list holds up to 10 shelves; counts are blind', async () => {
  const list = await asha('store_counts')
  assert.equal(list.to_count.length, 10)
  assert.deepEqual(list.review, [], 'pickers don\'t see approvals')
  const first = list.to_count[0]
  const started = await asha('store_count_start', { p_task: first.id })
  assert.ok(started.items.length > 0)
  assert.ok(started.items.every((i) => !('qty' in i) && !('expected' in i)), 'no numbers shown')
  await fails(dev('store_count_start', { p_task: first.id }), 'BEING_COUNTED')
})

test('a count that matches closes the shelf and clears its not-on-shelf flag', async () => {
  await sql(`update count_tasks set status = 'done', done_at = now() where status <> 'done'`)  // empty today's list
  await sql(`update shelf_stock set flagged_at = now() where sku_id = $1 and location_id =
             (select id from store_locations where store_id = $2 and code = $3)`, [item.id, baner.id, shelf])
  const t = await task(asha)
  assert.equal(t.reason, 'not_on_shelf', 'a flagged shelf joins today\'s list')
  await asha('store_count_start', { p_task: t.id })
  assert.deepEqual(await asha('store_count_submit', { p_task: t.id, p_counts: await exact() }), { status: 'done' })
  const [{ n }] = await sql('select count(*)::int as n from shelf_stock where flagged_at is not null')
  assert.equal(n, 0)
  assert.equal((await manager('store_counts')).accuracy.matched > 0, true)
})

test('a mismatch goes to a recount by someone else, then to approval; small ones by the assistant manager', async () => {
  await sql(`update count_tasks set done_at = now() - interval '40 days' where location_id =
             (select id from store_locations where store_id = $1 and code = $2)`, [baner.id, shelf])
  await sql(`update count_tasks set status = 'done', done_at = now() where status <> 'done'`)  // make room on the list
  await sql(`update count_tasks set due_on = current_date - 1 where reason = 'scheduled'`)
  await sql(`update app_config set value = '100' where key = 'count_daily_shelves'`)  // every shelf due fits on the list
  const t = await task(asha)
  assert.ok(t, 'due again after a month')
  const before = await qtyHere()
  const counts = (await exact()).map((c) => c.sku_id === item.id ? { ...c, qty: c.qty - 2 } : c)
  await asha('store_count_start', { p_task: t.id })
  assert.deepEqual(await asha('store_count_submit', { p_task: t.id, p_counts: counts }), { status: 'recount' })
  assert.equal(await onHand() > 0, true)
  assert.equal(await qtyHere(), before, 'no stock change yet')

  assert.equal((await task(asha)).can_count, false)
  await fails(asha('store_count_start', { p_task: t.id }), 'RECOUNT_BY_SOMEONE_ELSE')
  await dev('store_count_start', { p_task: t.id })
  assert.deepEqual(await dev('store_count_submit', { p_task: t.id, p_counts: counts }), { status: 'review' })

  const review = (await priya('store_counts')).review.find((r) => r.id === t.id)
  assert.deepEqual(review.diff, { pieces: 2, value: 2 * Number(item.price), small: 2 * Number(item.price) <= 200000 })
  assert.deepEqual(review.lines.map((l) => l.diff), [-2])
  await fails(asha('store_count_decide', { p_task: t.id, p_approve: true }), 'NOT_ALLOWED')

  const stock = await onHand()
  await priya('store_count_decide', { p_task: t.id, p_approve: true })
  assert.equal(await qtyHere(), before - 2)
  assert.equal(await onHand(), stock - 2)
  const [m] = await sql(`select change, reason from inventory_movements where ref_id = $1`, [t.id])
  assert.deepEqual(m, { change: -2, reason: 'adjust' })
  await balanced()
})

test('big differences need the store manager; rejecting sends the shelf back for a recount', async () => {
  await sql(`update count_tasks set done_at = now() - interval '40 days' where location_id =
             (select id from store_locations where store_id = $1 and code = $2)`, [baner.id, shelf])
  await sql(`update count_tasks set status = 'done', done_at = now() where status <> 'done'`)
  const t = await task(asha)
  const counts = (await exact()).map((c) => c.sku_id === item.id ? { ...c, qty: c.qty + 6 } : c)
  await asha('store_count_start', { p_task: t.id })
  await asha('store_count_submit', { p_task: t.id, p_counts: counts })
  await dev('store_count_start', { p_task: t.id })
  await dev('store_count_submit', { p_task: t.id, p_counts: counts })
  await fails(priya('store_count_decide', { p_task: t.id, p_approve: true }), 'NEEDS_MANAGER')

  await manager('store_count_decide', { p_task: t.id, p_approve: false })
  assert.equal((await task(dev)).status, 'recount')
  await dev('store_count_start', { p_task: t.id })
  await dev('store_count_submit', { p_task: t.id, p_counts: counts })
  const before = await qtyHere()
  await manager('store_count_decide', { p_task: t.id, p_approve: true })
  assert.equal(await qtyHere(), before + 6)
  await balanced()
  const acc = (await manager('store_counts')).accuracy
  assert.ok(acc.worst.some((w) => w.shelf === shelf))
})
