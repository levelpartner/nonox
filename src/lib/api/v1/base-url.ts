import { resolveTrustedAppOrigin } from '@/lib/domains/trusted-app-origin'
import { createLogger } from '@/lib/logger'

const log = createLogger('discovery-base-url')

/**
 * Canonical base URL for v1 surfaces.
 *
 * Use this, NOT `new URL(request.url).host`, when assembling URLs that go
 * into discovery files, OpenAPI specs, or any response a 3rd-party agent
 * caches. The inbound `Host` header is attacker-controlled at the edge; a
 * spoofed value would otherwise poison agent discovery and redirect them
 * to attacker-controlled endpoints.
 *
 * Honours `NEXT_PUBLIC_APP_URL` (the same env var the rest of the codebase
 * uses for absolute links). Falls back to `https://localhost:3000` for
 * local development when the env var is unset: this is a deliberate
 * fail-closed default that any production deploy will override.
 */

export function getCanonicalBaseUrl(): string {
  const fromEnv = process.env.NEXT_PUBLIC_APP_URL?.trim()
  if (fromEnv) return fromEnv.replace(/\/$/, '')
  return 'http://localhost:3000'
}

/**
 * The base URL that the discovery documents, the MCP 401 challenge and the
 * RFC 9207 `iss` parameter name for this request: the host the client used,
 * when this deployment serves it.
 *
 * White-label byrå domains are served by the same deployment, and Settings
 * > API och MCP hands their users a hosted-service URL on that domain. Their
 * registry is the brands table, read through resolveTrustedAppOrigin: the
 * same check that decides which host an auth link may point at. Without it
 * every brand domain advertised the canonical host, and MCP clients refuse
 * a resource or issuer that does not match the URL they were given (RFC
 * 9728 §3.3, RFC 8414 §3.3), so sign-in could not complete there.
 *
 * A brands lookup that fails, or throws, answers canonical: the answer an
 * unknown host gets anyway. Discovery only names a host and nothing travels
 * in it, and a 5xx in the middle of a connector setup fails the sign-in the
 * same way. A failed lookup is not cached, so the next attempt retries.
 */
export async function resolveDiscoveryBaseUrl(request: Request): Promise<string> {
  const canonical = getCanonicalBaseUrl()
  const host = request.headers.get('host')?.trim().toLowerCase()
  if (!host) return canonical

  let canonicalHost: string | null = null
  try {
    canonicalHost = new URL(canonical).host.toLowerCase()
  } catch {
    canonicalHost = null
  }

  if (host === canonicalHost) return canonical
  // Exact hostname match: a prefix check would reflect spoofed hosts like
  // localhost.evil.example into the discovery documents.
  const hostname = host.replace(/:\d+$/, '')
  if (hostname === 'localhost' || hostname === '127.0.0.1') {
    return `http://${host}`
  }
  try {
    return await resolveTrustedAppOrigin(host, { onLookupFailure: 'canonical' })
  } catch (err) {
    log.warn('brand lookup threw; discovery falls back to the canonical host', {
      host,
      error: err instanceof Error ? err.message : String(err),
    })
    return canonical
  }
}
