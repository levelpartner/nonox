// NoNox's hosted production identity.
//
// HOSTED_PRODUCTION_NAMESPACE is the DNS zone the hosted product serves its
// customers from: app.nonox.levelpartner.ai plus one <brand>.nonox.levelpartner.ai host per
// white-label byra. Those hosts may only ever be served by the production
// backend, named by the NONOX_PRODUCTION_BACKEND_HOST env var (the hostname
// of NEXT_PUBLIC_SUPABASE_URL on the hosted production deployment). It is an
// env var rather than a checked-in hostname because this repository is shared
// with self-hosters who run their own stack; only the hosted production
// deployment sets it. A deployment without it can never serve a host in the
// namespace: the guard fails closed.
//
// The guard asserts the backend instead of enumerating the hosts to protect.
// The first version did the opposite: it listed seven approved hostnames and
// compared the backend against the staging project by name. It then failed
// open on 2026-08-26, when a feature-branch preview wired to staging answered
// a customer host under the namespace that nobody had added to the list. An
// allowlist of protected hosts is only as current as the last rollout that
// remembered to update it, and a denylist naming one forbidden backend cannot
// see a third backend at all. Stating which backend is production makes both
// classes of miss unreachable.
const HOSTED_PRODUCTION_NAMESPACE = 'nonox.levelpartner.ai'

// Production hosts outside the namespace above. Such a hostname is not
// derivable from anything the deployment knows about itself, so it has to be
// classified by hand. Hosts inside the namespace are never listed: the
// namespace rule already covers them.
//
// Checked in: only NoNox's own legacy canonical host, which is live
// production today. A customer that brings its own domain
// (docs/WHITELABEL.md step 1) is classified through the
// PRODUCTION_CUSTOM_DOMAIN_HOSTS env var instead (comma-separated hostnames):
// this repository is public and a customer hostname identifies the customer.
// Set it in every hosting environment. Without it no host outside the
// namespace counts as production.
//
// This is an owner-approved production classification, not an auth callback
// registry. Do not derive it from the brands table (the registry auth links
// resolve against, lib/domains/trusted-app-origin.ts), which can also hold
// demo, pilot, or staging-only brands.
const OWN_PRODUCTION_HOSTS_OUTSIDE_NAMESPACE = new Set(['app.nonox.levelpartner.ai'])

// Hosts that are never customer-facing: local or throwaway development
// names. Everything else inside the hosted namespace counts as production
// traffic, so a newly added brand host is protected by default rather than by
// being remembered. A host inside the namespace that is deliberately
// non-production has to be excluded here explicitly, in the same change that
// creates it.
const LOCAL_HOSTNAMES = new Set([
  'localhost',
  '127.0.0.1',
  '0.0.0.0',
  '::1',
  '[::1]',
])
const LOCAL_HOST_SUFFIXES = ['.localhost', '.local', '.test']

function normalizeHostname(hostname: string): string {
  return hostname.trim().toLowerCase().replace(/\.$/, '')
}

function parseBackendHostname(supabaseUrl: string | undefined): string | null {
  if (!supabaseUrl) return null

  try {
    return normalizeHostname(new URL(supabaseUrl).hostname)
  } catch {
    return null
  }
}

function parseCustomDomainHosts(value: string | undefined): string[] {
  if (!value) return []

  return value.split(',').map(normalizeHostname).filter(Boolean)
}

function isLocalHostname(hostname: string): boolean {
  return (
    LOCAL_HOSTNAMES.has(hostname) ||
    LOCAL_HOST_SUFFIXES.some((suffix) => hostname.endsWith(suffix))
  )
}

function isHostedNamespaceHostname(hostname: string): boolean {
  return (
    hostname === HOSTED_PRODUCTION_NAMESPACE ||
    hostname.endsWith(`.${HOSTED_PRODUCTION_NAMESPACE}`)
  )
}

/**
 * What the deployment knows about itself, read from the environment by the
 * caller so each read stays a static property read.
 */
export interface WhiteLabelDeploymentEnv {
  /** Raw PRODUCTION_CUSTOM_DOMAIN_HOSTS value. */
  customDomainHosts?: string
  /** Raw NONOX_PRODUCTION_BACKEND_HOST value. */
  productionBackendHost?: string
}

/**
 * Whether a request host is customer-facing production traffic, and so may be
 * served only by the production backend.
 *
 * Hosts outside the hosted namespace stay out of scope unless they are an
 * approved customer domain: a self-hosted deployment runs its own backend on
 * its own domain, and demanding NoNox's backend there would brick it.
 */
function requiresProductionBackend(
  requestHostname: string,
  deployment: WhiteLabelDeploymentEnv,
): boolean {
  const hostname = normalizeHostname(requestHostname)
  if (isLocalHostname(hostname)) return false

  if (
    isHostedNamespaceHostname(hostname) ||
    OWN_PRODUCTION_HOSTS_OUTSIDE_NAMESPACE.has(hostname)
  ) {
    return true
  }

  return parseCustomDomainHosts(deployment.customDomainHosts).includes(hostname)
}

/**
 * Block NoNox's customer-facing production hosts from any backend that is
 * not the production backend. The backend host is an exact match against
 * NONOX_PRODUCTION_BACKEND_HOST: this is an environment safety boundary, not
 * suffix-based domain authorization.
 *
 * A missing, empty or unparseable backend URL counts as not production, and
 * so does every backend when NONOX_PRODUCTION_BACKEND_HOST is unset. Such a
 * build cannot serve a customer host either way: it would otherwise reach
 * updateSession and throw straight out of the Web Handler on every path.
 *
 * deployment carries the raw env values, passed in by the caller like
 * supabaseUrl so each env read stays a static property read.
 */
export function usesForbiddenWhiteLabelBackend(
  requestHostname: string,
  supabaseUrl: string | undefined,
  deployment: WhiteLabelDeploymentEnv = {},
): boolean {
  if (!requiresProductionBackend(requestHostname, deployment)) {
    return false
  }

  const productionHost = deployment.productionBackendHost
    ? normalizeHostname(deployment.productionBackendHost)
    : ''
  if (!productionHost) return true

  return parseBackendHostname(supabaseUrl) !== productionHost
}
