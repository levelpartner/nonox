import { describe, expect, it } from 'vitest'
import { tools } from '../server'

describe('MCP tool names', () => {
  it('every tool has one valid, unique nonox_ name', () => {
    const names = tools.map((tool) => tool.name)
    expect(new Set(names).size).toBe(names.length)
    for (const name of names) {
      expect(name).toMatch(/^[A-Za-z0-9_.\-/]{1,64}$/)
      expect(name).toMatch(/^nonox_/)
    }
  })
})
