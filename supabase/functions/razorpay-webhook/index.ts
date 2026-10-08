// Razorpay -> payment and refund events. The signature is checked before anything else happens.
// Deploy with --no-verify-jwt: Razorpay signs requests itself and doesn't send a Supabase token.
import { handleWebhook } from '../_shared/razorpay.ts'
import { serviceRpc } from '../_shared/supabase.ts'

const secret = Deno.env.get('RAZORPAY_WEBHOOK_SECRET')!

Deno.serve(async (req) => {
  const body = await req.text()
  try {
    const status = await handleWebhook(body, req.headers.get('x-razorpay-signature'), secret, serviceRpc)
    return new Response(null, { status })
  } catch (e) {
    console.error('webhook failed', e)
    return new Response(null, { status: 500 }) // Razorpay retries.
  }
})
