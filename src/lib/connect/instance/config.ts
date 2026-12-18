import { DEFAULT_CONNECT_BASE_URL } from '../contract'
import { createLogger } from '@/lib/logger'

const log = createLogger('connect/config')

/**
 * Instance-side hosted-service configuration (a self-hosted deployment).
 *
 *   NONOX_HOSTED_KEY   the `nonox_hk_...` key issued for this instance
 *   NONOX_HOSTED_URL     the hosted service, default https://app.nonox.levelpartner.ai
 *
 * Unset on hosted and on a self-host without a subscription: then the
 * hosted-service sync is a no-op and the hosted-service capabilities stay gated.
 *
 * NONOX_HOSTED_URL must be https: the hourly sync sends the long-lived
 * API key as a Bearer header to this origin, so an http:// typo would
 * ship the credential in plaintext. Plain http is allowed only for loopback
 * hosts (local development against a dev server). An invalid or non-https
 * URL disables the hosted service entirely (fail closed, nothing is sent).
 *
 * The returned baseUrl is rebuilt as origin + path: userinfo, query and
 * fragment are stripped. They have no meaning in a base URL that gets paths
 * appended to it, and /api/connector/status echoes baseUrl back to the
 * operator, so anything secret-shaped pasted into the URL must not survive.
 */
export interface ConnectorConfig {
  key: string
  baseUrl: string
}

const LOOPBACK_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]'])

export function getConnectorConfig(): ConnectorConfig | null {
  const key = process.env.NONOX_HOSTED_KEY?.trim()
  if (!key) return null
  const raw = (process.env.NONOX_HOSTED_URL?.trim() || DEFAULT_CONNECT_BASE_URL).replace(/\/+$/, '')
  let url: URL
  try {
    url = new URL(raw)
  } catch {
    log.warn('NONOX_HOSTED_URL is not a valid URL; hosted-service connection disabled', { value: raw })
    return null
  }
  const loopback = LOOPBACK_HOSTS.has(url.hostname) || LOOPBACK_HOSTS.has(`[${url.hostname}]`)
  if (url.protocol !== 'https:' && !(url.protocol === 'http:' && loopback)) {
    log.warn('NONOX_HOSTED_URL must be https (http only for loopback); hosted-service connection disabled', {
      protocol: url.protocol,
      host: url.hostname,
    })
    return null
  }
  const baseUrl = `${url.origin}${url.pathname.replace(/\/+$/, '')}`
  if (baseUrl !== raw) {
    // Log only the surviving value: the dropped parts are exactly what an
    // operator might have pasted a credential into.
    log.warn('NONOX_HOSTED_URL normalized to origin + path (userinfo/query/fragment stripped)', {
      baseUrl,
    })
  }
  return { key, baseUrl }
}

export function isConnectorConfigured(): boolean {
  return getConnectorConfig() !== null
}
