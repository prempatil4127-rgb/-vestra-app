// Loads supabase/osm/pune_buildings.geojson (scripts/osm_buildings.mjs) into the buildings table (migration 186), in
// batches of 2000, skipping buildings already there (on conflict (osm_id) do nothing).
//   node scripts/load_buildings.mjs            the local dev database (supabase/local/.data); the dev API must be
//                                              stopped first (npm run dev:stop), or the data could be damaged.
//   node scripts/load_buildings.mjs --sql      writes supabase/osm/pune_buildings_load.sql for a live project and
//                                              prints the psql command to run it. This script never connects to live.
import { randomBytes } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const SRC = new URL('../supabase/osm/pune_buildings.geojson', import.meta.url)
const SQL_OUT = new URL('../supabase/osm/pune_buildings_load.sql', import.meta.url)
const BATCH = 2000
const features = JSON.parse(readFileSync(SRC, 'utf8')).features
  .filter((f) => f.geometry?.type === 'Polygon' && f.properties?.osm_id)
  .map((f) => ({ osm_id: f.properties.osm_id, name: f.properties.name ?? null, kind: f.properties.kind ?? null, geometry: f.geometry }))

const insert = (json) => `insert into public.buildings (osm_id, name, kind, area)
select f ->> 'osm_id', f ->> 'name', f ->> 'kind',
       extensions.st_setsrid(extensions.st_geomfromgeojson((f -> 'geometry')::text), 4326)::extensions.geography
from jsonb_array_elements(${json}) f
on conflict (osm_id) do nothing;`

const batches = []
for (let i = 0; i < features.length; i += BATCH) batches.push(features.slice(i, i + BATCH))

if (process.argv.includes('--sql')) {
  // A fresh dollar-quote tag each run, never found in the data, so no name in the file can end the quote early.
  const tag = `$geo_${randomBytes(8).toString('hex')}$`
  const json = batches.map((b) => JSON.stringify(b))
  if (json.some((j) => j.includes(tag))) {
    console.error(`The data contains ${tag}; run again for another tag.`)
    process.exit(1)
  }
  const body = json.map((j) => insert(`${tag}${j}${tag}::jsonb`)).join('\n')
  writeFileSync(SQL_OUT, `-- Building outlines © OpenStreetMap contributors, ODbL. ${features.length} buildings in ${batches.length} batches.
-- Needs migration 20261127000186_buildings.sql on the database first.
begin;
set local statement_timeout = 0;
${body}
commit;
`)
  console.log(`Wrote ${SQL_OUT.pathname} (${features.length} buildings, ${batches.length} batches). To load into live:`)
  console.log(`  psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f supabase/osm/pune_buildings_load.sql`)
  process.exit(0)
}

// Local: the dev API holds supabase/local/.data open; opening it twice could damage it. Only a refused connection
// means it's stopped: an answer, a timeout or any other error stops here.
const probe = await fetch('http://localhost:54321/', { signal: AbortSignal.timeout(1500) }).then(() => 'up', (e) => e?.cause?.code ?? e?.name)
if (probe !== 'ECONNREFUSED') {
  console.error(probe === 'up' ? 'The dev API is running on :54321. Stop it first (npm run dev:stop), then run this again.'
    : `Couldn't tell whether the dev API on :54321 is stopped (${probe}). Make sure it is, then run this again.`)
  process.exit(1)
}
const { createDb } = await import(new URL('../supabase/local/pglite.mjs', import.meta.url))
const db = await createDb({ dataDir: fileURLToPath(new URL('../supabase/local/.data', import.meta.url)) })
if (!(await db.query(`select to_regclass('public.buildings') as t`)).rows[0].t) {
  console.error('The local database has no buildings table: apply migration 20261127000186_buildings.sql to it first.')
  await db.close()
  process.exit(1)
}
let added = 0
for (const [i, b] of batches.entries()) {
  const r = await db.query(insert('$1::jsonb'), [JSON.stringify(b)])
  added += r.affectedRows ?? 0
  console.log(`batch ${i + 1}/${batches.length}`)
}
await db.close()
console.log(`${added} buildings added (${features.length - added} were there already).`)
