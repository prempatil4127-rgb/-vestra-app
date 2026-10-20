// Moving a whole shelf: to another shelf, or each item into its planogram bins, with a preview first.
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
const [eyeliner] = await sql(`select s.id, v.bin_code as shelf from skus s join products p on p.id = s.product_id
                              join inventory v on v.sku_id = s.id and v.store_id = $1 where p.title = 'Liquid Eyeliner'`, [baner.id])
const onShelf = async (code) => (await sql(`select ss.sku_id, ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id
                                             where l.store_id = $1 and l.code = $2 and ss.qty > 0 order by ss.sku_id`, [baner.id, code]))
const balanced = async () => assert.deepEqual(await admin('ops_stock_mismatches', { p_store: baner.id }), [])

test('a preview lists the moves and changes nothing; applying moves the whole shelf and its pick faces', async () => {
  const before = await onShelf(eyeliner.shelf)
  assert.ok(before.length > 0)
  await manager('store_add_shelves', { p_codes: ['M-01-1'] })
  const preview = await manager('store_move_shelf', { p_from: eyeliner.shelf, p_to: 'm-01-1' })
  assert.equal(preview.applied, false)
  assert.equal(preview.moved.reduce((n, m) => n + m.qty, 0), before.reduce((n, r) => n + r.qty, 0))
  assert.deepEqual(await onShelf(eyeliner.shelf), before, 'nothing moved yet')

  const done = await manager('store_move_shelf', { p_from: eyeliner.shelf, p_to: 'M-01-1', p_apply: true })
  assert.equal(done.applied, true)
  assert.deepEqual(await onShelf(eyeliner.shelf), [])
  assert.deepEqual(await onShelf('M-01-1'), before)
  const [{ bin_code }] = await sql('select bin_code from inventory where store_id = $1 and sku_id = $2', [baner.id, eyeliner.id])
  assert.equal(bin_code, 'M-01-1', 'the pick face followed')
  await balanced()
  await fails(manager('store_move_shelf', { p_from: 'M-01-1', p_to: 'M-01-1' }), 'SAME_SHELF')
  await fails(manager('store_move_shelf', { p_from: 'NOPE' }), 'SHELF_NOT_FOUND')
})

test('to the planogram: each item into its own bins, split when a bin fills; what has no bin stays and says why', async () => {
  await admin('ops_add_rack', { p_store: baner.id, p_series: 'B', p_capacity: 3 })
  const qty = (await onShelf('M-01-1')).find((r) => r.sku_id === eyeliner.id).qty
  const r = await manager('store_move_shelf', { p_from: 'M-01-1', p_apply: true })
  const mine = r.moved.filter((m) => m.item.startsWith('Liquid Eyeliner'))
  assert.equal(mine.reduce((n, m) => n + m.qty, 0), qty, 'all the eyeliners went into B bins')
  assert.ok(mine.every((m) => m.to.startsWith('VS-B1-') && m.qty <= 3))
  assert.equal(new Set(mine.map((m) => m.to)).size, Math.ceil(qty / 3), 'split across bins of 3')
  const kept = await onShelf('M-01-1')
  assert.equal(r.stayed.reduce((n, s) => n + s.qty, 0), kept.reduce((n, k) => n + k.qty, 0), 'everything else stayed, and is listed')
  assert.ok(r.stayed.every((s) => s.why.startsWith('No free bin')))
  await balanced()
})

test('a planogram bin only takes items that belong there', async () => {
  await manager('store_add_shelves', { p_codes: ['M-01-2'] })
  const [other] = await sql(`select s.id from skus s join products p on p.id = s.product_id where p.title = 'Matte Lip Tint' limit 1`)
  await manager('store_count', { p_sku: other.id, p_counted: 50 })
  await manager('store_move_stock', { p_sku: other.id, p_from: 'RECEIVING', p_to: 'M-01-2', p_qty: 2 })
  const eyelinerBin = (await sql(`select l.code from shelf_stock ss join store_locations l on l.id = ss.location_id
                                  where ss.sku_id = $1 and l.rack_id is not null and ss.qty > 0 order by l.code limit 1`, [eyeliner.id]))[0].code
  const r = await manager('store_move_shelf', { p_from: 'M-01-2', p_to: eyelinerBin, p_apply: true })
  assert.deepEqual(r.moved, [])
  assert.match(r.stayed[0].why, /Doesn't belong on VS-B1-/)
  await balanced()
})

test('by the piece: only the chosen items, and only that many of each', async () => {
  await manager('store_add_shelves', { p_codes: ['M-02-1', 'M-02-2'] })
  const [a, b] = await sql(`select s.id from skus s join products p on p.id = s.product_id
                            where p.title in ('Satin Slip Dress', 'Linen Co-ord Set') order by p.title, s.sku_code limit 2`)
  for (const x of [a, b]) {
    await manager('store_count', { p_sku: x.id, p_counted: 40 })
    await manager('store_move_stock', { p_sku: x.id, p_from: 'RECEIVING', p_to: 'M-02-1', p_qty: 5 })
  }
  await fails(manager('store_move_shelf', { p_from: 'M-02-1', p_to: 'M-02-2', p_items: [] }), 'NO_ITEMS')
  await fails(manager('store_move_shelf', { p_from: 'M-02-1', p_to: 'M-02-2', p_items: [{ sku_id: a.id, qty: 6 }] }), 'NOT_ENOUGH_HERE')
  await fails(manager('store_move_shelf', { p_from: 'M-02-1', p_to: 'M-02-2', p_items: [{ sku_id: a.id, qty: 0 }] }), 'BAD_QTY')
  const r = await manager('store_move_shelf', { p_from: 'M-02-1', p_to: 'M-02-2', p_apply: true, p_items: [{ sku_id: a.id, qty: 3 }] })
  assert.deepEqual(r.moved.map((m) => [m.qty, m.to]), [[3, 'M-02-2']])
  const left = Object.fromEntries((await onShelf('M-02-1')).map((x) => [x.sku_id, x.qty]))
  assert.deepEqual([left[a.id], left[b.id]], [2, 5], 'two of the first stay, the other item untouched')
  assert.deepEqual((await onShelf('M-02-2')).map((x) => [x.sku_id, x.qty]), [[a.id, 3]])
  await balanced()
})
