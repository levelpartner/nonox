import { readFileSync, existsSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

export const CF_DIR = fileURLToPath(new URL('../', import.meta.url))
export const ROOT = fileURLToPath(new URL('../../', import.meta.url))

/** Read KEY=VALUE lines from .dev.vars files (repo root, then cloudflare/), then process.env wins. */
export function loadEnv() {
  const env = {}
  for (const f of [ROOT + '.dev.vars', CF_DIR + '.dev.vars']) {
    if (!existsSync(f)) continue
    for (const line of readFileSync(f, 'utf8').split('\n')) {
      const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*)\s*$/)
      if (m) env[m[1]] = m[2].replace(/^['"]|['"]$/g, '')
    }
  }
  return { ...env, ...process.env }
}

/** --config <path> passthrough for wrangler (the hosted deployment uses its own config). */
export function wranglerConfigArgs() {
  const i = process.argv.indexOf('--config')
  return i > 0 ? ['--config', process.argv[i + 1]] : []
}

/** Strip JSONC comments well enough for wrangler configs. */
export function readJsonc(path) {
  const src = readFileSync(path, 'utf8').replace(/^\s*\/\/.*$/gm, '').replace(/,(\s*[}\]])/g, '$1')
  return JSON.parse(src)
}

export function wranglerVars() {
  const args = wranglerConfigArgs()
  const path = args.length ? args[1] : CF_DIR + 'wrangler.jsonc'
  return readJsonc(path).vars ?? {}
}

export function run(cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, { stdio: opts.input ? ['pipe', 'inherit', 'inherit'] : 'inherit', input: opts.input, cwd: opts.cwd ?? CF_DIR, env: { ...process.env, ...opts.env } })
  // Never echo a connection string: args can hold DATABASE_URL with its password.
  const shown = args.slice(0, 3).map((a) => String(a).replace(/\/\/[^@/\s]*@/g, '//***@'))
  if (r.status !== 0 && !opts.allowFail) throw new Error(`${cmd} ${shown.join(' ')} … exited with ${r.status}`)
  return r.status
}

/** Connection URL for another role on the same server. Keeps PlanetScale's `role.<branch>` username suffix if present. */
export function roleUrl(databaseUrl, role, password, { libpq = false } = {}) {
  const u = new URL(databaseUrl)
  const user = decodeURIComponent(u.username)
  const dot = user.indexOf('.')
  u.username = encodeURIComponent(dot > 0 ? `${role}${user.slice(dot)}` : role)
  u.password = encodeURIComponent(password)
  if (!u.searchParams.has('sslmode')) u.searchParams.set('sslmode', 'require')
  // sslrootcert=system (PlanetScale's URL) is libpq-only. PostgREST's static libpq has no
  // system store, so it gets the bundle containers/rest/Dockerfile adds. GoTrue (pgx) and
  // storage-api (node-postgres) read it as a file path and exit; without it they verify
  // verify-full against the system roots on their own.
  if (u.searchParams.get('sslrootcert') === 'system') {
    if (libpq) u.searchParams.set('sslrootcert', '/etc/ssl/certs/ca-certificates.crt')
    else u.searchParams.delete('sslrootcert')
  }
  return u.toString()
}
