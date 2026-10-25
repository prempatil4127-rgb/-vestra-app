// Who may call what: functions only the server (service key) may call refuse shoppers, and every staff or ops
// function refuses a plain shopper.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const one = async (q, p) => (await db.query(q, p)).rows[0]
const uid = (await one(`insert into auth.users (phone) values ('919811109990') returning id`)).id
const shopper = (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const service = (fn, args) => rpc(db, { role: 'service_role' }, fn, args)

test('a shopper cannot record the Razorpay order on a gift card; the payment Edge Function can', async () => {
  const card = await shopper('buy_gift_card', { p_amount: 50000, p_phone: '9811109991' })
  await assert.rejects(shopper('register_gift_card_payment', { p_card: card.gift_card_id, p_provider_order: 'order_EVIL' }))
  await service('register_gift_card_payment', { p_card: card.gift_card_id, p_provider_order: 'order_OK' })
  const [row] = (await db.query('select provider_order_id from gift_cards where id = $1', [card.gift_card_id])).rows
  assert.equal(row.provider_order_id, 'order_OK')
})

test('every server-only function refuses a shopper', async () => {
  const { rows } = await db.query(`select proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and proname in ('register_payment_order', 'confirm_payment', 'refunds_to_process',
      'mark_refund', 'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'push_targets', 'call_numbers',
      'register_rider_deposit', 'refund_not_sent', 'register_gift_card_payment')
      and has_function_privilege('authenticated', p.oid, 'execute')`)
  assert.deepEqual(rows.map((r) => r.proname), [])
})

test('staff and ops functions refuse a plain shopper', async () => {
  const store = (await one(`select id from stores where code = 'PNQ-BAN-01'`)).id
  const none = '00000000-0000-0000-0000-000000000000'
  const calls = {
    brand_invite: { p_phone: '9811109998', p_name: 'X', p_role: 'staff' },
    brand_update_profile: { p: { name: 'Hacked' } },
    floor_start: { p_order: none },
    floor_pack: { p_order: none, p_scanned: [], p_bag: 'B-1' },
    ops_fleet: { p_store: store },
    ops_set_config: { p_key: 'tryon_enabled', p_value: false },
    ops_store_load: { p_store: store },
    store_order_list: { p_view: 'live' },
    store_issue_gating_pass: { p_shipment: none },
  }
  for (const [fn, args] of Object.entries(calls)) {
    await assert.rejects(shopper(fn, args), (e) => e.message === 'NOT_ALLOWED', `${fn} should refuse a shopper`)
  }
})
