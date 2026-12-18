import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { unstable_doesMiddlewareMatch } from 'next/experimental/testing/server'
import { NextRequest, NextResponse } from 'next/server'

const updateSessionMock = vi.hoisted(() =>
  vi.fn(async () => new NextResponse(null, { status: 204 })),
)
const loggerErrorMock = vi.hoisted(() => vi.fn())

vi.mock('@/lib/supabase/middleware', () => ({
  updateSession: updateSessionMock,
}))
vi.mock('@/lib/logger', () => ({
  createLogger: () => ({ error: loggerErrorMock }),
}))

import { config, proxy } from '../src/proxy'

const STAGING_URL = 'https://api.staging.example.com'
const PRODUCTION_URL = 'https://api.nonox.levelpartner.ai'
const ANON_KEY = 'anon-key'

// Both vars are stubbed explicitly in every suite below. The unit project has
// no setup file and loads no dotenv, so leaning on a developer's exported
// shell environment is a test that passes locally and fails in CI.
function stubConfiguredEnvironment(supabaseUrl: string): void {
  vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', supabaseUrl)
  vi.stubEnv('NEXT_PUBLIC_SUPABASE_ANON_KEY', ANON_KEY)
  vi.stubEnv('PRODUCTION_CUSTOM_DOMAIN_HOSTS', undefined)
  vi.stubEnv('NONOX_PRODUCTION_BACKEND_HOST', 'api.nonox.levelpartner.ai')
}

describe('supabase environment proxy guard', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    stubConfiguredEnvironment(PRODUCTION_URL)
  })

  afterEach(() => {
    vi.unstubAllEnvs()
  })

  it('returns a non-cacheable empty 503 when the Supabase URL is missing', async () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', undefined)

    const response = await proxy(new NextRequest('https://app.nonox.levelpartner.ai/login'))

    expect(response.status).toBe(503)
    expect(response.headers.get('cache-control')).toBe('no-store')
    expect(await response.text()).toBe('')
    expect(updateSessionMock).not.toHaveBeenCalled()
    expect(loggerErrorMock).toHaveBeenCalledOnce()
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Refused request without Supabase configuration',
      {
        alert: true,
        operation: 'supabase_env_missing',
        requestHostname: 'app.nonox.levelpartner.ai',
        missing: ['NEXT_PUBLIC_SUPABASE_URL'],
      },
    )
  })

  it('returns the same 503 when the anon key is missing', async () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_ANON_KEY', '')

    const response = await proxy(new NextRequest('https://app.nonox.levelpartner.ai/robots.txt'))

    expect(response.status).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Refused request without Supabase configuration',
      expect.objectContaining({ missing: ['NEXT_PUBLIC_SUPABASE_ANON_KEY'] }),
    )
  })

  it('treats an unsubstituted Docker sentinel as unconfigured', async () => {
    stubConfiguredEnvironment('__NEXT_PUBLIC_SUPABASE_URL__')
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_ANON_KEY', '__NEXT_PUBLIC_SUPABASE_ANON_KEY__')

    expect(
      (await proxy(new NextRequest('https://app.nonox.levelpartner.ai/login'))).status,
    ).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Refused request without Supabase configuration',
      expect.objectContaining({
        missing: ['NEXT_PUBLIC_SUPABASE_URL', 'NEXT_PUBLIC_SUPABASE_ANON_KEY'],
      }),
    )
  })

  it('runs before the white-label guard on a customer host', async () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', undefined)
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_ANON_KEY', undefined)

    expect(
      (await proxy(new NextRequest('https://brand-c.nonox.levelpartner.ai/login'))).status,
    ).toBe(503)
    expect(loggerErrorMock).toHaveBeenCalledOnce()
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Refused request without Supabase configuration',
      expect.objectContaining({ operation: 'supabase_env_missing' }),
    )
  })

  it('delegates to session handling once the environment is configured', async () => {
    const request = new NextRequest('https://app.nonox.levelpartner.ai/login')

    expect((await proxy(request)).status).toBe(204)
    expect(loggerErrorMock).not.toHaveBeenCalled()
    expect(updateSessionMock).toHaveBeenCalledOnce()
    expect(updateSessionMock).toHaveBeenCalledWith(request)
  })
})

