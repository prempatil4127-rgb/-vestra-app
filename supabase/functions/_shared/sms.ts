// Supabase "Send SMS" auth hook: per-number code limit (otp_send_allowed), then the text through MSG91 when its key
// and DLT template are set (about ₹0.25 a code), else Twilio (about ₹7).
// Only web-standard APIs, so the same file runs in Deno (Supabase) and Node (tests).
// Never log the code, the full phone number or any secret: providers' error messages can contain the number.
import type { Rpc } from './razorpay.ts'

export type SmsEnv = {
  hookSecret: string; twilioSid: string; twilioToken: string; twilioService: string
  msg91Key?: string; msg91Template?: string
}
export type HookResult = { status: number; body: unknown }

const fail = (status: number, message: string): HookResult => ({ status, body: { error: { http_code: status, message } } })
const bytes = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0))

/**
 * Standard Webhooks check (what Supabase signs hooks with): HMAC-SHA256 of `id.timestamp.body`, base64, under the
 * base64 key from the secret `v1,whsec_<key>`. Timestamps more than 5 minutes off are refused (replays).
 */
export async function verifyHook(body: string, headers: Headers, secret: string, now = Date.now()): Promise<boolean> {
  const id = headers.get('webhook-id')
  const ts = headers.get('webhook-timestamp')
  const sigs = headers.get('webhook-signature')
  if (!secret || !id || !ts || !sigs || !/^\d+$/.test(ts) || Math.abs(now / 1000 - Number(ts)) > 300) return false
  try {
    const key = await crypto.subtle.importKey('raw', bytes(secret.replace(/^v1,/, '').replace(/^whsec_/, '')),
      { name: 'HMAC', hash: 'SHA-256' }, false, ['verify'])
    const data = new TextEncoder().encode(`${id}.${ts}.${body}`)
    for (const s of sigs.split(' ')) {
      const [version, sig] = s.split(',')
      if (version === 'v1' && sig && (await crypto.subtle.verify('HMAC', key, bytes(sig), data))) return true
    }
  } catch {
    // Bad base64 in the secret or a signature: not signed by us.
  }
  return false
}

export const smsText = (otp: string) => `${otp} is your Vestra login code. Don't share it with anyone.`

/** Handles one hook call. Errors use the auth-hook shape, so Supabase passes the message on to the app. */
export async function handleSendSms(body: string, headers: Headers, env: SmsEnv, rpc: Rpc,
                                    send: typeof fetch = fetch): Promise<HookResult> {
  if (!(await verifyHook(body, headers, env.hookSecret))) return fail(401, 'Invalid signature.')
  let phone: string, otp: string
  try {
    const event = JSON.parse(body)
    phone = String(event?.user?.phone ?? '').replace(/\D/g, '')
    otp = String(event?.sms?.otp ?? '')
  } catch {
    return fail(400, 'Invalid request.')
  }
  if (!/^\d{8,15}$/.test(phone) || !/^\d{4,10}$/.test(otp)) return fail(400, 'Invalid request.')

  const gate = (await rpc('otp_send_allowed', { p_phone: phone })) as { allowed: boolean; retry_after_seconds: number }
  if (!gate.allowed) {
    const minutes = Math.max(1, Math.ceil(gate.retry_after_seconds / 60))
    return fail(429, `Too many codes. Try again in ${minutes} minute${minutes === 1 ? '' : 's'}.`)
  }

  const msg91 = Boolean(env.msg91Key && env.msg91Template)
  const provider = msg91 ? 'MSG91' : 'Twilio'
  let r: Response
  try {
    r = msg91
      // MSG91 Flow: the DLT-approved template holds the text; ##otp## in it is filled from `otp`.
      ? await send('https://control.msg91.com/api/v5/flow', {
          method: 'POST',
          headers: { authkey: env.msg91Key!, 'content-type': 'application/json', accept: 'application/json' },
          body: JSON.stringify({ template_id: env.msg91Template, short_url: '0', recipients: [{ mobiles: phone, otp }] }),
        })
      : await send(`https://api.twilio.com/2010-04-01/Accounts/${env.twilioSid}/Messages.json`, {
          method: 'POST',
          headers: {
            authorization: 'Basic ' + btoa(`${env.twilioSid}:${env.twilioToken}`),
            'content-type': 'application/x-www-form-urlencoded',
          },
          body: new URLSearchParams({ To: `+${phone}`, MessagingServiceSid: env.twilioService, Body: smsText(otp) }),
        })
  } catch {
    console.error(`send-sms: ${provider} unreachable`)
    return fail(502, 'Couldn\'t send the code. Try again in a minute.')
  }
  // MSG91 can answer 200 with {"type":"error"}, so its body decides too.
  const reply = await r.json().catch(() => null)
  if (!r.ok || (msg91 && reply?.type !== 'success')) {
    const code = msg91 ? reply?.type : reply?.code
    console.error(`send-sms: ${provider} refused (status ${r.status}, code ${code}, number ending ${phone.slice(-2)})`)
    return fail(502, 'Couldn\'t send the code. Try again in a minute.')
  }
  return { status: 200, body: {} }
}
