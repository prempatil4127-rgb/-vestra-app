// Local Postgres for tests and the dev backend: the real migrations, run in PGlite
// with small stand-ins for the parts Supabase provides (auth schema and API roles).
import { PGlite } from '@electric-sql/pglite'
import { postgis } from '@electric-sql/pglite-postgis'
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../', import.meta.url)
const read = (path) => readFileSync(new URL(path, dir), 'utf8')

const SUPABASE_STANDINS = `
  create role anon nologin;
  create role authenticated nologin;
  create role service_role nologin bypassrls;
  create schema auth;
  create table auth.users (
    id uuid primary key default gen_random_uuid(),
    phone text unique,
    email text,
    created_at timestamptz not null default now()
  );
  create function auth.uid() returns uuid language sql stable as
    $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
  grant usage on schema auth to anon, authenticated, service_role;
`

// The dev server (which keeps its data) prices with surge like a real project. In-memory test databases start without
// it, because most tests price bags with no rider online; surge tests pass surge: true.
export async function createDb({ dev = true, seed = true, dataDir, surge = dataDir !== undefined } = {}) {
  const db = await PGlite.create({ dataDir, extensions: { postgis, pg_trgm } })
  const fresh = !(await db.query(`select to_regclass('public.orders') as t`)).rows[0].t
  if (fresh) {
    await db.exec(SUPABASE_STANDINS)
    for (const file of readdirSync(new URL('migrations/', dir)).sort()) {
      const sql = read(`migrations/${file}`)
      if (!sql.startsWith('-- supabase-only')) await db.exec(sql)
    }
    if (seed) await db.exec(read('seed.sql'))
    if (dev) await db.exec(read('dev.sql'))
    if (!surge) await db.exec(`update app_config set value = 'false' where key = 'surge_enabled'`)
  }
  return db
}

export class RpcError extends Error {
  constructor({ message, hint, code, detail }, status = 400) {
    super(message)
    Object.assign(this, { hint: hint ?? null, code: code ?? null, details: detail ?? null, status })
  }
}

const ROLES = new Set(['anon', 'authenticated', 'service_role'])
const signatures = new WeakMap()

async function signature(db, fn) {
  let cache = signatures.get(db)
  if (!cache) signatures.set(db, (cache = new Map()))
  if (!cache.has(fn)) {
    const { rows } = await db.query(
      `select coalesce(p.proargnames, '{}') as names, p.pronargs as n,
              array(select format_type(t, null) from unnest(p.proargtypes) t) as types
       from pg_proc p join pg_namespace s on s.oid = p.pronamespace
       where s.nspname = 'public' and p.proname = $1`, [fn])
    if (rows.length !== 1) throw new RpcError({ message: `Could not find the function public.${fn}`, code: 'PGRST202' }, 404)
    cache.set(fn, rows[0])
  }
  return cache.get(fn)
}

// Calls a database function the way PostgREST does: as a role, with the caller's user id in the JWT claims.
export async function rpc(db, { role = 'anon', sub = null } = {}, fn, args = {}) {
  if (!/^[a-z_][a-z0-9_]*$/.test(fn) || !ROLES.has(role)) {
    throw new RpcError({ message: 'Bad request', code: 'PGRST100' })
  }
  const sig = await signature(db, fn)
  const parts = []
  const values = []
  for (const [name, value] of Object.entries(args ?? {})) {
    const i = sig.names.indexOf(name)
    if (i < 0 || i >= sig.n) throw new RpcError({ message: `Unknown parameter ${name} for ${fn}`, code: 'PGRST202' }, 404)
    const type = sig.types[i]
    values.push(value == null ? null : typeof value === 'object' || type === 'jsonb' ? JSON.stringify(value) : String(value))
    const ph = `$${values.length}`
    parts.push(type.endsWith('[]')
      ? `${name} => array(select jsonb_array_elements_text(${ph}::jsonb))::${type}`
      : `${name} => ${ph}::${type}`)
  }
  try {
    return await db.transaction(async (tx) => {
      await tx.query(`select set_config('request.jwt.claim.sub', $1, true)`, [sub ?? ''])
      await tx.exec(`set local role ${role}`)
      const { rows } = await tx.query(`select public.${fn}(${parts.join(', ')}) as r`, values)
      return rows[0].r
    })
  } catch (e) {
    if (e instanceof RpcError) throw e
    throw new RpcError(e, e.code === '42501' ? 403 : 400)
  }
}
