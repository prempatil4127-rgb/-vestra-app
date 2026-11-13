// Local stand-in for Supabase so the apps run without an account or Docker:
//   - the real database (PGlite + the migrations), stored in supabase/local/.data
//   - phone OTP login (every code is 123456), JWT sessions, and /rest/v1/rpc/* like PostgREST
//   - photo uploads like Supabase Storage (public product photos, private KYC and complaint photos),
//     kept in supabase/local/.data/storage
//   - serves the built web apps: customer :3001, partner :3002, console :3003, store console :3004, picker :3005
// npm run dev:api            (add --reset to start from fresh seed data)
// npm run demo               fresh seed data with the Baner rider kept online, for showing the app to people
import { createServer } from 'node:http'
import { createHmac, randomBytes } from 'node:crypto'
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { dirname, extname, join, normalize, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { askStylist, browseArgs, parseAsk } from '../functions/_shared/stylist.ts'
import { createDb, rpc, RpcError } from './pglite.mjs'

const API_PORT = 54321
// This computer only: the dev logins all use one fixed code. Set VESTRA_HOST=0.0.0.0 to test from a phone on the same Wi-Fi.
const HOST = process.env.VESTRA_HOST || '127.0.0.1'
const DEV_OTP = '123456'
const SECRET = 'vestra-local-dev-secret-not-for-production'
const TOKEN_TTL = 7 * 24 * 3600
const here = fileURLToPath(new URL('.', import.meta.url))
const dataDir = join(here, '.data')

const demo = process.argv.includes('--demo')
if (demo || process.argv.includes('--reset')) await rm(dataDir, { recursive: true, force: true })
const db = await createDb({ dataDir })
// Ask Vestra uses Claude when a key is set, like the real function; otherwise its word reader.
const claude = process.env.ANTHROPIC_API_KEY ? new (await import('@anthropic-ai/sdk')).default() : null
await db.exec(`create table if not exists auth.refresh_tokens (token text primary key, user_id uuid not null,
               created_at timestamptz not null default now())`)

const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url')
const sign = (data) => createHmac('sha256', SECRET).update(data).digest('base64url')

function jwt(claims) {
  const body = `${b64({ alg: 'HS256', typ: 'JWT' })}.${b64(claims)}`
  return `${body}.${sign(body)}`
}

function verify(token) {
  const [h, p, s] = (token ?? '').split('.')
  if (!s || sign(`${h}.${p}`) !== s) return null
  const claims = JSON.parse(Buffer.from(p, 'base64url').toString())
  return claims.exp > Date.now() / 1000 ? claims : null
}

const phoneDigits = (phone) => {
  let d = String(phone ?? '').replace(/\D/g, '')
  if (d.length === 10) d = `91${d}`
  return /^91[6-9]\d{9}$/.test(d) ? d : null
}

function userJson(u) {
  const at = new Date(u.created_at).toISOString()
  return {
    id: u.id, aud: 'authenticated', role: 'authenticated', email: '', phone: u.phone,
    phone_confirmed_at: at, confirmed_at: at, last_sign_in_at: new Date().toISOString(),
    app_metadata: { provider: 'phone', providers: ['phone'] }, user_metadata: {}, identities: [],
    created_at: at, updated_at: at, is_anonymous: false,
  }
}

async function session(user) {
  const now = Math.floor(Date.now() / 1000)
  const refresh = randomBytes(24).toString('base64url')
  await db.query('insert into auth.refresh_tokens (token, user_id) values ($1, $2)', [refresh, user.id])
  return {
    access_token: jwt({ sub: user.id, role: 'authenticated', aud: 'authenticated', phone: user.phone,
                        iat: now, exp: now + TOKEN_TTL }),
    token_type: 'bearer', expires_in: TOKEN_TTL, expires_at: now + TOKEN_TTL, refresh_token: refresh,
    user: userJson(user),
  }
}

const userById = async (id) => (await db.query('select * from auth.users where id = $1', [id])).rows[0]

// Login code limits per number, like the live send-sms hook (migration 141): app_config otp_sends_per_hour codes in
// a rolling hour, and otp_wrong_tries wrong codes before a new code must be asked for. Kept in memory: a restart clears them.
const otpSends = new Map() // phone -> times codes were sent (ms), oldest first
const otpWrong = new Map() // phone -> wrong codes since the last code was sent
const otpLimit = async (key) =>
  Number((await db.query('select value from app_config where key = $1', [key])).rows[0]?.value ?? 3)
const minutesText = (ms) => {
  const m = Math.max(1, Math.ceil(ms / 60000))
  return `${m} minute${m === 1 ? '' : 's'}`
}

async function auth(req, path, body, url) {
  if (path === '/auth/v1/otp') {
    const phone = phoneDigits(body.phone)
    if (!phone) return [422, { code: 422, error_code: 'validation_failed', msg: 'Enter a valid Indian mobile number.' }]
    const now = Date.now()
    const sent = (otpSends.get(phone) ?? []).filter((t) => t > now - 3600000)
    const max = await otpLimit('otp_sends_per_hour')
    if (sent.length >= max) {
      const wait = sent[sent.length - max] + 3600000 - now
      return [429, { code: 429, error_code: 'over_sms_send_rate_limit', msg: `Too many codes. Try again in ${minutesText(wait)}.` }]
    }
    otpSends.set(phone, [...sent, now])
    otpWrong.delete(phone)
    console.log(`OTP for +${phone}: ${DEV_OTP}`)
    return [200, {}]
  }
  if (path === '/auth/v1/verify') {
    const phone = phoneDigits(body.phone)
    if (phone && (otpWrong.get(phone) ?? 0) >= await otpLimit('otp_wrong_tries')) {
      return [429, { code: 429, error_code: 'over_request_rate_limit', msg: 'Too many wrong codes. Ask for a new code.' }]
    }
    if (!phone || body.token !== DEV_OTP) {
      if (phone) otpWrong.set(phone, (otpWrong.get(phone) ?? 0) + 1)
      return [403, { code: 403, error_code: 'otp_expired', msg: 'Token has expired or is invalid' }]
    }
    otpWrong.delete(phone)
    let user = (await db.query('select * from auth.users where phone = $1', [phone])).rows[0]
    user ??= (await db.query('insert into auth.users (phone) values ($1) returning *', [phone])).rows[0]
    return [200, await session(user)]
  }
  if (path === '/auth/v1/token' && url.searchParams.get('grant_type') === 'refresh_token') {
    const row = (await db.query('delete from auth.refresh_tokens where token = $1 returning user_id', [body.refresh_token])).rows[0]
    if (!row) return [400, { code: 400, error_code: 'refresh_token_not_found', msg: 'Invalid Refresh Token' }]
    return [200, await session(await userById(row.user_id))]
  }
  const claims = verify(req.headers.authorization?.replace(/^Bearer /i, ''))
  if (path === '/auth/v1/user' && claims) return [200, userJson(await userById(claims.sub))]
  if (path === '/auth/v1/logout') return [204, null]
  return [401, { code: 401, error_code: 'no_authorization', msg: 'This endpoint requires a valid session' }]
}

async function api(req, res) {
  const url = new URL(req.url, `http://localhost:${API_PORT}`)
  const cors = {
    'access-control-allow-origin': '*',
    'access-control-allow-headers': 'authorization, apikey, content-type, x-client-info, prefer, accept-profile, content-profile, x-supabase-api-version, x-upsert',
    'access-control-allow-methods': 'GET, POST, PUT, OPTIONS',
  }
  const send = (status, body) => {
    res.writeHead(status, { ...cors, 'content-type': 'application/json' })
    res.end(body === null ? '' : JSON.stringify(body))
  }
  if (req.method === 'OPTIONS') return send(204, null)
  // `npm run dev:stop`: stop safely (the database is closed first). The custom header keeps web pages from calling it:
  // browsers must ask first for it, and the CORS answer above doesn't allow it.
  if (url.pathname === '/__dev/stop' && req.method === 'POST' && req.headers['x-vestra-dev-stop'] === '1') {
    send(200, { stopping: true })
    return shutdown('stop request')
  }
  const chunks = []
  for await (const chunk of req) chunks.push(chunk)
  const raw = Buffer.concat(chunks)
  const photo = url.pathname.match(/^\/storage\/v1\/object\/(public\/)?(product-images|reviews|creators|tryon|kyc|complaints|damage)\/([\w.\/-]+)$/)
  // Deleting files: DELETE /storage/v1/object/<bucket> with {prefixes: [paths]}, own folder only (or the service key).
  const removing = req.method === 'DELETE' && url.pathname.match(/^\/storage\/v1\/object\/(reviews|creators|tryon|kyc|complaints)$/)
  if (removing) {
    const claims = verify(req.headers.authorization?.replace(/^Bearer /i, ''))
    if (!claims) return send(401, { message: 'Please sign in again.' })
    const root = join(dataDir, 'storage', removing[1])
    const done = []
    for (const key of JSON.parse(raw.toString() || '{}').prefixes ?? []) {
      const file = join(root, normalize(key))
      if (!file.startsWith(root + sep) || (key.split('/')[0] !== claims.sub && claims.role !== 'service_role')) continue
      if (await rm(file).then(() => true, () => false)) done.push({ name: key })
    }
    return send(200, done)
  }
  if (photo) {
    return storage(req, res, cors, send, photo, raw).catch((e) => {
      console.error(e)
      send(500, { message: 'Server error' })
    })
  }
  let body = {}
  try {
    body = raw.length ? JSON.parse(raw) : {}
  } catch {
    return send(400, { message: 'Invalid JSON' })
  }
  try {
    if (url.pathname.startsWith('/auth/v1/')) return send(...await auth(req, url.pathname, body, url))
    if (url.pathname === '/functions/v1/connect-call') {
      // Same check as the real function; no Exotel call is placed.
      const claims = verify(req.headers.authorization?.replace(/^Bearer /i, ''))
      if (!claims) return send(401, { message: 'Please sign in again.' })
      const n = await rpc(db, { role: 'service_role' }, 'call_numbers', { p_order: body.order_id, p_caller: claims.sub })
      return send(200, { message: `Test backend: no real call. Live, Exotel rings you, then connects you to the number ending ${n.to.slice(-4)}.` })
    }
    if (url.pathname === '/functions/v1/stylist') {
      const claims = verify(req.headers.authorization?.replace(/^Bearer /i, ''))
      if (!claims) return send(401, { message: 'Please sign in again.' })
      const as = (fn, args) => rpc(db, { role: 'authenticated', sub: claims.sub }, fn, args)
      await as('claim_provider_action', { p_action: 'stylist' })
      let ask
      try { ask = parseAsk(body) } catch { return send(400, { message: 'Ask in a few words, or send one photo.' }) }
      const search = (f) => as('browse', browseArgs(typeof body.store_id === 'string' ? body.store_id : null, f))
      return send(200, await askStylist(ask, { vocab: await as('stylist_vocab', {}), search, client: claude }))
    }
    const m = url.pathname.match(/^\/rest\/v1\/rpc\/([A-Za-z0-9_]+)$/)
    if (m) {
      const token = req.headers.authorization?.replace(/^Bearer /i, '')
      const claims = verify(token)
      // Like PostgREST: a stale or foreign session token is a 401, not a silent fall back to anon.
      if (!claims && token?.split('.').length === 3) return send(401, { code: 'PGRST301', message: 'JWT expired or invalid' })
      const args = req.method === 'GET' ? Object.fromEntries(url.searchParams) : body
      // A service-role token (Edge Functions run locally) gets full rights, like Supabase's service key.
      const who = claims?.role === 'service_role' ? { role: 'service_role' }
        : claims ? { role: 'authenticated', sub: claims.sub } : { role: 'anon' }
      const result = await rpc(db, who, m[1], args)
      return result === null ? send(204, null) : send(200, result) // PostgREST answers "no content" the same way
    }
    return send(404, { message: 'Not found' })
  } catch (e) {
    if (e instanceof RpcError) return send(e.status, { code: e.code, message: e.message, details: e.details, hint: e.hint })
    console.error(e)
    return send(500, { message: 'Server error' })
  }
}

// Storage like Supabase's. "product-images" is public. "kyc", "complaints" and "damage" are private: each person
// uploads into a folder named after their user id, and only they or ops can open it ("damage" photos also open for
// the person a damage case is against and the case's store managers).
// ponytail: product-images skips the per-brand folder check; production storage policies (migration 07) enforce it.
async function storage(req, res, cors, send, [, isPublic, bucket, key], raw) {
  const root = join(dataDir, 'storage', bucket)
  const file = join(root, normalize(key))
  if (!file.startsWith(root + sep)) return send(400, { message: 'Bad path' })
  const isPrivate = bucket !== 'product-images' && bucket !== 'reviews' && bucket !== 'creators'
  const serve = async () => {
    const data = await readFile(file).catch(() => null)
    if (!data) return send(404, { message: 'Object not found' })
    return res.writeHead(200, { ...cors, 'content-type': TYPES[extname(file)] ?? 'application/octet-stream' }).end(data)
  }
  if (isPublic) return isPrivate ? send(404, { message: 'Object not found' }) : serve()
  const claims = verify(req.headers.authorization?.replace(/^Bearer /i, ''))
  if (!claims) return send(401, { message: 'Please sign in again.' })
  // The service key (the try-on GPU worker) reads and writes any folder, like Supabase's.
  const own = key.split('/')[0] === claims.sub || claims.role === 'service_role'
  if (req.method === 'GET') {
    const ops = isPrivate && !own && await rpc(db, { role: 'authenticated', sub: claims.sub },
      bucket === 'damage' ? 'can_see_damage_photo' : 'is_ops', bucket === 'damage' ? { p_path: key } : {})
    return !isPrivate || own || ops ? serve() : send(403, { message: 'Not allowed' })
  }
  if ((isPrivate || bucket === 'reviews' || bucket === 'creators') && !own) return send(403, { message: 'Upload into your own folder.' })
  const data = filePart(raw, req.headers['content-type'])
  if (!data) return send(400, { message: 'No file' })
  // The creators bucket's limits in production (migrations 121 and 123): photos or MP4, up to 25 MB.
  if (bucket === 'creators' && !/\.(jpe?g|png|webp|mp4)$/i.test(key)) return send(415, { message: 'Use a photo or an MP4 video.' })
  if (bucket === 'creators' && data.length > 25 << 20) return send(413, { message: 'That file is too big. Use one under 25 MB.' })
  await mkdir(dirname(file), { recursive: true })
  await writeFile(file, data)
  return send(200, { Key: `${bucket}/${key}` })
}

// The Dart client uploads multipart form data with the file in a part named "" (which fetch's own
// parser drops), so find the part that carries a file by its headers.
function filePart(raw, contentType) {
  const m = /boundary=(?:"([^"]+)"|([^;]+))/.exec(contentType ?? '')
  if (!m) return null
  const boundary = Buffer.from(`--${m[1] ?? m[2]}`)
  for (let at = raw.indexOf(boundary); at !== -1;) {
    const next = raw.indexOf(boundary, at + boundary.length)
    if (next === -1) return null
    const part = raw.subarray(at + boundary.length + 2, next - 2) // drop the CRLFs around the part
    const split = part.indexOf('\r\n\r\n')
    if (split !== -1 && /filename=/i.test(part.subarray(0, split).toString())) return part.subarray(split + 4)
    at = next
  }
  return null
}

