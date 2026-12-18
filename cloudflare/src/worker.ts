// NoNox on Cloudflare: one Worker in front of four Containers.
//
//   app.<domain>  → App container (the Next.js app, docker/Dockerfile)
//   api.<domain>  → /auth/v1    → GoTrue (Supabase Auth)
//                   /rest/v1    → PostgREST
//                   /storage/v1 → Supabase Storage API (files in R2)
//
// The Worker is the only gateway: it routes, sets CORS and starts containers.
// Postgres is PlanetScale Postgres created from the Cloudflare dashboard (or any Postgres).
// A one-minute Cron Trigger runs the scheduled jobs (src/jobs.ts).
import { Container } from '@cloudflare/containers'
// Required for outbound interception (containers call back into this stack, see below).
export { ContainerProxy } from '@cloudflare/containers'
import { cronMatches } from './cron'
import { JOBS } from './jobs'

/** The Durable Object context the Container base class expects (taken from its own signature). */
type ContainerCtx = ConstructorParameters<typeof Container>[0]

export interface Env {
  APP: DurableObjectNamespace<App>
  AUTH: DurableObjectNamespace<Auth>
  REST: DurableObjectNamespace<Rest>
  STORAGE: DurableObjectNamespace<Storage>

  APP_HOST: string // app.nonox.example.com
  API_HOST: string // api.nonox.example.com
  BRAND_NAME: string
  DISABLE_SIGNUP: string
  /** "true" signs new users in without an email confirmation (use until an email provider is set). */
  AUTH_AUTOCONFIRM?: string
  LOCATION_HINT?: string // e.g. weur: create the containers near the database
  VERSION?: { id: string } // version_metadata binding: changes on every deploy and secret update
  R2_BUCKET: string
  R2_ENDPOINT: string // https://<account>.r2.cloudflarestorage.com
  /** Hosted production only: the API host that may serve the hosted namespace (src/lib/domains/production-white-label-backend.ts). */
  NONOX_PRODUCTION_BACKEND_HOST?: string

  // Secrets (scripts/setup.mjs sets them)
  JWT_SECRET: string
  ANON_KEY: string
  SERVICE_ROLE_KEY: string
  AUTH_DB_URL: string
  REST_DB_URL: string
  STORAGE_DB_URL: string
  R2_ACCESS_KEY_ID: string
  R2_SECRET_ACCESS_KEY: string
  CRON_SECRET: string
  PERSONNUMMER_ENCRYPTION_KEY: string
  SEND_EMAIL_HOOK_SECRET: string
  APP_ENV_JSON?: string // optional extra env for the app (AI, email, integrations), JSON object
}

// One instance per service. With LOCATION_HINT the Durable Object (and its
// container) is created in that region, close to the database: every page makes
// many sequential queries, so distance multiplies. A Durable Object keeps the
// place it was first created, so the hint is part of the name.
function instance(ns: DurableObjectNamespace<Container<Env>>, env: Env) {
  const hint = env.LOCATION_HINT as DurableObjectLocationHint | undefined
  return ns.get(ns.idFromName(hint ? `main-${hint}` : 'main'), hint ? { locationHint: hint } : undefined)
}

// Env vars and secrets are read when a container starts, and the cron keeps the
// app awake, so after a deploy or a secret change a running container would keep
// the old ones. The first request on a new Worker version restarts it.
abstract class VersionedContainer extends Container<Env> {
  private checkedVersion?: string
  override async fetch(request: Request): Promise<Response> {
    const version = this.env.VERSION?.id
    if (version && version !== this.checkedVersion) {
      await this.ctx.blockConcurrencyWhile(async () => {
        if (version === this.checkedVersion) return
        const seen = await this.ctx.storage.get<string>('worker-version')
        if (seen !== version) {
          if (seen && this.ctx.container?.running) await this.destroy()
          await this.ctx.storage.put('worker-version', version)
        }
        this.checkedVersion = version
      })
    }
    return super.fetch(request)
  }
}

const appUrl = (env: Env) => `https://${env.APP_HOST}`
const apiUrl = (env: Env) => `https://${env.API_HOST}`

