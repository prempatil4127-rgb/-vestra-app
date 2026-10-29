import { requirePost } from '../_shared/request.ts'
// Partner app (rider) -> a single-use UPI QR code to deposit all the cash the rider holds. The razorpay-webhook
// confirms it like any other QR payment (confirm_payment finds the deposit by the QR code's id).
import { Razorpay } from '../_shared/razorpay.ts'
import { cors, json, razorpayKeys, serviceRpc, userRpc } from '../_shared/supabase.ts'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  const methodError = requirePost(req)
  if (methodError) return methodError
  try {
    await userRpc(req)('claim_provider_action', { p_action: 'deposit_qr' })
    // As the rider: fails unless the caller is a rider.
    const cash = (await userRpc(req)('rider_cash_summary', {})) as { rider_id: string; held: number }
    if (cash.held <= 0) return json(409, { message: 'You have no cash to deposit.' })
    const keys = razorpayKeys()
    const qr = await new Razorpay(keys.id, keys.secret).createQr(cash.held, 'Vestra rider cash deposit', {
      rider_id: cash.rider_id,
    })
    await serviceRpc('register_rider_deposit', { p_rider: cash.rider_id, p_provider_order: qr.id, p_amount: cash.held })
    return json(200, { image_url: qr.image_url, amount: cash.held })
  } catch (e) {
    if ((e as Error).message === 'RATE_LIMITED') return json(429, { message: 'Too many tries. Wait a minute and try again.' })
    return json(400, { message: (e as { hint?: string }).hint ?? "Couldn't create the QR code. Try again." })
  }
})
