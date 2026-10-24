// Excess: extra pieces found on a shelf wait for the store manager. Approving adds them to stock on that shelf;
// declining changes nothing.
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

const manager = as(await user('919000000002'))
const staff = as(await user('919000000003'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const [item] = await sql(`select s.id from skus s join inventory v on v.sku_id = s.id and v.store_id = $1 order by s.sku_code limit 1`, [baner.id])
const [shelf] = await sql(`select id, code from store_locations where store_id = $1 and kind = 'shelf'
                           and not exists (select 1 from shelf_stock where location_id = store_locations.id and sku_id = $2)
                           order by code limit 1`, [baner.id, item.id])
const stock = async () => {
  const [{ on_hand }] = await sql('select on_hand from inventory where store_id = $1 and sku_id = $2', [baner.id, item.id])
  const here = await sql('select qty from shelf_stock where location_id = $1 and sku_id = $2', [shelf.id, item.id])
  return [on_hand, here[0]?.qty ?? 0]
}

test('extra pieces wait for the manager, and approving adds them to that shelf', async () => {
  await fails(staff('floor_excess_request', { p_sku: item.id, p_shelf: 'NOPE', p_qty: 1 }), 'SHELF_NOT_FOUND')
  await fails(staff('floor_excess_request', { p_sku: item.id, p_shelf: shelf.code, p_qty: 0 }), 'BAD_QTY')
  const [onHand] = await stock()
  const r = await staff('floor_excess_request', { p_sku: item.id, p_shelf: shelf.code, p_qty: 2, p_note: 'in a count' })
  assert.match(r.code, /VAR/)
  assert.deepEqual(await stock(), [onHand, 0], 'nothing changes before the manager decides')
  const [note] = await sql(`select n.title, n.data from notifications n join profiles p on p.id = n.user_id
                            where p.phone like '%9000000002' and n.kind = 'excess_request'`)
  assert.equal(note.data.variance_id, r.id, 'the store manager gets a push')
  assert.match(note.title, new RegExp(shelf.code))
  await manager('store_variance_decide', { p_variance: r.id, p_action: 'approve' })
  assert.deepEqual(await stock(), [onHand + 2, 2])
  assert.equal((await manager('store_variance', { p_variance: r.id })).can_raise_ticket, false, 'no damage ticket on a gain')
})

test('declining an excess request leaves stock as it was', async () => {
  const before = await stock()
  const r = await staff('floor_excess_request', { p_sku: item.id, p_shelf: shelf.code, p_qty: 1 })
  await manager('store_variance_decide', { p_variance: r.id, p_action: 'decline', p_note: 'It was a return in the wrong bin' })
  assert.deepEqual(await stock(), before)
})