// A container cannot reach this stack's own hostnames over the internet (the
// connection times out), yet the app calls the API, Storage calls PostgREST and
// Auth calls the app's email hook by public URL. Those requests are routed here,
// inside the Worker; everything else goes out as usual. HTTPS interception
// re-signs with Cloudflare's CA, which each container is told to trust.
const INTERCEPT_CA = '/etc/cloudflare/certs/cloudflare-containers-ca.crt'
const routeOwnHosts = (request: Request, env: Env): Promise<Response> => {
  const host = new URL(request.url).hostname
  if (host === env.API_HOST) return routeApi(request, env)
  if (host === env.APP_HOST) return routeApp(request, env)
  return fetch(request)
}

export class App extends VersionedContainer {
  defaultPort = 3000
  interceptHttps = true
  // Node reads NODE_EXTRA_CA_CERTS once at startup and the interception CA can
  // appear just after the container starts: wait for it (up to 10 s), then run
  // the image's own entrypoint and command (docker/Dockerfile).
  entrypoint = ['sh', '-c', `i=0; while [ ! -s ${INTERCEPT_CA} ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; exec ./docker-entrypoint.sh node server.js`]
  sleepAfter = '30m'
  constructor(ctx: ContainerCtx, env: Env) {
    super(ctx, env)
    let extra: Record<string, string> = {}
    try {
      extra = env.APP_ENV_JSON ? JSON.parse(env.APP_ENV_JSON) : {}
    } catch {
      console.error('APP_ENV_JSON is not valid JSON; ignored')
    }
    this.envVars = {
      PORT: '3000',
      HOSTNAME: '0.0.0.0',
      NODE_ENV: 'production',
      NODE_EXTRA_CA_CERTS: INTERCEPT_CA,
      NEXT_PUBLIC_SUPABASE_URL: apiUrl(env),
      NEXT_PUBLIC_SUPABASE_ANON_KEY: env.ANON_KEY,
      SUPABASE_SERVICE_ROLE_KEY: env.SERVICE_ROLE_KEY,
      NEXT_PUBLIC_APP_URL: appUrl(env),
      NEXT_PUBLIC_SELF_HOSTED: 'true',
      NEXT_PUBLIC_BRANDING_APP_NAME: env.BRAND_NAME,
      // Client screens read branding from env: keep the name's casing in running text.
      NEXT_PUBLIC_BRANDING_TEXT_NAME: env.BRAND_NAME,
      CRON_SECRET: env.CRON_SECRET,
      PERSONNUMMER_ENCRYPTION_KEY: env.PERSONNUMMER_ENCRYPTION_KEY,
      SUPABASE_SEND_EMAIL_HOOK_SECRET: env.SEND_EMAIL_HOOK_SECRET,
      ...(env.NONOX_PRODUCTION_BACKEND_HOST ? { NONOX_PRODUCTION_BACKEND_HOST: env.NONOX_PRODUCTION_BACKEND_HOST } : {}),
      ...extra,
    }
  }
}

