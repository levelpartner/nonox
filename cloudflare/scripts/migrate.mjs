// Applies supabase/bootstrap.sql and every new file in supabase/migrations/
// to the Postgres in DATABASE_URL, in order, recording each in
// nonox_meta.applied_migrations so a later release applies only new files.
//
// Auth (GoTrue) and Storage create their own schemas on first start, and the
// app's migrations build on them, so deploy first: this script waits until
// https://<API_HOST>/auth/v1/health and /storage/v1/status answer.
//
// Usage: node scripts/migrate.mjs [--config <wrangler.jsonc>] [--no-wait] [--renames <file.json>]
import { createHash } from 'node:crypto'
import { readdirSync, readFileSync, writeFileSync, mkdtempSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { spawnSync } from 'node:child_process'
import { ROOT, loadEnv, run, wranglerVars } from './lib.mjs'

const env = loadEnv()
if (!env.DATABASE_URL) throw new Error('DATABASE_URL missing (see cloudflare/README.md)')
const vars = wranglerVars()

async function waitFor(url) {
  for (let i = 0; i < 60; i++) {
    try {
      const r = await fetch(url, { headers: { apikey: 'probe' } })
      if (r.status < 500) return console.log(`✓ ${url} → ${r.status}`)
    } catch {}
    await new Promise((r) => setTimeout(r, 5000))
  }
  throw new Error(`${url} did not come up; check \`npx wrangler tail\``)
}

if (!process.argv.includes('--no-wait')) {
  await waitFor(`https://${vars.API_HOST}/auth/v1/health`)
  await waitFor(`https://${vars.API_HOST}/storage/v1/status`)
}

const q = (sql) => {
  const r = spawnSync('psql', [env.DATABASE_URL, '-At', '-v', 'ON_ERROR_STOP=1', '-c', sql], { encoding: 'utf8' })
  if (r.status !== 0) throw new Error(r.stderr)
  return r.stdout.trim()
}
const lit = (s) => `'${s.replace(/'/g, "''")}'`
// --renames <file.json>: {"old.sql": "new.sql"} for migration files renamed
// after they were applied, so the record follows the file and it is not re-run.
const ri = process.argv.indexOf('--renames')
if (ri > 0) {
  for (const [from, to] of Object.entries(JSON.parse(readFileSync(process.argv[ri + 1], 'utf8')))) {
    q(`UPDATE nonox_meta.applied_migrations SET name = ${lit(to)} WHERE name = ${lit(from)} AND NOT EXISTS (SELECT 1 FROM nonox_meta.applied_migrations WHERE name = ${lit(to)})`)
  }
}
const applied = new Set(q('SELECT name FROM nonox_meta.applied_migrations').split('\n').filter(Boolean))
const dir = join(ROOT, 'supabase/migrations')
const files = readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()
const pending = files.filter((f) => !applied.has(f))
console.log(`${files.length} migrations, ${applied.size} applied, ${pending.length} pending`)
if (!pending.length) process.exit(0)

// One psql session: \i each file, record it, reset session state, next.
// ON_ERROR_STOP halts on the first failure with everything before it recorded.
// PlanetScale's default role is not a superuser, so it cannot set PostgREST's
// pgrst.* placeholders on a role. The Rest container gets those as PGRST_*
// env instead (src/worker.ts); the migration runs with that statement commented.
const ROLE_PGRST = /^\s*alter\s+role\s+authenticator\s+set\s+pgrst\.[^;]*;/gim
const work = mkdtempSync(join(tmpdir(), 'nonox-'))
const source = (path) => {
  const sql = readFileSync(path, 'utf8')
  if (sql.search(ROLE_PGRST) < 0) return path
  const copy = join(work, path.split('/').pop())
  writeFileSync(copy, sql.replace(ROLE_PGRST, (m) => `-- set by PGRST_* env in cloudflare/src/worker.ts: ${m.trim()}`))
  return copy
}
let script = '\\set ON_ERROR_STOP on\n'
if (!applied.size) script += `\\i ${lit(join(ROOT, 'supabase/bootstrap.sql'))}\n`
for (const f of pending) {
  const path = join(dir, f)
  const sha = createHash('sha256').update(readFileSync(path)).digest('hex')
  script += `\\echo ${f}\n\\i ${lit(source(path))}\nRESET ROLE;\nRESET ALL;\nINSERT INTO nonox_meta.applied_migrations (name, sha256) VALUES (${lit(f)}, ${lit(sha)});\n`
}
const tmp = join(work, 'migrate.sql')
writeFileSync(tmp, script)
run('psql', [env.DATABASE_URL, '-q', '-v', 'ON_ERROR_STOP=1', '-f', tmp], { env: { PGOPTIONS: '-c client_min_messages=warning' } })
console.log('✓ migrations applied')
