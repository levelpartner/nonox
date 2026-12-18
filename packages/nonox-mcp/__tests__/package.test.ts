import { readFileSync } from 'node:fs'
import path from 'node:path'
import { describe, expect, it } from 'vitest'

const packageDir = path.resolve(__dirname, '..')
const packageJson = JSON.parse(
  readFileSync(path.join(packageDir, 'package.json'), 'utf8')
) as {
  name: string
  bin: Record<string, string>
  dependencies?: Record<string, string>
}
const source = readFileSync(path.join(packageDir, 'index.mjs'), 'utf8')

describe('nonox-mcp package', () => {
  it('publishes the NoNox command without runtime dependencies', () => {
    expect(packageJson.name).toBe('nonox-mcp')
    expect(packageJson.bin).toEqual({ 'nonox-mcp': 'index.mjs' })
    expect(packageJson.dependencies).toBeUndefined()
  })

  it('uses NoNox configuration names and preserves the API-key wire prefix', () => {
    expect(source).toContain('NONOX_API_KEY')
    expect(source).toContain('NONOX_URL')
    expect(source).toContain('NONOX_CLIENT')
    expect(source).toContain('X-NoNox-Client')
    expect(source).toContain('nonox_sk_')
    // NONOX_COMPANY pins the connection through the `company` query
    // parameter the server reads (COMPANY_PIN_QUERY_PARAM).
    expect(source).toContain('NONOX_COMPANY')
    expect(source).toContain("searchParams.set('company'")
    // A malformed pin fails closed (exit), never open to the default scope.
    expect(source).toMatch(/NONOX_COMPANY must be a company id[\s\S]*process\.exit\(1\)/)
  })
})