export class Auth extends VersionedContainer {
  defaultPort = 9999
  interceptHttps = true
  sleepAfter = '30m'
  constructor(ctx: ContainerCtx, env: Env) {
    super(ctx, env)
    this.envVars = {
      GOTRUE_API_HOST: '0.0.0.0',
      // Go reads every PEM in these dirs: the system roots plus the interception CA.
      SSL_CERT_DIR: '/etc/ssl/certs:/etc/cloudflare/certs',
      GOTRUE_API_PORT: '9999',
      API_EXTERNAL_URL: `${apiUrl(env)}/auth/v1`,
      GOTRUE_DB_DRIVER: 'postgres',
      GOTRUE_DB_DATABASE_URL: env.AUTH_DB_URL,
      GOTRUE_SITE_URL: appUrl(env),
      GOTRUE_URI_ALLOW_LIST: `${appUrl(env)}/**`,
      GOTRUE_DISABLE_SIGNUP: env.DISABLE_SIGNUP,
      GOTRUE_JWT_ADMIN_ROLES: 'service_role',
      GOTRUE_JWT_AUD: 'authenticated',
      GOTRUE_JWT_DEFAULT_GROUP_NAME: 'authenticated',
      GOTRUE_JWT_EXP: '3600',
      GOTRUE_JWT_SECRET: env.JWT_SECRET,
      GOTRUE_EXTERNAL_EMAIL_ENABLED: 'true',
      GOTRUE_EXTERNAL_ANONYMOUS_USERS_ENABLED: 'true',
      GOTRUE_MAILER_AUTOCONFIRM: env.AUTH_AUTOCONFIRM === 'true' ? 'true' : 'false',
      GOTRUE_MFA_TOTP_ENROLL_ENABLED: 'true',
      GOTRUE_MFA_TOTP_VERIFY_ENABLED: 'true',
      // Auth emails are rendered and sent by the app (src/app/api/auth/email-hook).
      GOTRUE_HOOK_SEND_EMAIL_ENABLED: 'true',
      GOTRUE_HOOK_SEND_EMAIL_URI: `${appUrl(env)}/api/auth/email-hook`,
      GOTRUE_HOOK_SEND_EMAIL_SECRETS: env.SEND_EMAIL_HOOK_SECRET,
      GOTRUE_MAILER_URLPATHS_INVITE: '/auth/v1/verify',
      GOTRUE_MAILER_URLPATHS_CONFIRMATION: '/auth/v1/verify',
      GOTRUE_MAILER_URLPATHS_RECOVERY: '/auth/v1/verify',
      GOTRUE_MAILER_URLPATHS_EMAIL_CHANGE: '/auth/v1/verify',
      GOTRUE_RATE_LIMIT_EMAIL_SENT: '30',
    }
  }
}

export class Rest extends VersionedContainer {
  defaultPort = 3000
  sleepAfter = '30m'
  constructor(ctx: ContainerCtx, env: Env) {
    super(ctx, env)
    this.envVars = {
      PGRST_DB_URI: env.REST_DB_URL,
      PGRST_DB_SCHEMAS: 'public,storage,graphql_public',
      PGRST_DB_ANON_ROLE: 'anon',
      PGRST_JWT_SECRET: env.JWT_SECRET,
      PGRST_DB_USE_LEGACY_GUCS: 'false',
      PGRST_APP_SETTINGS_JWT_SECRET: env.JWT_SECRET,
      PGRST_APP_SETTINGS_JWT_EXP: '3600',
      // Migration 20260826130000 sets this on the role; PlanetScale needs superuser for that.
      PGRST_DB_PRE_REQUEST: 'public.pre_request_statement_timeout',
      PGRST_DB_POOL: '10',
      PGRST_SERVER_PORT: '3000',
    }
  }
}

export class Storage extends VersionedContainer {
  defaultPort = 5000
  interceptHttps = true
  sleepAfter = '30m'
  constructor(ctx: ContainerCtx, env: Env) {
    super(ctx, env)
    this.envVars = {
      SERVER_PORT: '5000',
      ANON_KEY: env.ANON_KEY,
      SERVICE_KEY: env.SERVICE_ROLE_KEY,
      AUTH_JWT_SECRET: env.JWT_SECRET,
      AUTH_JWT_ALGORITHM: 'HS256',
      DATABASE_URL: env.STORAGE_DB_URL,
      DB_INSTALL_ROLES: 'false',
      POSTGREST_URL: `${apiUrl(env)}/rest/v1`,
      REQUEST_ALLOW_X_FORWARDED_PATH: 'true',
      FILE_SIZE_LIMIT: '52428800',
      STORAGE_BACKEND: 's3',
      GLOBAL_S3_BUCKET: env.R2_BUCKET,
      GLOBAL_S3_ENDPOINT: env.R2_ENDPOINT,
      GLOBAL_S3_PROTOCOL: 'https',
      GLOBAL_S3_FORCE_PATH_STYLE: 'true',
      AWS_ACCESS_KEY_ID: env.R2_ACCESS_KEY_ID,
      AWS_SECRET_ACCESS_KEY: env.R2_SECRET_ACCESS_KEY,
      AWS_DEFAULT_REGION: 'auto',
      REGION: 'auto',
      TENANT_ID: 'stub',
      IS_MULTITENANT: 'false',
      ENABLE_IMAGE_TRANSFORMATION: 'false',
      NODE_EXTRA_CA_CERTS: INTERCEPT_CA,
    }
  }
}

