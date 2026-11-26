// One-time import source for housing societies in Pune, from OpenStreetMap (Overpass API).
// Run once: node scripts/osm_societies.mjs  ->  supabase/osm/pune_societies.geojson
// Named ways and relations tagged landuse=residential or residential=gated inside the Pune bbox become Polygon
// features {osm_id: "way/123" | "relation/45", name}, simplified to about 5 m and rounded to 6 decimals; anything
// over 0.5 km² (a whole neighbourhood, not a society) is left out. The Console bundles the file and sends it to
// ops_import_societies, which adds them as suggestions.
// Overpass's answer is kept in supabase/osm/.overpass_raw.json (git-ignored; OSM_RAW to use another file): with it
// there, the file is rebuilt without downloading again.
// Data © OpenStreetMap contributors, ODbL 1.0 (https://www.openstreetmap.org/copyright): keep the attribution.
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'

const BBOX = '18.40,73.70,18.65,74.00' // south, west, north, east
const OUT = new URL('../supabase/osm/pune_societies.geojson', import.meta.url)
const query = `[out:json][timeout:180];
(
  way["landuse"="residential"]["name"](${BBOX});
  relation["landuse"="residential"]["name"](${BBOX});
  way["residential"="gated"]["name"](${BBOX});
  relation["residential"="gated"]["name"](${BBOX});
);
out geom;`

// Overpass's answer: read from the cache file if it's there, else downloaded once and kept there.
const raw = process.env.OSM_RAW || new URL('../supabase/osm/.overpass_raw.json', import.meta.url)
let elements
if (existsSync(raw)) {
  ({ elements } = JSON.parse(readFileSync(raw, 'utf8')))
} else {
  const res = await fetch('https://overpass-api.de/api/interpreter', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded', 'User-Agent': 'osm-societies-import/1.0' },
    body: 'data=' + encodeURIComponent(query),
  })
  if (!res.ok) throw new Error(`Overpass answered ${res.status}`)
  const text = await res.text()
  mkdirSync(new URL('.', OUT), { recursive: true })
  writeFileSync(raw, text)
  ;({ elements } = JSON.parse(text))
}

const pt = (p) => [p.lon, p.lat]
const same = (a, b) => a[0] === b[0] && a[1] === b[1]

// Joins way pieces end to end into closed rings (a relation's outer boundary often comes in pieces).
function rings(pieces) {
  const todo = pieces.map((w) => w.map(pt)).filter((w) => w.length > 1)
  const out = []
  while (todo.length) {
    let ring = todo.shift()
    let grew = true
    while (!same(ring[0], ring.at(-1)) && grew) {
      grew = false
      for (let i = 0; i < todo.length; i++) {
        const w = todo[i]
        if (same(ring.at(-1), w[0])) ring = ring.concat(w.slice(1))
        else if (same(ring.at(-1), w.at(-1))) ring = ring.concat(w.slice(0, -1).reverse())
        else continue
        todo.splice(i, 1)
        grew = true
        break
      }
    }
    if (same(ring[0], ring.at(-1)) && ring.length >= 4) out.push(ring)
  }
  return out
}

// Douglas-Peucker in degrees (5e-5 is about 5 m here).
function simplify(ring, tol = 5e-5) {
  const keep = new Uint8Array(ring.length)
  keep[0] = keep[ring.length - 1] = 1
  const stack = [[0, ring.length - 1]]
  while (stack.length) {
    const [a, b] = stack.pop()
    const [x1, y1] = ring[a]
    const [x2, y2] = ring[b]
    const len = Math.hypot(x2 - x1, y2 - y1)
    let far = -1
    let best = tol
    for (let i = a + 1; i < b; i++) {
      // A closed ring starts and ends on one point: measure from that point instead of from a line.
      const d = len === 0 ? Math.hypot(ring[i][0] - x1, ring[i][1] - y1)
        : Math.abs((x2 - x1) * (y1 - ring[i][1]) - (x1 - ring[i][0]) * (y2 - y1)) / len
      if (d > best) { best = d; far = i }
    }
    if (far > 0) { keep[far] = 1; stack.push([a, far], [far, b]) }
  }
  const s = ring.filter((_, i) => keep[i]).map(([x, y]) => [+x.toFixed(6), +y.toFixed(6)])
  return s.length >= 4 ? s : null
}

const area = (r) => Math.abs(r.reduce((s, p, i) => (i ? s + (r[i - 1][0] * p[1] - p[0] * r[i - 1][1]) : s), 0)) / 2
// Square metres of a ring in degrees, near Pune's latitude.
const m2 = (r) => area(r) * 111320 * 111320 * Math.cos((r[0][1] * Math.PI) / 180)
const MAX_M2 = 500000
const features = []
let big = 0
for (const e of elements) {
  const name = e.tags?.name?.trim()
  // An older cached answer may still hold place=neighbourhood areas: only residential ones count.
  if (!name || !(e.tags.landuse === 'residential' || e.tags.residential === 'gated')) continue
  const outer = e.type === 'way' ? rings([e.geometry ?? []])
    : rings((e.members ?? []).filter((m) => m.type === 'way' && m.role !== 'inner').map((m) => m.geometry ?? []))
  const ring = outer.map((r) => simplify(r)).filter(Boolean).sort((a, b) => area(b) - area(a))[0]
  if (!ring) continue
  if (m2(ring) > MAX_M2) { big += 1; continue }
  features.push({ type: 'Feature', properties: { osm_id: `${e.type}/${e.id}`, name },
                  geometry: { type: 'Polygon', coordinates: [ring] } })
}

mkdirSync(new URL('.', OUT), { recursive: true })
writeFileSync(OUT, JSON.stringify({
  type: 'FeatureCollection',
  attribution: '© OpenStreetMap contributors, ODbL (https://www.openstreetmap.org/copyright)',
  generated: new Date().toISOString().slice(0, 10),
  bbox: [73.70, 18.40, 74.00, 18.65],
  features,
}))
console.log(`${features.length} societies from ${elements.length} OSM elements (${big} over 0.5 km² left out) -> ${OUT.pathname}`)
