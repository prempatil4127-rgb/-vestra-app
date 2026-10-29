import { requirePost, readJson, uuid, RequestError } from '../_shared/request.ts'
// Customer or rider app -> Exotel rings the caller from the Vestra number, then connects them to the other
// person. Both only ever see the Vestra number.
import { createClient } from 'jsr:@supabase/supabase-js@2'
import { cors, json, serviceRpc, userRpc } from '../_shared/supabase.ts'

const env = (k: string) => Deno.env.get(k)!
const auth =
  createClient(env('SUPABASE_URL'), env('SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } }).auth

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  const methodError = requirePost(req)
  if (methodError) return methodError
  const { data } = await auth.getUser(req.headers.get('authorization')?.replace(/^Bearer /i, '') ?? '')
  if (!data.user) return json(401, { message: 'Please sign in again.' })
  try {
    await userRpc(req)('claim_provider_action', { p_action: 'call' })
    const order_id = uuid((await readJson(req)).order_id)
    const numbers = (await serviceRpc('call_numbers', { p_order: order_id, p_caller: data.user.id })) as {
      from: string
      to: string
    }
    const r = await fetch(
      `https://${Deno.env.get('EXOTEL_SUBDOMAIN') ?? 'api.in.exotel.com'}/v1/Accounts/${
        env('EXOTEL_SID')
      }/Calls/connect.json`,
      {
        method: 'POST',
        headers: { authorization: 'Basic ' + btoa(`${env('EXOTEL_API_KEY')}:${env('EXOTEL_API_TOKEN')}`) },
        body: new URLSearchParams({
          From: `+${numbers.from}`,
          To: `+${numbers.to}`,
          CallerId: env('EXOTEL_CALLER_ID'),
          CallType: 'trans',
          TimeLimit: '600',
        }),
      },
    )
    if (!r.ok) {
      console.error('exotel', r.status, await r.text())
      return json(502, { message: "Couldn't start the call. Try again in a minute." })
    }
    return json(200, { message: "We're calling you now. Pick up and we'll connect you." })
  } catch (e) {
    if ((e as Error).message === 'RATE_LIMITED') return json(429, { message: 'Too many tries. Wait a minute and try again.' })
    if (e instanceof RequestError) return json(e.status, { message: e.message })
    return json(400, { message: (e as { hint?: string }).hint ?? "Couldn't start the call. Try again." })
  }
})