const API_ROUTES: [string, keyof Pick<Env, 'AUTH' | 'REST' | 'STORAGE'>][] = [
  ['/auth/v1', 'AUTH'],
  ['/rest/v1', 'REST'],
  ['/storage/v1', 'STORAGE'],
]

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, PUT, PATCH, DELETE, OPTIONS, HEAD',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, content-profile, accept-profile, prefer, range, x-upsert, x-supabase-api-version, cache-control, x-region, tus-resumable, upload-length, upload-metadata, upload-offset',
  'Access-Control-Expose-Headers': 'content-range, content-location, x-total-count, location, upload-offset, upload-length, tus-resumable',
  'Access-Control-Max-Age': '86400',
}

async function routeApi(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url)
  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS })
  const match = API_ROUTES.find(([prefix]) => url.pathname === prefix || url.pathname.startsWith(prefix + '/'))
  if (!match) return new Response('Not found', { status: 404 })
  const [prefix, binding] = match

  // Like the Supabase gateway: strip the service prefix, and turn a bare apikey into a bearer token.
  const upstream = new URL(url.pathname.slice(prefix.length) || '/', 'http://container')
  upstream.search = url.search
  const headers = new Headers(request.headers)
  const apikey = headers.get('apikey')
  if (!headers.get('authorization') && apikey) headers.set('authorization', `Bearer ${apikey}`)
  headers.set('x-forwarded-proto', 'https')
  headers.set('x-forwarded-host', url.host)
  headers.set('x-forwarded-prefix', prefix)
  if (binding === 'STORAGE') headers.set('x-forwarded-path', url.pathname)

  const container = instance(env[binding] as DurableObjectNamespace<Container<Env>>, env)
  const res = await container.fetch(new Request(upstream, { method: request.method, headers, body: request.body, redirect: 'manual' }))
  if (res.webSocket) return res
  const out = new Response(res.body, res)
  for (const [k, v] of Object.entries(CORS)) if (!out.headers.has(k)) out.headers.set(k, v)
  return out
}

App.outbound = routeOwnHosts
Auth.outbound = routeOwnHosts
Storage.outbound = routeOwnHosts

async function routeApp(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url)
  const headers = new Headers(request.headers)
  headers.set('x-forwarded-proto', 'https')
  headers.set('x-forwarded-host', url.host)
  const upstream = new URL(url.pathname + url.search, 'http://container')
  return instance(env.APP as DurableObjectNamespace<Container<Env>>, env).fetch(new Request(upstream, { method: request.method, headers, body: request.body, redirect: 'manual' }))
}

export default {
  async fetch(request, env): Promise<Response> {
    const host = new URL(request.url).hostname
    try {
      if (host === env.API_HOST) return await routeApi(request, env)
      return await routeApp(request, env)
    } catch (e) {
      console.error('gateway error', host, e)
      return new Response('Service is starting, try again in a few seconds.', { status: 503, headers: { 'Retry-After': '5' } })
    }
  },

  async scheduled(controller, env, ctx) {
    const now = new Date(controller.scheduledTime)
    const due = JOBS.filter((j) => cronMatches(j.schedule, now))
    const app = instance(env.APP as DurableObjectNamespace<Container<Env>>, env)
    for (const job of due) {
      ctx.waitUntil(
        app
          .fetch(new Request(`http://container${job.path}`, { headers: { Authorization: `Bearer ${env.CRON_SECRET}`, 'x-forwarded-proto': 'https', 'x-forwarded-host': env.APP_HOST } }))
          .then((r) => { if (!r.ok) console.error(`cron ${job.path} → ${r.status}`) })
          .catch((e) => console.error(`cron ${job.path} failed`, e)),
      )
    }
  },
} satisfies ExportedHandler<Env>