const servers = [createServer(api).listen(API_PORT, HOST, () => console.log(`API     http://localhost:${API_PORT}  (OTP ${DEV_OTP})`))]

// The database lives in .data and is only safe on disk once it's closed: a killed process can leave it unreadable.
// So Ctrl+C, a stop signal and `npm run dev:stop` all close it first. (A force-kill still can't be caught.)
let stopping = false
async function shutdown(why) {
  if (stopping) return
  stopping = true
  console.log(`Stopping (${why}): closing the database…`)
  for (const s of servers) s.close()
  try {
    await db.close()
  } finally {
    process.exit(0)
  }
}
for (const signal of ['SIGINT', 'SIGTERM', 'SIGBREAK', 'SIGHUP']) process.on(signal, () => shutdown(signal))

// Stand-in for the pg_cron jobs on Supabase: re-offer expired rider offers and record SLA breaches.
// Data saved before a migration was added doesn't have it yet: start over with --reset to pick it up.
const hasSla = (await db.query(`select to_regproc('public.sla_check') as f`)).rows[0].f
if (!hasSla) console.log('SLA alerts are off: this saved data predates them. Restart with --reset to turn them on.')
const hasRiderOps = (await db.query(`select to_regproc('public.rider_settle') as f`)).rows[0].f
if (!hasRiderOps) console.log('Rider shifts and SOS are off: this saved data predates them. Restart with --reset to turn them on.')
const hasLoad = (await db.query(`select to_regproc('public.store_load_check') as f`)).rows[0].f
if (!hasLoad) console.log('Store auto pause is off: this saved data predates it. Restart with --reset to turn it on.')
const hasPickers = (await db.query(`select to_regproc('public.picker_check') as f`)).rows[0].f
const hasBookings = (await db.query(`select to_regproc('public.release_scheduled_orders') as f`)).rows[0].f
if (!hasPickers) console.log('Picker assignment is off: this saved data predates it. Restart with --reset to turn it on.')
setInterval(async () => {
  try {
    await rpc(db, { role: 'service_role' }, 'redispatch_all')
    await rpc(db, { role: 'service_role' }, 'complete_old_orders') // hourly in production (cron)
    if (hasSla) await rpc(db, { role: 'service_role' }, 'sla_check')
    if (hasRiderOps) await rpc(db, { role: 'service_role' }, 'rider_settle')
    if (hasLoad) await rpc(db, { role: 'service_role' }, 'store_load_check')
    if (hasPickers) await rpc(db, { role: 'service_role' }, 'picker_check')
    if (hasBookings) await rpc(db, { role: 'service_role' }, 'release_scheduled_orders') // every minute in production (cron)
  } catch (e) {
    console.error(`scheduled jobs: ${e.message}`)
  }
}, 10_000)