describe('production white-label proxy guard', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    stubConfiguredEnvironment(STAGING_URL)
  })

  afterEach(() => {
    vi.unstubAllEnvs()
  })

  it.each(['/login', '/auth/callback', '/api/health'])(
    'covers the application request path %s',
    pathname => {
      expect(
        unstable_doesMiddlewareMatch({
          config,
          nextConfig: {},
          url: `https://brand-a.nonox.levelpartner.ai${pathname}`,
        }),
      ).toBe(true)
    },
  )

  it('returns a non-cacheable empty 503 before session handling', async () => {
    const response = await proxy(
      new NextRequest('https://brand-a.nonox.levelpartner.ai/login'),
    )

    expect(response.status).toBe(503)
    expect(response.headers.get('cache-control')).toBe('no-store')
    expect(await response.text()).toBe('')
    expect(updateSessionMock).not.toHaveBeenCalled()
    expect(loggerErrorMock).toHaveBeenCalledOnce()
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Blocked production white-label host from a non-production backend',
      {
        alert: true,
        operation: 'white_label_backend_guard',
        requestHostname: 'brand-a.nonox.levelpartner.ai',
        backendClassification: 'non_production',
      },
    )
  })

  // The message says non-production rather than staging because the guard
  // asserts the production project: a project it has never heard of fails the
  // same way, and an alert rule keys on `operation`, which does not move.
  it('logs the same guard event for a project it has never heard of', async () => {
    stubConfiguredEnvironment('https://api.third.example.com')

    const response = await proxy(
      new NextRequest('https://brand-c.nonox.levelpartner.ai/login'),
    )

    expect(response.status).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Blocked production white-label host from a non-production backend',
      {
        alert: true,
        operation: 'white_label_backend_guard',
        requestHostname: 'brand-c.nonox.levelpartner.ai',
        backendClassification: 'non_production',
      },
    )
  })

  // The 2026-08-26 incident. This host was served by a branch preview wired to
  // staging and was missing from the protected-host list, so the guard used to
  // let it through.
  it('blocks a hosted brand nobody remembered to classify', async () => {
    const response = await proxy(
      new NextRequest('https://brand-e.nonox.levelpartner.ai/login'),
    )

    expect(response.status).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
  })

  // Deliberate reversal of the earlier assertion that the canonical app host
  // passes on the staging project. app.nonox.levelpartner.ai is the production host: if
  // the build serving it is wired to another project, it fails closed too.
  it('blocks the canonical app host on the same backend', async () => {
    const response = await proxy(new NextRequest('https://app.nonox.levelpartner.ai/login'))

    expect(response.status).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
  })

  it('does not treat an unclassified custom domain as production', async () => {
    const request = new NextRequest('https://demo.partner-brand.example/login')

    expect((await proxy(request)).status).toBe(204)
    expect(updateSessionMock).toHaveBeenCalledOnce()
  })

  it('blocks an env-listed custom domain', async () => {
    vi.stubEnv('PRODUCTION_CUSTOM_DOMAIN_HOSTS', 'app.brand-g.example')

    const response = await proxy(new NextRequest('https://app.brand-g.example/login'))

    expect(response.status).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
  })

  it.each([
    'http://localhost:3000/login',
  ])('leaves the local request %s alone', async url => {
    expect((await proxy(new NextRequest(url))).status).toBe(204)
    expect(updateSessionMock).toHaveBeenCalledOnce()
    expect(loggerErrorMock).not.toHaveBeenCalled()
  })

  it('allows the production host once it is on the production backend', async () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', PRODUCTION_URL)
    const request = new NextRequest('https://brand-a.nonox.levelpartner.ai/login')

    expect((await proxy(request)).status).toBe(204)
    expect(updateSessionMock).toHaveBeenCalledOnce()
  })

  it('blocks the production host when the deployment declares no production backend', async () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', PRODUCTION_URL)
    vi.stubEnv('NONOX_PRODUCTION_BACKEND_HOST', undefined)

    expect(
      (await proxy(new NextRequest('https://app.nonox.levelpartner.ai/login'))).status,
    ).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
  })

  // Behind the Cloudflare Worker the request URL is the container's own
  // origin; only x-forwarded-host carries the host the browser asked for.
  it('judges the forwarded host, not the container origin', async () => {
    const behindWorker = new NextRequest('http://0.0.0.0:3000/login', {
      headers: { 'x-forwarded-host': 'brand-a.nonox.levelpartner.ai' },
    })
    expect((await proxy(behindWorker)).status).toBe(503)
    expect(loggerErrorMock).toHaveBeenCalledWith(
      'Blocked production white-label host from a non-production backend',
      expect.objectContaining({ requestHostname: 'brand-a.nonox.levelpartner.ai' }),
    )

    const selfHosted = new NextRequest('http://0.0.0.0:3000/login', {
      headers: { 'x-forwarded-host': 'nonox.example.se:443' },
    })
    expect((await proxy(selfHosted)).status).toBe(204)
    expect(updateSessionMock).toHaveBeenCalledTimes(1)
  })

  it('falls back to the request URL host without a usable forwarded host', async () => {
    const productionHost = new NextRequest(
      'https://brand-a.nonox.levelpartner.ai/login',
      { headers: { 'x-forwarded-host': 'bad host/' } },
    )
    expect((await proxy(productionHost)).status).toBe(503)
    expect(updateSessionMock).not.toHaveBeenCalled()
  })
})
