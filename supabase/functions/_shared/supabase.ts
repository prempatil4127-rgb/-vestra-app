import { createClient } from 'jsr:@supabase/supabase-js@2'
import type { Rpc } from './razorpay.ts'

const url = Deno.env.get('SUPABASE_URL')!
const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
const anonKey = Deno.env.get('SUPABASE_ANON_KEY')!

export const cors = {
  'access-control-allow-origin': '*',
  'access-control-allow-headers': 'authorization, x-client-info, apikey, content-type',
}

export const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'content-type': 'application/json', 'cache-control': 'no-store', 'x-content-type-options': 'nosniff' } })

const call = (client: ReturnType<typeof createClient>): Rpc => async (fn, args) => {
  const { data, error } = await client.rpc(fn, args as never) // No generated DB types; the database checks arguments.
  if (error) throw Object.assign(new Error(error.message), { hint: error.hint })
  return data
}

/** Calls database functions with full rights. Only for webhooks and scheduled jobs. */
export const serviceRpc: Rpc = call(createClient(url, serviceKey, { auth: { persistSession: false } }))

/** Calls database functions as the signed-in person who made the request, so their access rules apply. */
export const userRpc = (req: Request): Rpc =>
  call(createClient(url, anonKey, {
    auth: { persistSession: false },
    global: { headers: { authorization: req.headers.get('authorization') ?? '' } },
  }))

export const razorpayKeys = () => ({
  id: Deno.env.get('RAZORPAY_KEY_ID')!,
  secret: Deno.env.get('RAZORPAY_KEY_SECRET')!,
})
