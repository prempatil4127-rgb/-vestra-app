// Customer app -> Ask Vestra, the stylist: style ideas made of pieces in stock at the shopper's store, from their words
// or a photo. Uses Claude when ANTHROPIC_API_KEY is set; otherwise the word reader answers and photos are turned away.
import Anthropic from '@anthropic-ai/sdk'
import { readJson, requirePost, RequestError, uuid } from '../_shared/request.ts'
import { askStylist, browseArgs, type Card, parseAsk, type Vocab } from '../_shared/stylist.ts'
import { cors, json, userRpc } from '../_shared/supabase.ts'

const client = Deno.env.get('ANTHROPIC_API_KEY') ? new Anthropic() : null

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  const methodError = requirePost(req)
  if (methodError) return methodError
  try {
    const rpc = userRpc(req)
    await rpc('claim_provider_action', { p_action: 'stylist' }) // as the shopper: signed in, 10 a minute
    const body = await readJson(req, 3_000_000) // a photo comes as base64
    const ask = parseAsk(body)
    const store = body.store_id == null ? null : uuid(body.store_id)
    const vocab = (await rpc('stylist_vocab', {})) as Vocab
    const search = async (f: Parameters<typeof browseArgs>[1]) => (await rpc('browse', browseArgs(store, f))) as Card[]
    return json(200, await askStylist(ask, { vocab, search, client }))
  } catch (e) {
    const message = (e as Error).message
    if (message === 'RATE_LIMITED') return json(429, { message: 'Too many questions. Wait a minute and ask again.' })
    if (message === 'BAD_REQUEST') return json(400, { message: 'Ask in a few words, or send one photo.' })
    if (e instanceof RequestError) return json(e.status, { message: e.message })
    console.error(e)
    return json(400, { message: (e as { hint?: string }).hint ?? 'The stylist is busy. Try again.' })
  }
})
