// Partner app (rider) -> a single-use UPI QR code for the amount the customer owes at the door.
import { Razorpay } from '../_shared/razorpay.ts'
import { cors, json, razorpayKeys, serviceRpc, userRpc } from '../_shared/supabase.ts'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  try {
    const { order_id } = await req.json()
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
    return json(400, { message: (e as { hint?: string }).hint ?? "Couldn't create the QR code. Try again." })
  }
})
