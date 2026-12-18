import { afterEach, describe, expect, it, vi } from 'vitest'

const resolveBrandResultByHostMock = vi.hoisted(() => vi.fn())
vi.mock('@/lib/branding/resolve', () => ({
  resolveBrandResultByHost: (...args: unknown[]) => resolveBrandResultByHostMock(...args),
}))

import { GET } from '../route'

describe('MCP protected-resource discovery', () => {
  afterEach(() => {
    vi.unstubAllEnvs()
  })

  it('advertises the resource on the registered byrå domain the client called', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')
    resolveBrandResultByHostMock.mockResolvedValue({
      brand: { domain: 'byra.example.se' },
      lookupFailed: false,
    })

    const response = await GET(
      new Request(
        'https://byra.example.se/.well-known/oauth-protected-resource?tool_namespace=nonox',
        { headers: { host: 'byra.example.se' } }
      )
    )
    const body = await response.json()

    expect(body.resource).toBe(
      'https://byra.example.se/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox'
    )
    expect(body.authorization_servers).toEqual(['https://byra.example.se'])
  })

  it('names the MCP resource and the authorization server on the request host', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')

    const response = await GET(
      new Request('https://app.nonox.levelpartner.ai/.well-known/oauth-protected-resource', {
        headers: { host: 'app.nonox.levelpartner.ai' },
      })
    )
    const body = await response.json()

    expect(body.resource).toBe(
      'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp'
    )
    expect(body.authorization_servers).toEqual(['https://app.nonox.levelpartner.ai'])
  })

  it('advertises the exact NoNox namespace resource when requested', async () => {
    vi.stubEnv('NEXT_PUBLIC_APP_URL', 'https://app.nonox.levelpartner.ai')

    const response = await GET(
      new Request(
        'https://app.nonox.levelpartner.ai/.well-known/oauth-protected-resource?tool_namespace=nonox',
        { headers: { host: 'app.nonox.levelpartner.ai' } }
      )
    )
    const body = await response.json()

    expect(body.resource).toBe(
      'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox'
    )
    expect(body.authorization_servers).toEqual(['https://app.nonox.levelpartner.ai'])
  })
})
