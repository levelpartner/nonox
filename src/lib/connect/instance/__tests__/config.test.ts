import { describe, it, expect, afterEach, vi } from 'vitest'
import { getConnectorConfig, isConnectorConfigured } from '../config'

afterEach(() => vi.unstubAllEnvs())

describe('getConnectorConfig', () => {
  it('is null without a key (hosted, or a self-host without a subscription)', () => {
    vi.stubEnv('NONOX_HOSTED_KEY', '')
    expect(getConnectorConfig()).toBeNull()
    expect(isConnectorConfigured()).toBe(false)
  })

  it('defaults to the hosted service origin and strips trailing slashes from an override', () => {
    vi.stubEnv('NONOX_HOSTED_KEY', 'nonox_hk_x')
    vi.stubEnv('NONOX_HOSTED_URL', '')
    expect(getConnectorConfig()).toEqual({ key: 'nonox_hk_x', baseUrl: 'https://app.nonox.levelpartner.ai' })
    vi.stubEnv('NONOX_HOSTED_URL', 'https://connect.example.se/')
    expect(getConnectorConfig()?.baseUrl).toBe('https://connect.example.se')
  })

  it('rejects non-https and malformed NONOX_HOSTED_URL (fail closed: the key is never sent in plaintext)', () => {
    vi.stubEnv('NONOX_HOSTED_KEY', 'nonox_hk_x')
    for (const bad of ['http://connect.example.se', 'ftp://connect.example.se', 'not a url', 'connect.example.se']) {
      vi.stubEnv('NONOX_HOSTED_URL', bad)
      expect(getConnectorConfig(), bad).toBeNull()
      expect(isConnectorConfigured(), bad).toBe(false)
    }
  })

  it('strips userinfo, query and fragment from the base URL (status echoes it back)', () => {
    vi.stubEnv('NONOX_HOSTED_KEY', 'nonox_hk_x')
    for (const [dirty, clean] of [
      ['https://user:secret@connect.example.se', 'https://connect.example.se'],
      ['https://connect.example.se?token=secret', 'https://connect.example.se'],
      ['https://connect.example.se/base#fragment', 'https://connect.example.se/base'],
      ['https://user:secret@connect.example.se/base/?token=s#f', 'https://connect.example.se/base'],
    ]) {
      vi.stubEnv('NONOX_HOSTED_URL', dirty)
      expect(getConnectorConfig()?.baseUrl, dirty).toBe(clean)
    }
  })

  it('keeps a clean override byte-identical (no surprise normalization)', () => {
    vi.stubEnv('NONOX_HOSTED_KEY', 'nonox_hk_x')
    vi.stubEnv('NONOX_HOSTED_URL', 'https://connect.example.se/base')
    expect(getConnectorConfig()?.baseUrl).toBe('https://connect.example.se/base')
  })

  it('allows plain http for loopback development hosts only', () => {
    vi.stubEnv('NONOX_HOSTED_KEY', 'nonox_hk_x')
    for (const ok of ['http://localhost:3000', 'http://127.0.0.1:3000']) {
      vi.stubEnv('NONOX_HOSTED_URL', ok)
      expect(getConnectorConfig()?.baseUrl, ok).toBe(ok)
    }
  })
})
