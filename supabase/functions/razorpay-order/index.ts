// Customer app -> creates the Razorpay order for an unpaid online order (or a gift card being bought) and returns
// what checkout needs.
import { Razorpay } from '../_shared/razorpay.ts'
import { cors, json, razorpayKeys, serviceRpc, userRpc } from '../_shared/supabase.ts'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  try {
    const { order_id, gift_card_id } = await req.json()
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
    return json(400, { message: (e as { hint?: string }).hint ?? "Payment couldn't start. Try again." })
  }
})
