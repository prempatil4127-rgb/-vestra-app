// Planogram: racks with VS bin codes, categories placed on rack columns by series, put-away to the bin the system
// picks (one item per bin, same item kept together, bins never over capacity), and auto-plan.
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
await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400061', p_role: 'store_staff', p_name: 'Meera' })
const picker = as(await user('919811400061'))
const sku = async (title) => (await sql(`select s.id, p.brand_id from skus s join products p on p.id = s.product_id
                                         where p.title = $1 order by s.sku_code limit 1`, [title]))[0]
const cat = async (slug) => (await sql('select id from categories where slug = $1', [slug]))[0].id
const eyeliner = await sku('Liquid Eyeliner')
const kajal = await sku('Smudge-proof Kajal')
const lipTint = await sku('Matte Lip Tint')
const receive = async (item, qty) => {
  const ship = await admin('brand_create_shipment', { p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty }] })
  await picker('store_receive_shipment', { p_shipment: ship.shipment_id, p_items: [{ sku_id: item.id, received: qty, damaged: 0 }] })
}
const waiting = async (item) => (await picker('store_stock', { p_view: 'put_away' })).find((x) => x.sku_id === item.id)
let plan, b1

test('racks get VS bin codes: four positions along each column, then the next column', async () => {
  await fails(manager('ops_add_rack', { p_store: baner.id, p_series: 'A' }), 'NOT_ALLOWED')
  plan = await admin('ops_add_rack', { p_store: baner.id, p_series: 'A' })
  const a1 = plan.racks.find((r) => r.code === 'VS-A1')
  assert.equal(a1.bins.length, 28)
  assert.deepEqual(a1.bins.slice(0, 5).map((b) => b.code), ['VS-A1-01-1A', 'VS-A1-01-1B', 'VS-A1-01-1C', 'VS-A1-01-1D', 'VS-A1-02-1A'])
  assert.equal(a1.bins.at(-1).code, 'VS-A1-07-1D')
  plan = await admin('ops_add_rack', { p_store: baner.id, p_series: 'a' })
  assert.ok(plan.racks.some((r) => r.code === 'VS-A2'), 'the next number in the series')
  plan = await admin('ops_add_rack', { p_store: baner.id, p_series: 'B' })
  b1 = plan.racks.find((r) => r.code === 'VS-B1')
  await fails(admin('ops_add_rack', { p_store: baner.id, p_series: 'B', p_number: 1 }), 'RACK_EXISTS')
  await fails(admin('ops_add_rack', { p_store: baner.id, p_series: 'BB' }), 'BAD_SERIES')
  assert.equal(plan.catalogs.find((c) => c.slug === 'beauty').series, 'B')
  assert.equal(plan.catalogs.find((c) => c.slug === 'footwear').series, 'S')
})

test('categories go on columns of racks of their own series, one category per column', async () => {
  const eyes = await cat('beauty-eyes')
  await fails(admin('ops_place_category', { p_rack: b1.id, p_category: await cat('women-dresses'), p_from: 3, p_to: 3 }), 'WRONG_SERIES')
  await fails(admin('ops_place_category', { p_rack: b1.id, p_category: eyes, p_from: 6, p_to: 9 }), 'BAD_COLUMNS')
  plan = await admin('ops_place_category', { p_rack: b1.id, p_category: eyes, p_from: 1, p_to: 2 })
  await fails(admin('ops_place_category', { p_rack: b1.id, p_category: await cat('beauty-skin'), p_from: 2, p_to: 3 }), 'COLUMNS_TAKEN')
  await fails(manager('ops_place_category', { p_rack: b1.id, p_category: eyes, p_from: 5, p_to: 5 }), 'NOT_ALLOWED')
  assert.deepEqual(plan.racks.find((r) => r.code === 'VS-B1').slots.map((s) => [s.category, s.col_from, s.col_to]), [['Eyes', 1, 2]])
})

test('put-away goes only to the bin the system picks; the same item stays together; items never share a bin', async () => {
  await receive(eyeliner, 3)
  let w = await waiting(eyeliner)
  assert.equal(w.putaway_to, 'VS-B1-01-1A')
  await fails(picker('store_putaway', { p_sku: eyeliner.id, p_shelf: 'VS-B1-01-1B', p_qty: 3 }), 'WRONG_BIN')
  await fails(picker('store_putaway', { p_sku: eyeliner.id, p_shelf: 'R020', p_qty: 3 }), 'WRONG_BIN')
  await picker('store_putaway', { p_sku: eyeliner.id, p_shelf: 'VS-B1-01-1A', p_qty: 3 })
  assert.equal((await picker('store_stock', { p_query: 'VS-B1-01-1A' }))[0].pick_face, 'VS-B1-01-1A', 'the bin becomes the pick face')

  await receive(kajal, 2)
  assert.equal((await waiting(kajal)).putaway_to, 'VS-B1-01-1B', 'another item gets its own bin')
  await fails(picker('store_putaway', { p_sku: kajal.id, p_shelf: 'VS-B1-01-1A', p_qty: 2 }), 'WRONG_BIN')
  await picker('store_putaway', { p_sku: kajal.id, p_shelf: 'VS-B1-01-1B', p_qty: 2 })

  await receive(eyeliner, 2)
  assert.equal((await waiting(eyeliner)).putaway_to, 'VS-B1-01-1A', 'more of the same item joins it')
  await fails(picker('store_move_stock', { p_sku: eyeliner.id, p_from: 'RECEIVING', p_to: 'VS-B1-01-1B', p_qty: 1 }), 'WRONG_BIN')
})

