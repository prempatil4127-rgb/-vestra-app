// Firebase Cloud Messaging (HTTP v1) with a Google service account. Web-standard APIs only, so it runs in
// Deno (Supabase) and Node (tests).

export type Notice = { user_id: string; kind: string; title: string; body: string; data?: Record<string, unknown> }
export type ServiceAccount = { client_email: string; private_key: string; project_id: string }

const b64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
const encode = (o: unknown) => b64url(new TextEncoder().encode(JSON.stringify(o)))

let cached: { token: string; until: number } | null = null

/** OAuth token for FCM: a JWT signed with the service account's key, exchanged at Google. Reused for 50 minutes. */
export async function googleAccessToken(sa: ServiceAccount, fetchFn: typeof fetch = fetch): Promise<string> {
  const now = Math.floor(Date.now() / 1000)
  if (cached && cached.until > now) return cached.token
  const unsigned = `${encode({ alg: 'RS256', typ: 'JWT' })}.${
    encode({
      iss: sa.client_email,
      scope: 'https://www.googleapis.com/auth/firebase.messaging',
      aud: 'https://oauth2.googleapis.com/token',
      iat: now,
      exp: now + 3600,
    })
  }`
  const der = Uint8Array.from(atob(sa.private_key.replace(/-----[^-]+-----|\s/g, '')), (c) => c.charCodeAt(0))
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, [
    'sign',
  ])
  const signature = new Uint8Array(
    await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, new TextEncoder().encode(unsigned)),
  )
  const r = await fetchFn('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: `${unsigned}.${b64url(signature)}`,
    }),
  })
  const json = await r.json()
  if (!r.ok) throw new Error(`Google token: ${json.error_description ?? r.status}`)
  cached = { token: json.access_token, until: now + 50 * 60 }
  return json.access_token
}

/** Rider and picker offers are urgent and useless after they expire; everything else can wait a little. */
export function fcmMessage(token: string, n: Notice) {
  const urgent = n.kind === 'delivery_offer' || n.kind === 'pick_offer'
  return {
    token,
    notification: { title: n.title, body: n.body },
    data: Object.fromEntries(Object.entries({ kind: n.kind, ...n.data }).map(([k, v]) => [k, String(v)])),
    android: { priority: urgent ? 'high' : 'normal', ttl: urgent ? '30s' : '3600s' },
    apns: { headers: { 'apns-priority': urgent ? '10' : '5' }, payload: { aps: { sound: 'default' } } },
  }
}

/** Sends to every phone of the user. Phones FCM no longer knows are removed. Returns how many got it. */
export async function sendPush(n: Notice, opts: {
  tokens: string[]
  projectId: string
  accessToken: string
  drop: (token: string) => Promise<unknown>
  fetchFn?: typeof fetch
}): Promise<number> {
  const fetchFn = opts.fetchFn ?? fetch
  let sent = 0
  for (const token of opts.tokens) {
    const r = await fetchFn(`https://fcm.googleapis.com/v1/projects/${opts.projectId}/messages:send`, {
      method: 'POST',
      headers: { authorization: `Bearer ${opts.accessToken}`, 'content-type': 'application/json' },
      body: JSON.stringify({ message: fcmMessage(token, n) }),
    })
    if (r.ok) {
      sent++
      continue
    }
    const err = await r.json().catch(() => ({}))
    const unregistered = err?.error?.details?.some((d: { errorCode?: string }) => d.errorCode === 'UNREGISTERED')
    if (r.status === 404 || unregistered) await opts.drop(token)
    else console.error(`push ${n.kind}:`, r.status, err?.error?.message)
  }
  return sent
}
