import { afterEach, describe, expect, it, vi } from 'vitest'

const resolveBrandResultByHostMock = vi.hoisted(() => vi.fn())
vi.mock('@/lib/branding/resolve', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/branding/resolve')>()),
  resolveBrandResultByHost: (...args: unknown[]) => resolveBrandResultByHostMock(...args),
}))

import { mcpServerExtension } from '../index'

// Endpoint-appended RFC 9728 discovery: Claude.ai's connector setup tries
// <server url>/.well-known/oauth-protected-resource before any 401 and turns
// a 404 into "Authorization failed" (seen 2026-08-26).

function findRoute(method: string, path: string) {
  const route = mcpServerExtension.apiRoutes?.find((r) => r.method === method && r.path === path)
  if (!route) throw new Error(`route ${method} ${path} not declared`)
  return route
}

describe('GET /mcp/.well-known/oauth-protected-resource (dispatcher route)', () => {
  afterEach(() => {
    vi.unstubAllEnvs()
  })

  it('is declared unauthenticated and answers the same document as the root location', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    const route = findRoute('GET', '/mcp/.well-known/oauth-protected-resource')
    expect(route.skipAuth).toBe(true)
    const response = await route.handler(
      new Request(
        'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp/.well-known/oauth-protected-resource',
        { headers: { host: 'app.nonox.levelpartner.ai' } }
      ),
      undefined as never
    )
    expect(response.status).toBe(200)
    const body = await response.json()
    expect(body.resource).toBe(
      'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp'
    )
    expect(body.authorization_servers).toEqual(['https://app.nonox.levelpartner.ai'])
  })

  it('answers on a registered byrå domain with that domain as resource and server', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    resolveBrandResultByHostMock.mockResolvedValue({
      brand: { domain: 'byra.example.se' },
      lookupFailed: false,
    })
    const route = findRoute('GET', '/mcp/.well-known/oauth-protected-resource')
    const response = await route.handler(
      new Request(
        'https://byra.example.se/api/extensions/ext/mcp-server/mcp/.well-known/oauth-protected-resource',
        { headers: { host: 'byra.example.se' } }
      ),
      undefined as never
    )
    expect(response.status).toBe(200)
    const body = await response.json()
    expect(body.resource).toBe(
      'https://byra.example.se/api/extensions/ext/mcp-server/mcp'
    )
    expect(body.authorization_servers).toEqual(['https://byra.example.se'])
  })

  it('still refuses a foreign browser origin (DNS-rebinding defense)', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    const route = findRoute('GET', '/mcp/.well-known/oauth-protected-resource')
    const response = await route.handler(
      new Request(
        'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp/.well-known/oauth-protected-resource',
        { headers: { host: 'app.nonox.levelpartner.ai', origin: 'https://evil.example' } }
      ),
      undefined as never
    )
    expect(response.status).toBe(403)
  })
})
