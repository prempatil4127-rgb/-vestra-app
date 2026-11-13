// Supabase Auth "Send SMS" hook: at most otp_sends_per_hour login codes per number, sent through Twilio.
// Deploy with --no-verify-jwt: Supabase Auth signs the call itself (Standard Webhooks), checked before anything else.
// Secrets: SEND_SMS_HOOK_SECRET (v1,whsec_...), TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, TWILIO_MESSAGE_SERVICE_SID.
import { requirePost, readText, RequestError } from '../_shared/request.ts'
import { handleSendSms } from '../_shared/sms.ts'
import { json, serviceRpc } from '../_shared/supabase.ts'

const env = {
  hookSecret: Deno.env.get('SEND_SMS_HOOK_SECRET') ?? '',
  twilioSid: Deno.env.get('TWILIO_ACCOUNT_SID') ?? '',
  twilioToken: Deno.env.get('TWILIO_AUTH_TOKEN') ?? '',
  twilioService: Deno.env.get('TWILIO_MESSAGE_SERVICE_SID') ?? '',
}

Deno.serve(async (req) => {
  const methodError = requirePost(req)
  if (methodError) return methodError
  try {
    const r = await handleSendSms(await readText(req), req.headers, env, serviceRpc)
    return json(r.status, r.body)
  } catch (e) {
    if (e instanceof RequestError) return json(e.status, { error: { http_code: e.status, message: e.message } })
    console.error('send-sms failed:', e instanceof Error ? e.message : 'unknown error')
    return json(500, { error: { http_code: 500, message: 'Couldn\'t send the code. Try again in a minute.' } })
  }
})
