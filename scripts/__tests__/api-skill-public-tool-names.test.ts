import { readdirSync, readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import { ALL_OPERATIONS } from '@/lib/operations/registry'
import { tools } from '@/extensions/general/mcp-server/server'

const SKILL_DIR = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'skills', 'nonox-api')

/** Starts like a tool name but is the API key prefix a caller holds, and example keys. */
const KEY_PREFIX = 'nonox_sk_'

function markdownFiles(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory() ? markdownFiles(join(dir, entry.name)) : entry.name.endsWith('.md') ? [join(dir, entry.name)] : [],
  )
}

describe('the published nonox-api skill', () => {
  const texts = markdownFiles(SKILL_DIR).map((file) => ({ file, text: readFileSync(file, 'utf8') }))

  it('names only MCP tools that exist', () => {
    expect(texts.length).toBeGreaterThan(5)
    const known = new Set([
      ...tools.map((tool) => tool.name),
      ...ALL_OPERATIONS.flatMap((op) => (op.mcp ? [op.mcp.name] : [])),
    ])
    const unknown = texts.flatMap(({ file, text }) =>
      [...text.matchAll(/\bnonox_[A-Za-z0-9_]+/g)].map((match) => match[0]).filter((token) => !token.startsWith(KEY_PREFIX) && !known.has(token)).map((token) => `${file.slice(SKILL_DIR.length + 1)}: ${token}`),
    )
    expect(unknown).toEqual([])
  })

  it('still shows the API key prefix as it is on the wire', () => {
    expect(texts.some(({ text }) => text.includes(KEY_PREFIX))).toBe(true)
  })
})
