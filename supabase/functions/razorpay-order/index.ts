import { requirePost, readJson, uuid, RequestError } from '../_shared/request.ts'
// Customer app -> creates the Razorpay order for an unpaid online order (or a gift card being bought) and returns
// what checkout needs.
import { Razorpay } from '../_shared/razorpay.ts'
import { cors, json, razorpayKeys, serviceRpc, userRpc } from '../_shared/supabase.ts'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  const methodError = requirePost(req)
  if (methodError) return methodError
  try {
    await userRpc(req)('claim_provider_action', { p_action: 'payment' })
    const body = await readJson(req)
    const gift_card_id = body.gift_card_id == null ? null : uuid(body.gift_card_id)
    const order_id = gift_card_id ? null : uuid(body.order_id)
    const keys = razorpayKeys()
    const razorpay = new Razorpay(keys.id, keys.secret)
    if (gift_card_id) {
      // As the customer: fails unless it's their own unpaid gift card.
      const card = (await userRpc(req)('begin_gift_card_payment', { p_card: gift_card_id })) as { amount: number }
      const rz = await razorpay.createOrder(card.amount, `GIFT-${gift_card_id.slice(0, 8)}`, { gift_card_id })
      await serviceRpc('register_gift_card_payment', { p_card: gift_card_id, p_provider_order: rz.id })
      return json(200, { key_id: keys.id, razorpay_order_id: rz.id, amount: rz.amount })
    }
    // As the customer: fails unless it's their own placed, unpaid order.
    const order = (await userRpc(req)('begin_online_payment', { p_order: order_id })) as {
      order_id: string
      order_no: string
      amount: number
    }
    const rz = await razorpay.createOrder(order.amount, order.order_no, {
      order_id: order.order_id,
    })
    await serviceRpc('register_payment_order', { p_order: order.order_id, p_provider_order: rz.id, p_purpose: 'order' })
    return json(200, { key_id: keys.id, razorpay_order_id: rz.id, amount: rz.amount })
  } catch (e) {
    if ((e as Error).message === 'RATE_LIMITED') return json(429, { message: 'Too many tries. Wait a minute and try again.' })
    if (e instanceof RequestError) return json(e.status, { message: e.message })
    return json(400, { message: (e as { hint?: string }).hint ?? "Payment couldn't start. Try again." })
  }
})