test('bins never go over capacity; the rest gets the next empty bin', async () => {
  await admin('ops_rack_capacity', { p_rack: b1.id, p_capacity: 4 })
  const w = await waiting(eyeliner)
  assert.deepEqual([w.putaway_to, w.putaway_room], ['VS-B1-01-1A', 1])
  await fails(picker('store_putaway', { p_sku: eyeliner.id, p_shelf: 'VS-B1-01-1A', p_qty: 2 }), 'BIN_FULL')
  await picker('store_putaway', { p_sku: eyeliner.id, p_shelf: 'VS-B1-01-1A', p_qty: 1 })
  assert.equal((await waiting(eyeliner)).putaway_to, 'VS-B1-01-1C')
  await picker('store_putaway', { p_sku: eyeliner.id, p_shelf: 'VS-B1-01-1C', p_qty: 1 })
  assert.deepEqual(await admin('ops_stock_mismatches', { p_store: baner.id }), [])
})

test('a category with no place yet goes to its series\' free columns by itself', async () => {
  await receive(lipTint, 1)
  assert.equal((await waiting(lipTint)).putaway_to, 'VS-B1-03-1A', 'beauty, after the columns placed for eyes')
  plan = await admin('ops_planogram', { p_store: baner.id })
  assert.ok(plan.unplaced.some((u) => u.name === 'Lip tints' && u.series === 'B' && u.has_racks))
})

test('a catalog\'s series can change per store', async () => {
  const beauty = (await admin('ops_planogram', { p_store: baner.id })).catalogs.find((c) => c.slug === 'beauty')
  plan = await admin('ops_set_series', { p_store: baner.id, p_catalog: beauty.id, p_series: 'J' })
  assert.equal(plan.catalogs.find((c) => c.slug === 'beauty').series, 'J')
  await fails(admin('ops_place_category', { p_rack: b1.id, p_category: await cat('beauty-skin'), p_from: 5, p_to: 5 }), 'WRONG_SERIES')
  plan = await admin('ops_set_series', { p_store: baner.id, p_catalog: beauty.id, p_series: '' })
  assert.equal(plan.catalogs.find((c) => c.slug === 'beauty').series, 'B')
  await fails(admin('ops_set_series', { p_store: baner.id, p_catalog: await cat('beauty-eyes'), p_series: 'B' }), 'NOT_A_CATALOG')
})

test('auto-plan shares each series\' columns by demand, with no gaps or overlaps, and only when applied', async () => {
  const { plan: proposal, planogram } = await admin('ops_planogram_auto', { p_store: baner.id })
  assert.equal(planogram, null, 'a preview changes nothing')
  assert.ok(proposal.length > 0)
  for (const series of ['A', 'B']) {
    const racks = (await admin('ops_planogram', { p_store: baner.id })).racks.filter((r) => r.series === series)
    for (const r of racks) {
      const cols = proposal.filter((x) => x.rack === r.code).flatMap((x) => Array.from({ length: x.col_to - x.col_from + 1 }, (_, i) => x.col_from + i))
      assert.deepEqual(cols.sort((a, b) => a - b), Array.from({ length: r.columns }, (_, i) => i + 1), `${r.code} fully and singly used`)
    }
  }
  // One rack with more categories than columns still gets every column used (parents, then catalogs, are placed).
  const hjw = (await sql(`select id from stores where code = 'PNQ-HJW-01'`))[0].id
  await admin('ops_add_rack', { p_store: hjw, p_series: 'A', p_columns: 2 })
  const small = (await admin('ops_planogram_auto', { p_store: hjw })).plan.filter((x) => x.rack === 'VS-A1')
  const covered = small.flatMap((x) => Array.from({ length: x.col_to - x.col_from + 1 }, (_, i) => x.col_from + i)).sort()
  assert.deepEqual(covered, [1, 2], 'both columns placed, once each')

  const applied = await admin('ops_planogram_auto', { p_store: baner.id, p_apply: true })
  const slots = applied.planogram.racks.flatMap((r) => r.slots)
  assert.equal(slots.length, proposal.length)
  assert.ok(slots.every((s) => s.source === 'auto'))
  const seriesOf = Object.fromEntries([...applied.planogram.categories, ...applied.planogram.catalogs].map((c) => [c.id, c.series]))
  for (const r of applied.planogram.racks) {
    for (const s of r.slots) assert.equal(seriesOf[s.category_id], r.series, `${s.category} on ${r.code}`)
  }
  assert.ok(applied.planogram.unplaced.every((u) => u.series === 'H' && !u.has_racks), 'only home decor, which has no racks yet')
})
