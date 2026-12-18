// One-time (re-runnable) setup of a NoNox deployment on Cloudflare.
//
//   1. generates the JWT secret, the anon/service_role keys and role passwords
//      (kept in cloudflare/.secrets.local.json, gitignored; back it up)
//   2. creates the Supabase roles and schemas on your Postgres (db/roles.sql)
//   3. creates the R2 bucket for documents
//   4. uploads every secret to the Worker with `wrangler secret bulk`
//
// Needs in .dev.vars (repo root) or the environment:
//   DATABASE_URL            postgres role connection string (PlanetScale, port 5432)
//   R2_ACCESS_KEY_ID        R2 API token (Object Read & Write on the bucket)
//   R2_SECRET_ACCESS_KEY
// Optional: APP_ENV_JSON   extra env for the app container (AI, email, …)
//           ANTHROPIC_API_KEY                             AI features (receipts, chat, suggestions)
//           CLOUDFLARE_EMAIL_API_TOKEN, CLOUDFLARE_EMAIL_ACCOUNT_ID, CLOUDFLARE_EMAIL_FROM  email via Cloudflare Email Sending
//           NONOX_FRAME_ANCESTORS  https origins allowed to show the app in an iframe
//           STRIPE_SECRET_KEY, STRIPE_WEBHOOK_SECRET, STRIPE_PRICE_MONTHLY, STRIPE_PRICE_YEARLY  subscriptions
//
// Usage: node scripts/setup.mjs [--config <wrangler.jsonc>]
import { createHmac, randomBytes } from 'node:crypto'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { CF_DIR, ROOT, loadEnv, run, roleUrl, wranglerConfigArgs, wranglerVars } from './lib.mjs'

const env = loadEnv()
for (const k of ['DATABASE_URL', 'R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY']) {
  if (!env[k]) {
    console.error(`Missing ${k}. Put it in ${ROOT}.dev.vars (gitignored). See cloudflare/README.md.`)
    process.exit(1)
  }
}

const b64url = (b) => Buffer.from(b).toString('base64url')
function jwt(payload, secret) {
  const head = b64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }))
  const body = b64url(JSON.stringify(payload))
  return `${head}.${body}.${createHmac('sha256', secret).update(`${head}.${body}`).digest('base64url')}`
}

const secretsFile = CF_DIR + '.secrets.local.json'
const s = existsSync(secretsFile) ? JSON.parse(readFileSync(secretsFile, 'utf8')) : {}
s.JWT_SECRET ??= randomBytes(48).toString('base64url')
const iat = Math.floor(Date.now() / 1000)
const exp = iat + 10 * 365 * 24 * 3600
s.ANON_KEY ??= jwt({ role: 'anon', iss: 'supabase', iat, exp }, s.JWT_SECRET)
s.SERVICE_ROLE_KEY ??= jwt({ role: 'service_role', iss: 'supabase', iat, exp }, s.JWT_SECRET)
s.AUTHENTICATOR_PW ??= randomBytes(24).toString('hex')
s.AUTH_ADMIN_PW ??= randomBytes(24).toString('hex')
s.STORAGE_ADMIN_PW ??= randomBytes(24).toString('hex')
s.CRON_SECRET ??= randomBytes(32).toString('hex')
s.PERSONNUMMER_ENCRYPTION_KEY ??= randomBytes(32).toString('hex')
s.SEND_EMAIL_HOOK_SECRET ??= `v1,whsec_${randomBytes(32).toString('base64')}`
writeFileSync(secretsFile, JSON.stringify(s, null, 2) + '\n', { mode: 0o600 })
console.log(`✓ secrets in ${secretsFile} (back this file up somewhere safe)`)

console.log('→ creating Supabase roles and schemas')
run('psql', [env.DATABASE_URL, '-v', 'ON_ERROR_STOP=1', '-q',
  '-v', `authenticator_pw=${s.AUTHENTICATOR_PW}`, '-v', `auth_admin_pw=${s.AUTH_ADMIN_PW}`, '-v', `storage_admin_pw=${s.STORAGE_ADMIN_PW}`,
  '-f', CF_DIR + 'db/roles.sql'])
console.log('✓ roles')

const vars = wranglerVars()
console.log(`→ R2 bucket ${vars.R2_BUCKET}`)
run('npx', ['wrangler', 'r2', 'bucket', 'create', vars.R2_BUCKET], { allowFail: true })

const secrets = {
  JWT_SECRET: s.JWT_SECRET,
  ANON_KEY: s.ANON_KEY,
  SERVICE_ROLE_KEY: s.SERVICE_ROLE_KEY,
  AUTH_DB_URL: roleUrl(env.DATABASE_URL, 'supabase_auth_admin', s.AUTH_ADMIN_PW),
  REST_DB_URL: roleUrl(env.DATABASE_URL, 'authenticator', s.AUTHENTICATOR_PW, { libpq: true }),
  STORAGE_DB_URL: roleUrl(env.DATABASE_URL, 'supabase_storage_admin', s.STORAGE_ADMIN_PW),
  R2_ACCESS_KEY_ID: env.R2_ACCESS_KEY_ID,
  R2_SECRET_ACCESS_KEY: env.R2_SECRET_ACCESS_KEY,
  CRON_SECRET: s.CRON_SECRET,
  PERSONNUMMER_ENCRYPTION_KEY: s.PERSONNUMMER_ENCRYPTION_KEY,
  SEND_EMAIL_HOOK_SECRET: s.SEND_EMAIL_HOOK_SECRET,
  APP_ENV_JSON: JSON.stringify({
    ...JSON.parse(env.APP_ENV_JSON || '{}'),
    // Plain .dev.vars keys the app reads: AI (src/lib/ai/config.ts), email via Cloudflare (email-provider.ts),
    // iframe embedding (src/lib/security/csp.ts), subscriptions (src/lib/stripe/client.ts).
    ...Object.fromEntries(
      ['ANTHROPIC_API_KEY', 'CLOUDFLARE_EMAIL_API_TOKEN', 'CLOUDFLARE_EMAIL_ACCOUNT_ID', 'CLOUDFLARE_EMAIL_FROM', 'NONOX_FRAME_ANCESTORS',
       'STRIPE_SECRET_KEY', 'STRIPE_WEBHOOK_SECRET', 'STRIPE_PRICE_MONTHLY', 'STRIPE_PRICE_YEARLY', 'NONOX_REQUIRE_SUBSCRIPTION',
       'NONOX_LEGAL_NAME', 'NONOX_LEGAL_REGISTRATION', 'NONOX_LEGAL_ORG_NUMBER', 'NONOX_LEGAL_VAT_NUMBER', 'NONOX_LEGAL_ADDRESS', 'NONOX_LEGAL_SEAT']
        .filter((k) => env[k])
        .map((k) => [k, env[k]]),
    ),
  }),
}
console.log('→ uploading Worker secrets')
run('npx', ['wrangler', 'secret', 'bulk', ...wranglerConfigArgs()], { input: JSON.stringify(secrets) })
console.log('✓ setup done. Next: npm run deploy, then npm run migrate')
