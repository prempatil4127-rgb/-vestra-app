// Runs the real razorpay-order Edge Function in Deno against the local backend (npm run demo), with only
// api.razorpay.com faked. Run from supabase/functions: deno run --allow-net --allow-env --allow-read _dev/razorpay-order.check.ts
const API = 'http://localhost:54321'
const SECRET = 'vestra-local-dev-secret-not-for-production' // the local dev server's signing secret
const b64 = (s: string | Uint8Array) =>
  btoa(typeof s === 'string' ? s : String.fromCharCode(...s)).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '')
async function jwt(claims: Record<string, unknown>) {
  const body = `${b64(JSON.stringify({ alg: 'HS256', typ: 'JWT' }))}.${b64(JSON.stringify(claims))}`
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(SECRET), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  return `${body}.${b64(new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(body))))}`
}

Deno.env.set('SUPABASE_URL', API)
Deno.env.set('SUPABASE_ANON_KEY', 'local-dev-key')
Deno.env.set('SUPABASE_SERVICE_ROLE_KEY', await jwt({ role: 'service_role', exp: Math.floor(Date.now() / 1000) + 3600 }))
Deno.env.set('RAZORPAY_KEY_ID', 'rzp_test_fake')
Deno.env.set('RAZORPAY_KEY_SECRET', 'fake_secret')

// Fake Razorpay: records each call and answers like the Orders API.
const calls: { url: string; auth: string; body: Record<string, unknown> }[] = []
const realFetch = globalThis.fetch
globalThis.fetch = (input: RequestInfo | URL, init?: RequestInit) => {
  const url = input instanceof Request ? input.url : String(input)
  if (!url.startsWith('https://api.razorpay.com/')) return realFetch(input, init)
  const body = JSON.parse(String(init?.body ?? '{}'))
  calls.push({ url, auth: new Headers(init?.headers).get('authorization') ?? '', body })
  return Promise.resolve(Response.json({ id: `order_FAKE${calls.length}`, amount: body.amount, status: 'created' }))
}

await import('../razorpay-order/index.ts') // serves on :8000

const rest = async (token: string, fn: string, args: unknown = {}) => {
  const r = await realFetch(`${API}/rest/v1/rpc/${fn}`, {
    method: 'POST', headers: { apikey: 'local-dev-key', 'content-type': 'application/json', authorization: `Bearer ${token}` },
    body: JSON.stringify(args),
  })
  const text = await r.text()
  if (!r.ok) throw new Error(`${fn}: ${text}`)
  return text ? JSON.parse(text) : null
}
const signIn = async (phone: string) => {
  const h = { apikey: 'local-dev-key', 'content-type': 'application/json' }
  await realFetch(`${API}/auth/v1/otp`, { method: 'POST', headers: h, body: JSON.stringify({ phone }) })
  const r = await realFetch(`${API}/auth/v1/verify`, { method: 'POST', headers: h, body: JSON.stringify({ phone, token: '123456', type: 'sms' }) })
  return (await r.json()).access_token as string
}
const fn = (token: string, body: unknown) => realFetch('http://localhost:8000', {
  method: 'POST', headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' }, body: JSON.stringify(body),
})
const ok = (cond: unknown, what: string) => {
  if (!cond) throw new Error(`FAILED: ${what}`)
  console.log(`  ok  ${what}`)
}
const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
const shopper = await signIn('919811100970')

console.log('gift card')
const card = await rest(shopper, 'buy_gift_card', { p_amount: 50000, p_phone: '9811100971' })
let r = await fn(shopper, { gift_card_id: card.gift_card_id })
let out = await r.json()
ok(r.status === 200, `the function answers 200 (${JSON.stringify(out)})`)
ok(calls.length === 1 && calls[0].url === 'https://api.razorpay.com/v1/orders', 'it creates one Razorpay order')
ok(calls[0].body.amount === 50000 && (calls[0].body.notes as Record<string, string>).gift_card_id === card.gift_card_id,
  'for the card amount, with the card id in the notes')
ok(calls[0].auth === 'Basic ' + btoa('rzp_test_fake:fake_secret'), 'signed with the Razorpay keys')
ok(out.razorpay_order_id === 'order_FAKE1' && out.key_id === 'rzp_test_fake' && out.amount === 50000, 'and hands checkout what it needs')
await rest(service, 'confirm_payment', { p_provider_order: 'order_FAKE1', p_provider_payment: 'pay_FAKE1', p_method: 'upi', p_amount: 50000 })
const [mine] = await rest(shopper, 'my_gift_cards')
ok(mine.status === 'active' && /^VG-/.test(mine.code), 'the webhook\'s confirm_payment then activates the card it registered')
r = await fn(shopper, { gift_card_id: card.gift_card_id })
ok(r.status === 400 && calls.length === 1, `a paid card can't be charged again (${(await r.json()).message})`)

console.log('order part-paid from the wallet')
await rest(shopper, 'redeem_gift_card', { p_code: mine.code })
const address = await rest(shopper, 'save_address', { p: { lat: 18.562, lng: 73.79, flat: '6G' } })
const dress = (await rest(shopper, 'browse', { p_store: address.store_id, p_query: 'Satin Slip Dress' }))[0]
const sku = (await rest(shopper, 'product_detail', { p_product: dress.id, p_store: address.store_id })).skus
  .find((s: { available: number }) => s.available > 0)
const order = await rest(shopper, 'place_order', { p_address: address.id, p_items: [{ sku_id: sku.id, qty: 1 }], p_mode: 'rider',
  p_try_at_door: false, p_payment: 'online', p_use_wallet: true })
r = await fn(shopper, { order_id: order.order_id })
out = await r.json()
ok(r.status === 200, `the function answers 200 (${JSON.stringify(out)})`)
ok(calls.length === 2 && calls[1].body.amount === order.total - 50000, `Razorpay is asked for ${order.total - 50000}, not ${order.total}`)
ok((calls[1].body.notes as Record<string, string>).order_id === order.order_id && calls[1].body.receipt === order.order_no,
  'with the order in the notes and its number as the receipt')

console.log('refusals')
const stranger = await signIn('919811100972')
r = await fn(stranger, { order_id: order.order_id })
ok(r.status === 400 && calls.length === 2, `someone else's order is refused (${(await r.json()).message})`)
r = await fn('not-a-token', { gift_card_id: card.gift_card_id })
ok(r.status === 400 && calls.length === 2, 'no sign-in, no Razorpay call')
console.log('all good')
Deno.exit(0)
