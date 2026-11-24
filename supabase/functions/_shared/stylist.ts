// Ask Vestra, the stylist: turns a shopper's words, or a photo of an outfit, into style ideas made of Vestra pieces in
// stock. Claude reads the request and writes each idea as search filters; the database fills every idea with real
// pieces, so nothing is made up. Without an API key a word reader does the same job with less judgement.
// Used by the stylist Edge Function and by the local server (Node strips the types).
import type Anthropic from '@anthropic-ai/sdk'

export type Filters = {
  query?: string | null
  category?: string | null
  colours?: string[]
  occasions?: string[]
  max_price?: number | null // rupees
}
export type Idea = { title: string; line: string; filters: Filters }
export type Plan = { reply: string; ideas: Idea[]; follow_ups: string[] }
export type Vocab = { categories: { slug: string; name: string }[]; colours: string[]; occasions: string[] }
export type Turn = { role: 'user' | 'assistant'; text: string }
export type Ask = { message: string; history?: Turn[]; image?: { media_type: string; data: string } | null }
export type Card = Record<string, unknown>
export type Answer = { reply: string; ideas: (Idea & { products: Card[] })[]; follow_ups: string[]; ai: boolean }

const MODEL = 'claude-opus-5-5'

/** A shopper's question from the app, checked: up to 500 characters, 6 earlier turns, one JPEG/PNG/WebP photo. */
export function parseAsk(body: Record<string, unknown>): Ask {
  const bad = () => new Error('BAD_REQUEST')
  const message = typeof body.message === 'string' ? body.message.trim().slice(0, 500) : ''
  const history = Array.isArray(body.history) ? body.history.slice(-6) : []
  const turns: Turn[] = history.map((t) => {
    const x = t as Record<string, unknown>
    if ((x.role !== 'user' && x.role !== 'assistant') || typeof x.text !== 'string') throw bad()
    return { role: x.role, text: x.text.slice(0, 2000) }
  })
  let image: Ask['image'] = null
  if (body.image != null) {
    const i = body.image as Record<string, unknown>
    if (!['image/jpeg', 'image/png', 'image/webp'].includes(i.media_type as string) || typeof i.data !== 'string' ||
        i.data.length > 2_800_000 || !/^[A-Za-z0-9+/=]+$/.test(i.data)) throw bad()
    image = { media_type: i.media_type as string, data: i.data }
  }
  if (!message && !image) throw bad()
  return { message, history: turns, image }
}

const PLAN_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  required: ['reply', 'ideas', 'follow_ups'],
  properties: {
    reply: { type: 'string' },
    ideas: {
      type: 'array',
      items: {
        type: 'object',
        additionalProperties: false,
        required: ['title', 'line', 'filters'],
        properties: {
          title: { type: 'string' },
          line: { type: 'string' },
          filters: {
            type: 'object',
            additionalProperties: false,
            required: ['query', 'category', 'colours', 'occasions', 'max_price'],
            properties: {
              query: { anyOf: [{ type: 'string' }, { type: 'null' }] },
              category: { anyOf: [{ type: 'string' }, { type: 'null' }] },
              colours: { type: 'array', items: { type: 'string' } },
              occasions: { type: 'array', items: { type: 'string' } },
              max_price: { anyOf: [{ type: 'integer' }, { type: 'null' }] },
            },
          },
        },
      },
    },
    follow_ups: { type: 'array', items: { type: 'string' } },
  },
}

const system = (v: Vocab) =>
  `You are Vestra's stylist. Vestra delivers fashion, beauty and home decor in Pune within minutes.
Answer the shopper with up to 3 style ideas. Each idea is a short title, one friendly line, and search filters that find
the pieces in Vestra's catalogue. Use only these values in filters:
- category: one slug from ${JSON.stringify(v.categories.map((c) => c.slug))}, or null for any
- colours: from ${JSON.stringify(v.colours)}
- occasions: from ${JSON.stringify(v.occasions)}
- query: one or two plain words for the piece (e.g. "satin", "kurta"), or null
- max_price: a budget in rupees the shopper gave, or null
When the shopper sends a photo, describe the look in reply and make ideas that find similar pieces.
Write reply in one or two short, plain sentences. Give 2 to 4 follow_ups: short chips the shopper can tap to narrow
down (a colour, a budget like "Under 1000", an occasion). Only fashion, beauty and home decor; for anything else, say
so kindly in reply and give no ideas.`

