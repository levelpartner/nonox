import { describe, expect, it } from 'vitest'
import { usesForbiddenWhiteLabelBackend } from '../production-white-label-backend'

const STAGING_URL = 'https://api.staging.example.com'
const THIRD_PROJECT_URL = 'https://api.third.example.com'
const PRODUCTION_URL = 'https://api.nonox.levelpartner.ai'
// What NONOX_PRODUCTION_BACKEND_HOST carries on the hosted deployment.
const PRODUCTION_BACKEND_HOST = 'api.nonox.levelpartner.ai'

function guard(
  hostname: string,
  supabaseUrl: string | undefined,
  customDomainHosts?: string,
): boolean {
  return usesForbiddenWhiteLabelBackend(hostname, supabaseUrl, {
    customDomainHosts,
    productionBackendHost: PRODUCTION_BACKEND_HOST,
  })
}

// Invented hosts only: this repository is public, so no real customer
// hostname belongs in it. app.nonox.levelpartner.ai is NoNox's own legacy canonical
// host, the one checked-in entry the hosted-namespace rule cannot derive.
const APPROVED_PRODUCTION_HOSTS = [
  'app.nonox.levelpartner.ai',
  'brand-a.nonox.levelpartner.ai',
  'brand-b.nonox.levelpartner.ai',
]

// What PRODUCTION_CUSTOM_DOMAIN_HOSTS carries on the hosted deployment.
const CUSTOM_DOMAIN_HOSTS = 'app.brand-g.example, APP.Brand-H.se. ,'

describe('production white-label backend guard', () => {
  it.each(APPROVED_PRODUCTION_HOSTS)(
    'blocks %s when it uses the staging project',
    hostname => {
      expect(guard(hostname, STAGING_URL)).toBe(true)
    },
  )

  it.each(APPROVED_PRODUCTION_HOSTS)(
    'serves %s from the production project',
    hostname => {
      expect(guard(hostname, PRODUCTION_URL)).toBe(
        false,
      )
    },
  )

  // The 2026-08-26 incident: a preview build wired to staging answered
  // a customer host under the namespace that was not on the protected list.
  // Nothing inside the hosted namespace needs listing any more.
  it.each([
    'app.nonox.levelpartner.ai',
    'nonox.levelpartner.ai',
    'brand-e.nonox.levelpartner.ai',
    'notbrand-a.nonox.levelpartner.ai',
    'a-byra-that-does-not-exist-yet.nonox.levelpartner.ai',
  ])('blocks the unlisted hosted host %s on the staging project', hostname => {
    expect(guard(hostname, STAGING_URL)).toBe(true)
  })

  it('blocks a third project it has never heard of', () => {
    expect(
      guard('brand-c.nonox.levelpartner.ai', THIRD_PROJECT_URL),
    ).toBe(true)
  })

  // Fail closed, not open: an env-less build that reaches updateSession throws
  // straight out of the Web Handler and 500s every path instead.
  it.each([
    undefined,
    '',
    'not a URL',
    '__NEXT_PUBLIC_SUPABASE_URL__',
    'https://api.nonox.levelpartner.ai.attacker.test',
  ])('blocks a production host on the unusable backend %s', url => {
    expect(guard('brand-a.nonox.levelpartner.ai', url)).toBe(
      true,
    )
  })

  it('normalizes case and a trailing dot before the exact host checks', () => {
    expect(
      guard(
        'BRAND-A.NONOX.LEVELPARTNER.AI.',
        'https://API.STAGING.EXAMPLE.COM./rest/v1',
      ),
    ).toBe(true)
    expect(
      guard(
        'BRAND-A.NONOX.LEVELPARTNER.AI.',
        'https://API.NONOX.LEVELPARTNER.AI./rest/v1',
      ),
    ).toBe(false)
  })

  it.each([
    'localhost',
    '127.0.0.1',
    '[::1]',
    'app.localhost',
    'nonox.test',
    'brand-a.nonox.levelpartner.ai.attacker.test',
  ])('leaves the local host %s alone', hostname => {
    expect(guard(hostname, STAGING_URL)).toBe(false)
  })

  // A customer that brings its own domain is not derivable from the hosted
  // namespace, so it stays out of scope until it is classified through
  // PRODUCTION_CUSTOM_DOMAIN_HOSTS. Self-hosted deployments depend on exactly
  // that: their own backend on their own domain has to keep working.
  it('does not classify a domain outside the hosted namespace', () => {
    expect(
      guard('demo.partner-brand.example', STAGING_URL),
    ).toBe(false)
    expect(
      guard('demo.partner-brand.example', STAGING_URL, CUSTOM_DOMAIN_HOSTS),
    ).toBe(false)
  })

  it.each(['app.brand-g.example', 'app.brand-h.se', 'APP.brand-g.example.'])(
    'classifies the env-listed custom domain %s as production',
    hostname => {
      expect(
        guard(hostname, STAGING_URL, CUSTOM_DOMAIN_HOSTS),
      ).toBe(true)
      expect(
        guard(hostname, PRODUCTION_URL, CUSTOM_DOMAIN_HOSTS),
      ).toBe(false)
    },
  )

  // Without a usable inventory no custom domain is production: a Docker or
  // Cloudflare install runs its own backend on its own domain. Absent, empty
  // and malformed all count.
  it.each([undefined, '', ' , '])(
    'leaves a custom domain alone when the inventory is %j',
    customDomainHosts => {
      for (const hostname of ['app.brand-g.example', 'demo.partner-brand.example', 'localhost']) {
        expect(
          guard(hostname, STAGING_URL, customDomainHosts),
        ).toBe(false)
      }
    },
  )

  it('does not match an env-listed host by suffix', () => {
    expect(
      guard('evil-app.brand-g.example', STAGING_URL, CUSTOM_DOMAIN_HOSTS),
    ).toBe(false)
  })

  // A deployment that does not declare NONOX_PRODUCTION_BACKEND_HOST is not
  // production, whatever backend it points at: it fails closed on hosted
  // hosts, and self-hosted domains never need the var.
  it.each([undefined, '', '  '])(
    'blocks hosted hosts when the production backend is %j',
    productionBackendHost => {
      expect(
        usesForbiddenWhiteLabelBackend('app.nonox.levelpartner.ai', PRODUCTION_URL, {
          productionBackendHost,
        }),
      ).toBe(true)
      expect(
        usesForbiddenWhiteLabelBackend('nonox.example.se', STAGING_URL, {
          productionBackendHost,
        }),
      ).toBe(false)
    },
  )

  it('normalizes the declared production backend host', () => {
    expect(
      usesForbiddenWhiteLabelBackend('brand-a.nonox.levelpartner.ai', PRODUCTION_URL, {
        productionBackendHost: ' API.NONOX.LEVELPARTNER.AI. ',
      }),
    ).toBe(false)
  })
})
