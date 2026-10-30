// Shared transport checks. Authorization remains in the database or the service-key check.
export class RequestError extends Error {
  status: number
  constructor(message: string, status: number) { super(message); this.status = status }
}

export function requirePost(req: Request): Response | null {
  return req.method === 'POST' ? null : new Response(null, { status: 405, headers: { allow: 'POST' } })
}

export function isServiceRequest(req: Request, key: string | undefined): boolean {
  return !!key && req.headers.get('authorization') === `Bearer ${key}`
}

export async function readText(req: Request, limit = 16384): Promise<string> {
  const declared = req.headers.get('content-length')
  if (declared && (!/^\d+$/.test(declared) || Number(declared) > limit)) {
    throw new RequestError('Request too large.', 413)
  }
  const reader = req.body?.getReader()
  if (!reader) return ''
  const chunks: Uint8Array[] = []
  let size = 0
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (done) break
      size += value.byteLength
      if (size > limit) {
        await reader.cancel()
        throw new RequestError('Request too large.', 413)
      }
      chunks.push(value)
    }
  } finally { reader.releaseLock() }
  const bytes = new Uint8Array(size)
  let offset = 0
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength }
  return new TextDecoder().decode(bytes)
}

export async function readJson(req: Request, limit?: number): Promise<Record<string, unknown>> {
  if (req.headers.get('content-type')?.split(';')[0].trim().toLowerCase() !== 'application/json') {
    throw new RequestError('JSON required.', 415)
  }
  let value: unknown
  try { value = JSON.parse(await readText(req, limit)) } catch (e) {
    if (e instanceof RequestError) throw e
    throw new RequestError('Invalid JSON.', 400)
  }
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new RequestError('Invalid request.', 400)
  return value as Record<string, unknown>
}

export function uuid(value: unknown): string {
  if (typeof value !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value)) {
    throw new RequestError('Invalid identifier.', 400)
  }
  return value
}
