import { describe, expect, it } from 'vitest'
import { configDir, mcpUrl, resolveCompany, resolveServer } from '../lib/config.mjs'
import { UsageError } from '../lib/errors.mjs'
import { COMPANY } from './helpers'

describe('resolveServer', () => {
  it('defaults to the hosted app', () => {
    expect(resolveServer(undefined)).toEqual({ origin: 'https://app.nonox.levelpartner.ai', insecure: false })
    expect(resolveServer('  ')).toEqual({ origin: 'https://app.nonox.levelpartner.ai', insecure: false })
  })

  it('accepts the app address with or without a trailing slash', () => {
    expect(resolveServer('https://app.example.se/').origin).toBe('https://app.example.se')
  })

  it('accepts the full MCP URL the nonox-mcp bridge documents', () => {
    const server = resolveServer('https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp')
    expect(server.origin).toBe('https://app.nonox.levelpartner.ai')
  })

  it('refuses a company in the URL instead of silently dropping the pin', () => {
    expect(() =>
      resolveServer(`https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp?company=${COMPANY}`)
    ).toThrow(UsageError)
  })

  it('refuses other paths, schemes and credentials in the URL', () => {
    expect(() => resolveServer('https://app.nonox.levelpartner.ai/settings')).toThrow(UsageError)
    expect(() => resolveServer('ftp://app.nonox.levelpartner.ai')).toThrow(UsageError)
    expect(() => resolveServer('https://user:pass@app.nonox.levelpartner.ai')).toThrow(UsageError)
    expect(() => resolveServer('not a url')).toThrow(UsageError)
  })

  it('flags plain http except on loopback, and keeps a LAN self-host working', () => {
    expect(resolveServer('http://localhost:3000')).toEqual({ origin: 'http://localhost:3000', insecure: false })
    expect(resolveServer('http://127.0.0.1:3000').insecure).toBe(false)
    expect(resolveServer('http://192.168.1.20:3000')).toEqual({ origin: 'http://192.168.1.20:3000', insecure: true })
  })
})

describe('resolveCompany', () => {
  it('passes a UUID through, lower-cased', () => {
    expect(resolveCompany(COMPANY.toUpperCase())).toBe(COMPANY)
  })

  it('treats unset or empty as no pin', () => {
    expect(resolveCompany(undefined)).toBeUndefined()
    expect(resolveCompany(' ')).toBeUndefined()
  })

  it('fails closed on anything that is not a company id', () => {
    expect(() => resolveCompany('Acme AB')).toThrow(UsageError)
    expect(() => resolveCompany('11111111-1111-4111-8111')).toThrow(UsageError)
  })
})

describe('mcpUrl', () => {
  it('builds the endpoint and adds the pin when given', () => {
    expect(mcpUrl('https://app.nonox.levelpartner.ai', undefined)).toBe(
      'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp'
    )
    expect(mcpUrl('https://app.nonox.levelpartner.ai', COMPANY)).toBe(
      `https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp?company=${COMPANY}`
    )
  })
})

describe('configDir', () => {
  it('uses XDG_CONFIG_HOME when it is absolute', () => {
    expect(configDir({ env: { XDG_CONFIG_HOME: '/x/config' }, platform: 'linux', homedir: '/home/a' })).toBe(
      '/x/config/nonox'
    )
    expect(configDir({ env: { XDG_CONFIG_HOME: 'relative' }, platform: 'linux', homedir: '/home/a' })).toBe(
      '/home/a/.config/nonox'
    )
  })

  it('uses ~/.config on macOS too', () => {
    expect(configDir({ env: {}, platform: 'darwin', homedir: '/Users/a' })).toBe('/Users/a/.config/nonox')
  })

  it('uses %APPDATA% on Windows', () => {
    expect(configDir({ env: { APPDATA: 'C:\\Users\\a\\AppData\\Roaming' }, platform: 'win32', homedir: 'C:\\Users\\a' })).toBe(
      'C:\\Users\\a\\AppData\\Roaming\\nonox'
    )
    expect(configDir({ env: {}, platform: 'win32', homedir: 'C:\\Users\\a' })).toBe(
      'C:\\Users\\a\\AppData\\Roaming\\nonox'
    )
  })
})
