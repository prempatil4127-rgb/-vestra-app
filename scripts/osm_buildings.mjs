// One-time import source for building outlines around the dark stores, from OpenStreetMap (Overpass API).
// Run once: node scripts/osm_buildings.mjs [--km 5]  ->  supabase/osm/pune_buildings.geojson
// Stores come from supabase/osm/stores.json (code, lat, lng; edit it when stores change). Every way["building"] and
// multipolygon relation["building"] within --km (default 5) of a store becomes a Polygon feature
// {osm_id: "way/123" | "relation/45", name (or null), kind (OSM's building= value)}, simplified to about 1 m and
// rounded to 6 decimals; anything over 0.2 km² is left out. scripts/load_buildings.mjs loads the file.
// Overpass's answer is kept in supabase/osm/.overpass_buildings_raw.json (git-ignored): with it there, the file is
// rebuilt without downloading again (also with a smaller --km).
// Data © OpenStreetMap contributors, ODbL 1.0 (https://www.openstreetmap.org/copyright): keep the attribution.
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs'

const kmArg = process.argv.indexOf('--km')
const KM = kmArg > 0 ? Number(process.argv[kmArg + 1]) : 5
const OSM = new URL('../supabase/osm/', import.meta.url)
const OUT = new URL('pune_buildings.geojson', OSM)
const RAW = new URL('.overpass_buildings_raw.json', OSM)
const stores = JSON.parse(readFileSync(new URL('stores.json', OSM), 'utf8'))

// The download always covers 5 km (so a smaller --km later needs no new download).
const box = ({ lat, lng }) => {
  const dLat = 5 / 111.32
  const dLng = 5 / (111.32 * Math.cos((lat * Math.PI) / 180))
  return `${(lat - dLat).toFixed(5)},${(lng - dLng).toFixed(5)},${(lat + dLat).toFixed(5)},${(lng + dLng).toFixed(5)}`
}
// One request a store (a single big one times out at the server), each tried up to 5 times a minute apart (Overpass
// often answers 502 when busy); all answers cached together.
const query = (s) => `[out:json][timeout:300];
(
  way["building"](${box(s)});
  relation["building"]["type"="multipolygon"](${box(s)});
);
out geom;`
const overpass = async (q) => {
  for (let i = 0; ; i++) {
    const res = await fetch('https://overpass-api.de/api/interpreter', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded', 'User-Agent': 'osm-buildings-import/1.0' },
      body: 'data=' + encodeURIComponent(q),
    })
    if (res.ok) return (await res.json()).elements
    if (i >= 4) throw new Error(`Overpass answered ${res.status}`)
    console.log(`Overpass answered ${res.status}; trying again in a minute`)
    await new Promise((r) => setTimeout(r, 60000))
  }
}

let elements
if (existsSync(RAW)) {
  ({ elements } = JSON.parse(readFileSync(RAW, 'utf8')))
} else {
  elements = []
  for (const s of stores) elements.push(...(await overpass(query(s))))
  mkdirSync(OSM, { recursive: true })
  writeFileSync(RAW, JSON.stringify({ elements }))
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

// Douglas-Peucker in degrees (1e-5 is about 1 m here). A closed ring starts and ends on one point: distances are
// measured from that point while the baseline has no length.
function simplify(ring, tol = 1e-5) {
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
const m2 = (r) => area(r) * 111320 * 111320 * Math.cos((r[0][1] * Math.PI) / 180)
const km = (lat1, lng1, lat2, lng2) => {
  const r = Math.PI / 180
  const a = Math.sin(((lat2 - lat1) * r) / 2) ** 2
    + Math.cos(lat1 * r) * Math.cos(lat2 * r) * Math.sin(((lng2 - lng1) * r) / 2) ** 2
  return 12742 * Math.asin(Math.sqrt(a))
}
const near = (ring) => {
  const lng = ring.reduce((s, p) => s + p[0], 0) / ring.length
  const lat = ring.reduce((s, p) => s + p[1], 0) / ring.length
  return stores.some((s) => km(lat, lng, s.lat, s.lng) <= KM)
}

const features = []
let big = 0
let far = 0
const seen = new Set()
for (const e of elements) {
  const id = `${e.type}/${e.id}`
  if (seen.has(id) || !e.tags?.building) continue
  seen.add(id)
  const outer = e.type === 'way' ? rings([e.geometry ?? []])
    : rings((e.members ?? []).filter((m) => m.type === 'way' && m.role !== 'inner').map((m) => m.geometry ?? []))
  const ring = outer.map((r) => simplify(r)).filter(Boolean).sort((a, b) => area(b) - area(a))[0]
  if (!ring) continue
  if (m2(ring) > 200000) { big += 1; continue }
  if (!near(ring)) { far += 1; continue }
  features.push({ type: 'Feature', properties: { osm_id: id, name: e.tags.name?.trim() || null, kind: e.tags.building },
                  geometry: { type: 'Polygon', coordinates: [ring] } })
}

writeFileSync(OUT, JSON.stringify({
  type: 'FeatureCollection',
  attribution: '© OpenStreetMap contributors, ODbL (https://www.openstreetmap.org/copyright)',
  generated: new Date().toISOString().slice(0, 10),
  within_km: KM,
  stores: stores.map((s) => s.code),
  features,
}))
const mb = (statSync(OUT).size / 1e6).toFixed(1)
console.log(`${features.length} buildings within ${KM} km (${big} over 0.2 km², ${far} farther away left out), ${mb} MB -> ${OUT.pathname}`)
