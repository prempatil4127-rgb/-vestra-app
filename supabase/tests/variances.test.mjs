// Store variance phase 1: every cycle count has a CC ID and one variance (VAR ID) with its items, loss and gain, and
// a history; a count with no difference closes it as auto-approved.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)

const admin = as(await user('919000000001'))
const managerId = await user('919000000002')
const manager = as(managerId)
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const person = async (phone, name, role = 'store_staff') => {
  await admin('ops_store_add_person', { p_store: baner.id, p_phone: phone, p_role: role, p_name: name })
  return as(await user('91' + phone))
}
const asha = await person('9811400041', 'Asha')
const dev = await person('9811400042', 'Dev')
const priya = await person('9811400043', 'Priya', 'assistant_store_manager')
const fails = (p, code) => assert.rejects(p, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})
const exact = async (t) => (await sql(`select ss.sku_id, ss.qty from shelf_stock ss join count_tasks t on t.location_id = ss.location_id
                                        where t.id = $1 and ss.qty > 0 order by ss.qty desc, ss.sku_id`, [t]))
const variance = async (t) => (await sql('select * from variances where count_task_id = $1', [t]))[0]
const events = async (v) => (await sql('select kind from variance_events where variance_id = $1 order by id', [v.id])).map((e) => e.kind)

test('counts get store-wise CC IDs', async () => {
  const list = (await asha('store_counts')).to_count
  const codes = (await sql('select code from count_tasks where store_id = $1 order by code', [baner.id])).map((r) => r.code)
  assert.ok(list.length > 0)
  assert.ok(codes.every((c) => /^CC-BAN01-\d{6}$/.test(c)), codes[0])
  assert.equal(new Set(codes).size, codes.length)
})

test('a count with no difference closes its variance as auto-approved', async () => {
  const [t] = (await asha('store_counts')).to_count
  await asha('store_count_start', { p_task: t.id })
  await asha('store_count_submit', { p_task: t.id, p_counts: await exact(t.id) })
  const v = await variance(t.id)
  assert.match(v.code, /^VAR-BAN01-\d{6}$/)
  assert.equal(v.status, 'auto_approved')
  assert.equal(v.source, 'cycle_count')
  assert.deepEqual([v.loss_pieces, v.gain_pieces], [0, 0])
  assert.deepEqual(await events(v), ['auto_approved'])
  assert.ok((await sql('select count(*)::int as n from variance_lines where variance_id = $1', [v.id]))[0].n > 0)
})

test('a difference is pending with its loss, keeps one ID through a count-again, and closes as approved', async () => {
  const [t] = (await asha('store_counts')).to_count
  const counts = (await exact(t.id)).map((c, i) => ({ ...c, qty: i === 0 ? c.qty - 2 : c.qty }))
  const [{ price, commission_pct }] = await sql(`select s.price, b.commission_pct from skus s join products p on p.id = s.product_id
                                                 join brands b on b.id = p.brand_id where s.id = $1`, [counts[0].sku_id])
  await asha('store_count_start', { p_task: t.id })
  const handed = await asha('store_count_submit', { p_task: t.id, p_counts: counts })
  assert.equal(handed.status, 'recount')
  assert.match(handed.code, /^CC-BAN01-\d{6}$/)
  assert.deepEqual(handed.summary, { loss_pieces: 2, loss_value: 2 * Number(price), gain_pieces: 0, gain_value: 0 })
  assert.equal(await variance(t.id), undefined, 'a first-count mismatch is only a recount, not a variance yet')

  await dev('store_count_start', { p_task: t.id })
  await dev('store_count_submit', { p_task: t.id, p_counts: counts })
  let v = await variance(t.id)
  assert.equal(v.status, 'pending')
  const review = (await manager('store_counts')).review.find((r) => r.id === t.id)
  assert.equal(review.variance, v.code)
  assert.equal(review.summary.loss_pieces, 2)
  assert.equal(v.loss_pieces, 2)
  assert.equal(Number(v.loss_value), 2 * Number(price))
  assert.equal(Number(v.loss_cost), 2 * Math.round(Number(price) * (1 - Number(commission_pct) / 100)))
  assert.equal(v.gain_pieces, 0)

  await manager('store_count_decide', { p_task: t.id, p_action: 'count_again' })
  await dev('store_count_start', { p_task: t.id })
  await dev('store_count_submit', { p_task: t.id, p_counts: counts })
  await manager('store_count_decide', { p_task: t.id, p_action: 'approve' })
  v = await variance(t.id)
  assert.equal(v.status, 'approved')
  assert.equal(v.decided_by, managerId)
  assert.deepEqual(await events(v), ['raised', 'count_again', 'recounted', 'approved'])
  assert.equal((await sql('select count(*)::int as n from variances where count_task_id = $1', [t.id]))[0].n, 1)
})

test('an assistant manager can decline any size; stock stays and the variance closes as declined with the reason', async () => {
  const [t] = (await asha('store_counts')).to_count
  const counts = (await exact(t.id)).map((c, i) => ({ ...c, qty: i === 0 ? c.qty + 40 : c.qty }))
  await asha('store_count_start', { p_task: t.id })
  await asha('store_count_submit', { p_task: t.id, p_counts: counts })
  await dev('store_count_start', { p_task: t.id })
  await dev('store_count_submit', { p_task: t.id, p_counts: counts })
  const review = (await priya('store_counts')).review.find((r) => r.id === t.id)
  assert.equal(review.can_approve, true, 'no size limit for assistant managers')

  const stock = await sql('select sku_id, on_hand from inventory where store_id = $1 order by sku_id', [baner.id])
  await fails(priya('store_count_decide', { p_task: t.id, p_action: 'decline' }), 'NOTE_NEEDED')
  await fails(priya('store_count_decide', { p_task: t.id, p_action: 'maybe' }), 'BAD_ACTION')
  await fails(asha('store_count_decide', { p_task: t.id, p_action: 'decline', p_note: 'x' }), 'NOT_ALLOWED')
  await priya('store_count_decide', { p_task: t.id, p_action: 'decline', p_note: 'Pieces from R020 were here' })
  assert.deepEqual(await sql('select sku_id, on_hand from inventory where store_id = $1 order by sku_id', [baner.id]), stock)

  const [task] = await sql('select status, outcome from count_tasks where id = $1', [t.id])
  assert.deepEqual(task, { status: 'done', outcome: 'declined' })
  const v = await variance(t.id)
  assert.equal(v.status, 'declined')
  assert.equal(v.note, 'Pieces from R020 were here')
  assert.equal(v.gain_pieces, 40)
  assert.deepEqual(await events(v), ['raised', 'declined'])
  const [last] = await sql('select note from variance_events where variance_id = $1 order by id desc limit 1', [v.id])
  assert.equal(last.note, 'Pieces from R020 were here')
})

test('VAR numbers run per store', async () => {
  const codes = (await sql('select code from variances where store_id = $1 order by code', [baner.id])).map((r) => r.code)
  assert.deepEqual(codes, ['VAR-BAN01-000001', 'VAR-BAN01-000002', 'VAR-BAN01-000003'])
})