/** Asks Claude for a plan. Returns null when it declines or answers badly, so the caller can fall back. */
export async function claudePlan(client: Anthropic, ask: Ask, vocab: Vocab): Promise<Plan | null> {
  const history = (ask.history ?? []).slice(-6).map((t) => ({ role: t.role, content: t.text }))
  const content: Anthropic.Beta.BetaContentBlockParam[] = []
  if (ask.image) {
    content.push({
      type: 'image',
      source: { type: 'base64', media_type: ask.image.media_type as 'image/jpeg', data: ask.image.data },
    })
  }
  content.push({ type: 'text', text: ask.message || 'Find pieces like the ones in this photo.' })
  const res = await client.beta.messages.create({
    model: MODEL,
    max_tokens: 4000,
    betas: ['server-side-fallback-2026-07-01'],
    fallbacks: 'default', // a declined request is retried on another model inside the same call
    output_config: { effort: 'low', format: { type: 'json_schema', schema: PLAN_SCHEMA } },
    system: system(vocab),
    messages: [...history, { role: 'user', content }],
  } as Anthropic.Beta.MessageCreateParamsNonStreaming)
  if (res.stop_reason === 'refusal') return null
  // The last text block: with a fallback, a declining model's partial text can come before the answer.
  const text = res.content.findLast((b) => b.type === 'text')
  if (!text || text.type !== 'text') return null
  try {
    return JSON.parse(text.text) as Plan
  } catch {
    return null
  }
}

const words = (s: string) => s.toLowerCase().replace(/[^a-z0-9₹ ]/g, ' ').split(/\s+/).filter(Boolean)
const singular = (w: string) => w.replace(/(ss|sh|ch|x)es$/, '$1').replace(/([^s])s$/, '$1') // dresses, kurtas -> dress, kurta

/** The word reader: colours, occasions, a category, and "under 2000" from the shopper's own words. */
// Everyday words for the occasions Vestra tags pieces with.
const SAME_AS: Record<string, string> = {
  office: 'work', meeting: 'work', interview: 'work', wedding: 'festive', diwali: 'festive', puja: 'festive',
  pooja: 'festive', sangeet: 'festive', club: 'party', clubbing: 'party', night: 'party', birthday: 'party',
  trip: 'travel', holiday: 'travel', vacation: 'travel', everyday: 'daily', lounge: 'casual', weekend: 'casual',
  dinner: 'date', anniversary: 'date', class: 'college',
}

export function readWords(message: string, vocab: Vocab): Plan {
  const text = message.toLowerCase()
  const ws = words(message).flatMap((w) => (SAME_AS[w] ? [w, SAME_AS[w]] : [w]))
  const has = (w: string) => ws.includes(w) || ws.map(singular).includes(singular(w))
  const colours = vocab.colours.filter((c) => words(c).every(has))
  const occasions = vocab.occasions.filter((o) => words(o.replace(/_/g, ' ')).every(has))
  const categories = vocab.categories.filter((c) => words(c.name).some((w) => w.length > 2 && has(w)))
  const budget = text.match(/(?:under|below|less than|upto|up to|within)\s*(?:rs\.?|₹|inr)?\s*(\d{3,6})/)
  const max_price = budget ? Number(budget[1]) : null
  // Nothing recognised: search the shopper's own words, without the budget.
  const rest = (budget ? text.replace(budget[0], '') : text).trim()
  const label = [colours[0], occasions[0]?.replace(/_/g, ' ')].filter(Boolean).join(' ')
  const ideas: Idea[] = (categories.length ? categories.slice(0, 3) : [null]).map((c) => ({
    title: [label, c?.name ?? 'picks'].filter(Boolean).join(' ').replace(/^./, (x) => x.toUpperCase()),
    line: max_price ? `In stock near you, under ₹${max_price}.` : 'In stock near you.',
    filters: { query: c || colours.length || occasions.length ? null : rest || null, category: c?.slug ?? null, colours, occasions, max_price },
  }))
  const follow_ups = [
    ...vocab.colours.filter((c) => !colours.includes(c)).slice(0, 2),
    max_price ? null : 'Under 1000',
    ...vocab.occasions.filter((o) => !occasions.includes(o)).slice(0, 1)
      .map((o) => o.replace(/_/g, ' ').replace(/^./, (x) => x.toUpperCase())),
  ].filter((x): x is string => !!x)
  return { reply: 'Here\'s what I found for you.', ideas, follow_ups }
}

