// Scheduled every minute (see supabase/README) -> sends approved refunds to Razorpay.
// Only callable with the service key.
import { processRefunds, Razorpay } from '../_shared/razorpay.ts'
import { json, razorpayKeys, serviceRpc } from '../_shared/supabase.ts'

Deno.serve(async (req) => {
  if (req.headers.get('authorization') !== `Bearer ${Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')}`) {
    return json(401, { message: 'Service key required.' })
  }
  const keys = razorpayKeys()
  const sent = await processRefunds(serviceRpc, new Razorpay(keys.id, keys.secret))
  return json(200, { sent })
})
