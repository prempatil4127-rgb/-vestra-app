// Database trigger (new notification) -> push to the user's phones. Only callable with the service key.
import { googleAccessToken, type Notice, sendPush, type ServiceAccount } from '../_shared/push.ts'
import { json, serviceRpc } from '../_shared/supabase.ts'

const account: ServiceAccount | null = JSON.parse(Deno.env.get('FIREBASE_SERVICE_ACCOUNT') ?? 'null')

Deno.serve(async (req) => {
  if (req.headers.get('authorization') !== `Bearer ${Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')}`) {
    return json(401, { message: 'Service key required.' })
  }
  if (!account) return json(200, { sent: 0, skipped: 'FIREBASE_SERVICE_ACCOUNT is not set' })
  const notice: Notice = await req.json()
  const tokens = (await serviceRpc('push_targets', { p_user: notice.user_id })) as string[]
  if (tokens.length === 0) return json(200, { sent: 0 })
  const sent = await sendPush(notice, {
    tokens,
    projectId: account.project_id,
    accessToken: await googleAccessToken(account),
    drop: (token) => serviceRpc('drop_push_token', { p_token: token }),
  })
  return json(200, { sent })
})