// Demo: keep the seed Baner rider online (a rider counts as free for 2 minutes after each ping) so orders get a rider,
// and switch off the high-demand fee, which would otherwise start once that one rider is busy with the first order.
if (demo) {
  await db.query(`update app_config set value = 'false' where key = 'surge_enabled'`)
  const phone = '919000000004'
  await db.query('insert into auth.users (phone) values ($1) on conflict (phone) do nothing', [phone])
  const sub = (await db.query('select id from auth.users where phone = $1', [phone])).rows[0].id
  const [at] = (await db.query(`select st_y(location::geometry) as lat, st_x(location::geometry) as lng
                                from stores where code = 'PNQ-BAN-01'`)).rows
  const ping = () => rpc(db, { role: 'authenticated', sub }, 'rider_set_online', { p_online: true, p_lat: at.lat, p_lng: at.lng })
    .catch((e) => console.error(`demo rider: ${e.message}`))
  await ping()
  setInterval(ping, 60_000)
  console.log('Demo    rider Sameer Shaikh (9000000004) kept online at Baner')
}

// Static web builds -----------------------------------------------------------
const TYPES = {
  '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css', '.json': 'application/json',
  '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.webp': 'image/webp', '.svg': 'image/svg+xml', '.ico': 'image/x-icon', '.mp4': 'video/mp4', '.wasm': 'application/wasm',
  '.ttf': 'font/ttf', '.otf': 'font/otf', '.woff2': 'font/woff2', '.frag': 'text/plain', '.bin': 'application/octet-stream',
}
const apps = { 3001: 'customer', 3002: 'partner', 3003: 'console', 3004: 'store', 3005: 'picker' }
for (const [port, name] of Object.entries(apps)) {
  const root = join(here, '..', '..', 'apps', name, 'build', 'web')
  servers.push(createServer(async (req, res) => {
    const path = normalize(decodeURIComponent(new URL(req.url, 'http://x').pathname)).replace(/^([/\\])+/, '')
    const file = join(root, path || 'index.html')
    if (!file.startsWith(root)) return res.writeHead(403).end()
    // Unknown paths fall back to index.html so the app's own routing can handle them.
    for (const candidate of [file, join(root, 'index.html')]) {
      try {
        const data = await readFile(candidate)
        // no-cache: a rebuilt app is picked up on the next reload, never an old copy.
        return res.writeHead(200, { 'content-type': TYPES[extname(candidate)] ?? 'application/octet-stream',
                                    'cache-control': 'no-cache' }).end(data)
      } catch (e) {
        if (e.code !== 'ENOENT') console.error(`${name}: ${e.message}`)
      }
    }
    res.writeHead(404, { 'content-type': 'text/plain' }).end(`Build the ${name} app first: cd apps/${name} && flutter build web`)
  }).listen(Number(port), HOST, () => console.log(`${name.padEnd(8)}http://localhost:${port}  (${root})`)))
}
