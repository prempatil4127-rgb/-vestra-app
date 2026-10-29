import { requirePost, readJson, uuid, RequestError } from '../_shared/request.ts'
// Partner app (rider) -> a single-use UPI QR code for the amount the customer owes at the door.
import { Razorpay } from '../_shared/razorpay.ts'
import { cors, json, razorpayKeys, serviceRpc, userRpc } from '../_shared/supabase.ts'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  const methodError = requirePost(req)
  if (methodError) return methodError
  try {
    await userRpc(req)('claim_provider_action', { p_action: 'door_qr' })
    const order_id = uuid((await readJson(req)).order_id)
    // As the rider: fails unless this delivery is assigned to them and a bill is due.
    const due = (await userRpc(req)('door_payment_due', { p_order: order_id })) as {
      amount: number
      status: string
      order_no: string
    }
    if (due.status === 'captured') return json(409, { message: 'Already paid.' })
    const keys = razorpayKeys()
    const qr = await new Razorpay(keys.id, keys.secret).createQr(due.amount, `Vestra ${due.order_no}`, { order_id })
    await serviceRpc('register_payment_order', { p_order: order_id, p_provider_order: qr.id, p_purpose: 'at_door' })
    return json(200, { image_url: qr.image_url, amount: due.amount })
  } catch (e) {
    if ((e as Error).message === 'RATE_LIMITED') return json(429, { message: 'Too many tries. Wait a minute and try again.' })
    if (e instanceof RequestError) return json(e.status, { message: e.message })
    return json(400, { message: (e as { hint?: string }).hint ?? "Couldn't create the QR code. Try again." })
  }
})
