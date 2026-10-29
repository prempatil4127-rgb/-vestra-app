import { test, after } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

// No dev.sql: these assertions describe the production permission surface.
const db = await createDb({ dev: false })
after(() => db.close())
const rows = async (sql, args) => (await db.query(sql, args)).rows
const [user] = await rows("insert into auth.users(phone) values ('919833330001') returning id")
const [other] = await rows("insert into auth.users(phone) values ('919833330002') returning id")
const me = (fn, args) => rpc(db, { role: 'authenticated', sub: user.id }, fn, args)
const applicationFunctions = `from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and not exists (select 1 from pg_depend d
    where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')`

test('every application table has row-level security', async () => {
  assert.deepEqual(await rows(`select relname from pg_class c join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public' and relkind='r' and not relrowsecurity`), [])
})

test('anonymous callers cannot execute application functions', async () => {
  assert.deepEqual(await rows(`select proname ${applicationFunctions} and has_function_privilege('anon',p.oid,'execute')`), [])
})

test('internal helpers and background jobs are not customer APIs', async () => {
  const jobs = ['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
    'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event', 'push_targets',
    'drop_push_token', 'call_numbers', 'sla_check', 'rider_settle', 'store_load_check',
    'register_rider_deposit', 'picker_check', 'refund_not_sent', 'register_gift_card_payment',
    'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge', 'release_scheduled_orders']
  assert.deepEqual(await rows(`select proname ${applicationFunctions}
    and (left(proname,1)='_' or proname = any($1::text[]))
    and has_function_privilege('authenticated',p.oid,'execute')`, [jobs]), [])
  for (const fn of ['tryon_claim', 'release_scheduled_orders', '_apply_grants']) {
    await assert.rejects(me(fn, fn === 'tryon_claim' ? { p_worker: 'attacker' } : {}), { code: '42501' })
  }
})

test('privileged functions have a trusted path with temporary objects last', async () => {
  assert.deepEqual(await rows(`select proname ${applicationFunctions} and prosecdef
    and not coalesce(proconfig @> array['search_path=pg_catalog, public, extensions, pg_temp'], false)`), [])
  await db.transaction(async tx => {
    await tx.exec('create temporary table profiles (id uuid, role public.user_role)')
    await tx.query("insert into pg_temp.profiles values ($1, 'admin')", [user.id])
    await tx.query("select set_config('request.jwt.claim.sub', $1, true)", [user.id])
    await tx.exec('set local role authenticated')
    assert.equal((await tx.query('select public.my_role() as role')).rows[0].role, 'customer')
  })
  await db.exec('drop table pg_temp.profiles')
})

test('new functions default to private before grants are applied', async () => {
  await db.exec('create function public._security_probe() returns int language sql as $$ select 1 $$')
  assert.equal((await rows("select has_function_privilege('anon', 'public._security_probe()', 'execute') as allowed"))[0].allowed, false)
  await db.exec('drop function public._security_probe()')
})

test('customers cannot bypass KYC/support validation or directly mutate money and roles', async () => {
  for (const table of ['kyc_documents', 'support_tickets', 'profiles', 'payments', 'refunds', 'orders', 'wallet_entries']) {
    const [exists] = await rows('select to_regclass($1) as relation', [`public.${table}`])
    if (!exists.relation) continue
    const [p] = await rows("select has_table_privilege('authenticated',$1,'INSERT') as ins", [`public.${table}`])
    assert.equal(p.ins, false, table)
  }
  const ticket = await me('create_ticket', { p_message: 'Help', p_subject: 'Test' })
  assert.equal(ticket.user_id, user.id)
  await assert.rejects(rpc(db, { role: 'authenticated', sub: other.id }, 'reply_ticket', {
    p_ticket: ticket.id, p_message: 'Other customer'
  }), { message: 'TICKET_NOT_FOUND' })
})

test('direct reads and RPCs cannot see another customer address', async () => {
  const address = await me('save_address', { p: { lat: 18.562, lng: 73.79, flat: 'Private' } })
  await db.transaction(async tx => {
    await tx.query("select set_config('request.jwt.claim.sub',$1,true)", [other.id])
    await tx.exec('set local role authenticated')
    assert.deepEqual((await tx.query('select id from public.addresses where id=$1', [address.id])).rows, [])
  })
  assert.deepEqual(await rpc(db, { role: 'authenticated', sub: other.id }, 'my_addresses'), [])
})

test('provider actions have durable per-account limits with independent windows', async () => {
  for (let i = 0; i < 3; i++) await me('claim_provider_action', { p_action: 'call' })
  await assert.rejects(me('claim_provider_action', { p_action: 'call' }), { message: 'RATE_LIMITED' })
  await rpc(db, { role: 'authenticated', sub: other.id }, 'claim_provider_action', { p_action: 'call' })
  await me('claim_provider_action', { p_action: 'payment' })
  await assert.rejects(me('claim_provider_action', { p_action: 'invented' }), { message: 'BAD_ACTION' })
  await assert.rejects(me('claim_provider_action', { p_action: null }), { message: 'BAD_ACTION' })
  await db.query("update provider_action_limits set window_started=now()-interval '2 minutes' where user_id=$1", [user.id])
  await me('claim_provider_action', { p_action: 'call' })
  assert.equal((await rows("select attempts from provider_action_limits where user_id=$1 and action='call'", [user.id]))[0].attempts, 1)
  assert.equal((await rows("select has_table_privilege('authenticated','provider_action_limits','UPDATE') as allowed"))[0].allowed, false)
})
