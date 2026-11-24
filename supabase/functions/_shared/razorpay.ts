// Razorpay helpers shared by the Edge Functions. Only web-standard APIs, so the same file runs in
// Deno (Supabase) and Node (tests).

export type Rpc = (fn: string, args: Record<string, unknown>) => Promise<unknown>

const hex = (buf: ArrayBuffer) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('')

export async function hmacSha256(secret: string, body: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  )
  return hex(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(body)))
}

/** Constant-time compare, so the signature check doesn't leak timing. */
function same(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  let diff = 0
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return diff === 0
}

export async function validSignature(body: string, signature: string | null, secret: string): Promise<boolean> {
  return !!secret && !!signature && /^[0-9a-f]{64}$/.test(signature) && same(await hmacSha256(secret, body), signature)
}

export class Razorpay {
  private auth: string
  private base: string

  constructor(keyId: string, keySecret: string, base = 'https://api.razorpay.com/v1') {
    this.auth = 'Basic ' + btoa(`${keyId}:${keySecret}`)
    this.base = base
  }

  async call<T>(path: string, body: unknown): Promise<T> {
    const r = await fetch(this.base + path, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: this.auth },
      body: JSON.stringify(body),
    })
    const json = await r.json()
    if (!r.ok) throw Object.assign(new Error(`Razorpay ${path}: ${json?.error?.description ?? r.status}`), { status: r.status })
    return json as T
  }

  createOrder(amount: number, receipt: string, notes: Record<string, string>) {
    return this.call<{ id: string; amount: number }>('/orders', { amount, currency: 'INR', receipt, notes })
  }

  /** Single-use UPI QR for an exact amount, closed after 15 minutes. */
  createQr(amount: number, description: string, notes: Record<string, string>) {
    return this.call<{ id: string; image_url: string }>('/payments/qr_codes', {
      type: 'upi_qr',
      usage: 'single_use',
      fixed_amount: true,
      payment_amount: amount,
      description,
      close_by: Math.floor(Date.now() / 1000) + 15 * 60,
      notes,
    })
  }

  refund(paymentId: string, amount: number, notes: Record<string, string>) {
    return this.call<{ id: string; status: string }>(`/payments/${paymentId}/refund`, {
      amount,
      notes,
      speed: 'optimum',
    })
  }
}

/**
 * Handles one Razorpay webhook. Returns the HTTP status to send back.
 * Razorpay retries anything that isn't 2xx, and confirm_payment is safe to call twice.
 */
export async function handleWebhook(body: string, signature: string | null, secret: string, rpc: Rpc): Promise<number> {
  if (!(await validSignature(body, signature, secret))) return 401
  const event = JSON.parse(body)
  const payment = event.payload?.payment?.entity
  switch (event.event) {
    case 'payment.captured':
      if (!payment?.order_id) return 200 // Captured outside an order (e.g. a QR code) is handled below.
      await rpc('confirm_payment', {
        p_provider_order: payment.order_id,
        p_provider_payment: payment.id,
        p_method: payment.method,
        p_amount: payment.amount,
      })
      return 200
    case 'payment.failed':
      // Counts towards the payment safety switch (migration 169); nothing else changes, the shopper can retry.
      // error_source 'customer' (the shopper cancelled, wrong OTP...) is skipped there. Field names follow Razorpay's
      // docs for the payment entity: confirm them against a real payment.failed payload before relying on the skip.
      if (payment?.order_id) {
        await rpc('payment_failed', {
          p_provider_order: payment.order_id,
          p_provider_payment: payment.id,
          p_error_source: payment.error_source ?? null,
          p_error_reason: payment.error_reason ?? null,
        })
      }
      return 200
    case 'qr_code.credited': {
      const qr = event.payload?.qr_code?.entity
      await rpc('confirm_payment', {
        p_provider_order: qr.id,
        p_provider_payment: payment.id,
        p_method: payment.method ?? 'upi',
        p_amount: payment.amount,
      })
      return 200
    }
    case 'refund.processed':
    case 'refund.failed': {
      const refund = event.payload?.refund?.entity
      const ours = refund?.notes?.refund_id
      if (ours) {
        await rpc('mark_refund', {
          p_refund: ours,
          p_status: event.event === 'refund.processed' ? 'processed' : 'failed',
          p_provider_refund: refund.id,
        })
      }
      return 200
    }
    default:
      return 200 // Events we don't use are acknowledged so Razorpay stops retrying them.
  }
}

/**
 * Sends every approved refund to Razorpay. Returns how many were sent.
 * refunds_to_process claims what it returns, so a refund is never sent twice: one Razorpay turned down (4xx) is
 * released for the next run, and one with no clear answer stays claimed for a person to check.
 */
export async function processRefunds(rpc: Rpc, razorpay: Pick<Razorpay, 'refund'>): Promise<number> {
  const todo = (await rpc('refunds_to_process', {})) as {
    refund_id: string
    amount: number
    order_no: string
    provider_payment_id: string | null
  }[]
  let sent = 0
  for (const r of todo) {
    if (!r.provider_payment_id) {
      await rpc('mark_refund', { p_refund: r.refund_id, p_status: 'failed', p_provider_refund: null })
      continue
    }
    let done: { id: string }
    try {
      done = await razorpay.refund(r.provider_payment_id, r.amount, {
        refund_id: r.refund_id,
        order_no: r.order_no,
      })
    } catch (e) {
      console.error(`refund ${r.refund_id}:`, e)
      const status = (e as { status?: number }).status
      if (status !== undefined && status >= 400 && status < 500) await rpc('refund_not_sent', { p_refund: r.refund_id })
      continue
    }
    sent++
    try {
      await rpc('mark_refund', { p_refund: r.refund_id, p_status: 'processing', p_provider_refund: done.id })
    } catch (e) {
      // Razorpay has it; the refund stays claimed, so it isn't sent again. Its webhook still marks it done.
      console.error(`refund ${r.refund_id} sent as ${done.id} but not recorded:`, e)
    }
  }
  return sent
}
