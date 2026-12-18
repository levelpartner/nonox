import { afterEach, describe, expect, it, vi } from 'vitest'

const resolveBrandResultByHostMock = vi.hoisted(() => vi.fn())
vi.mock('@/lib/branding/resolve', () => ({
  resolveBrandResultByHost: (...args: unknown[]) => resolveBrandResultByHostMock(...args),
}))

import { GET } from '../route'

// RFC 9728 path-based discovery: Claude.ai's connector setup fetches
// /.well-known/oauth-protected-resource/<mcp path> before any 401 and treats
// a 404 as "Authorization failed" (seen 2026-08-26).

function call(url: string, path: string[]) {
  return GET(new Request(url, { headers: { host: new URL(url).host } }), {
    params: Promise.resolve({ path }),
  })
}

describe('path-based MCP protected-resource discovery', () => {
  afterEach(() => {
    vi.unstubAllEnvs()
  })

  it('serves a registered byrå domain its own resource, the first document Claude.ai reads', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    resolveBrandResultByHostMock.mockResolvedValue({
      brand: { domain: 'byra.example.se' },
      lookupFailed: false,
    })
    const response = await call(
      'https://byra.example.se/.well-known/oauth-protected-resource/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox',
      ['api', 'extensions', 'ext', 'mcp-server', 'mcp']
    )
    expect(response.status).toBe(200)
    const body = await response.json()
    expect(body.resource).toBe(
      'https://byra.example.se/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox'
    )
    expect(body.authorization_servers).toEqual(['https://byra.example.se'])
  })

  it('serves the MCP endpoint metadata at the RFC 9728 path-based location', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    const response = await call(
      'https://app.nonox.levelpartner.ai/.well-known/oauth-protected-resource/api/extensions/ext/mcp-server/mcp',
      ['api', 'extensions', 'ext', 'mcp-server', 'mcp']
    )
    expect(response.status).toBe(200)
    const body = await response.json()
    expect(body.resource).toBe('https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp')
    expect(body.authorization_servers).toEqual(['https://app.nonox.levelpartner.ai'])
    expect(body.scopes_supported).toEqual(['mcp'])
  })

  it('reflects the nonox namespace exactly like the root document', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    const response = await call(
      'https://app.nonox.levelpartner.ai/.well-known/oauth-protected-resource/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox',
      ['api', 'extensions', 'ext', 'mcp-server', 'mcp']
    )
    const body = await response.json()
    expect(body.resource).toBe(
      'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox'
    )
  })

  it('never echoes an arbitrary namespace value', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    const response = await call(
      'https://app.nonox.levelpartner.ai/.well-known/oauth-protected-resource/api/extensions/ext/mcp-server/mcp?tool_namespace=evil%22',
      ['api', 'extensions', 'ext', 'mcp-server', 'mcp']
    )
    const body = await response.json()
    expect(body.resource).toBe('https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp')
  })

  it('answers 404 for any other path so no phantom resource is advertised', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    const response = await call(
      'https://app.nonox.levelpartner.ai/.well-known/oauth-protected-resource/api/v1/companies',
      ['api', 'v1', 'companies']
    )
    expect(response.status).toBe(404)
  })
})