/** browse() arguments for an idea's filters at a store; prices in browse are paise. */
export const browseArgs = (store: string | null, f: Filters) => ({
  p_store: store,
  p_query: f.query || null,
  p_category: f.category || null,
  p_colours: f.colours?.length ? f.colours : null,
  p_occasions: f.occasions?.length ? f.occasions : null,
  p_max_price: f.max_price ? f.max_price * 100 : null,
  p_limit: 12,
  p_ads: false, // the stylist's picks are never ads (migration 171)
})

/** Fills each idea with up to 6 pieces in stock. When nothing matches, it loosens step by step (the words, then the
 *  colour, then the occasion; never the category or budget) and says it's the closest; an idea that still finds
 *  nothing goes. */
export async function fill(plan: Plan, search: (f: Filters) => Promise<Card[]>): Promise<Answer['ideas']> {
  const out: Answer['ideas'] = []
  for (const idea of plan.ideas.slice(0, 3)) {
    const f = idea.filters
    const tries = [f, { ...f, query: null }, { ...f, query: null, colours: [] }, { ...f, query: null, colours: [], occasions: [] }]
    const tried = new Set<string>()
    for (const [i, t] of tries.entries()) {
      const key = JSON.stringify(t)
      if (tried.has(key)) continue
      tried.add(key)
      const products = (await search(t)).filter((p) => p.in_stock === true)
      if (products.length) {
        // The title drops what had to go ("Black party dresses" -> "Party dresses" when no black is in stock).
        const dropped = [...(f.colours ?? []).filter(() => !t.colours?.length), ...(f.occasions ?? []).filter(() => !t.occasions?.length)]
        const title = dropped.reduce((s, w) => s.replace(new RegExp(`\\b${w.replace(/_/g, ' ')}\\b\\s*`, 'i'), ''), idea.title).trim()
        out.push({
          ...idea,
          title: (title || idea.title).replace(/^./, (x) => x.toUpperCase()),
          line: i === 0 ? idea.line : 'Closest in stock near you.',
          products: products.slice(0, 6),
        })
        break
      }
    }
  }
  return out
}

/** One answer: Claude when there's a client, else the word reader. A photo needs Claude. */
export async function askStylist(ask: Ask, deps: {
  vocab: Vocab
  search: (f: Filters) => Promise<Card[]>
  client?: Anthropic | null
}): Promise<Answer> {
  let plan: Plan | null = null
  if (deps.client) {
    try {
      plan = await claudePlan(deps.client, ask, deps.vocab)
    } catch (e) {
      console.error('stylist: Claude failed, using the word reader', e)
    }
  }
  const ai = plan !== null
  if (!plan && ask.image) {
    return { reply: 'Photo search isn\'t switched on yet. Tell me what you\'re looking for in words instead.', ideas: [], follow_ups: [], ai }
  }
  plan ??= readWords(ask.message, deps.vocab)
  const ideas = await fill(plan, deps.search)
  return {
    reply: ideas.length || !plan.ideas.length ? plan.reply : 'I couldn\'t find that in stock near you right now. Try another colour or budget.',
    ideas,
    follow_ups: plan.follow_ups.slice(0, 4),
    ai,
  }
}
