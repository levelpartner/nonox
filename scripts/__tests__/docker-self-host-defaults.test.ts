import { readFileSync } from 'node:fs'
import path from 'node:path'
import { describe, expect, it } from 'vitest'
import { PACKS_DIR } from '../../src/lib/packs/load'

/**
 * A default that only broke inside the container: the booking-template packs
 * (packs/*.yaml) are read off disk at runtime, relative to process.cwd()
 * (/app in the image). The runner stage copied only the standalone server, so
 * the nightly booking-template sync refused with "no packs found" and the MCP
 * booking-packs resource was empty.
 */
const ROOT = process.cwd()
const read = (file: string) => readFileSync(path.join(ROOT, file), 'utf8')

describe('docker/Dockerfile: runtime files the app reads off disk', () => {
  const dockerfile = read('docker/Dockerfile')
  const runner = dockerfile.slice(dockerfile.search(/^FROM\s+\S+\s+AS\s+runner\s*$/m))

  it('has a runner stage working in /app', () => {
    expect(runner.length).toBeGreaterThan(0)
    expect(runner).toMatch(/^WORKDIR\s+\/app\s*$/m)
  })

  it(`copies ${PACKS_DIR}/ next to server.js, where the loader looks for it`, () => {
    const copy = new RegExp(
      `^COPY\\s+(?:--\\S+\\s+)*(?:/app/)?${PACKS_DIR}/?\\s+(?:\\./|/app/)${PACKS_DIR}/?\\s*$`,
      'm',
    )
    expect(runner).toMatch(copy)
  })

  it(`does not drop ${PACKS_DIR}/ from the build context`, () => {
    const ignored = read('.dockerignore')
      .split('\n')
      .map((line) => line.trim())
      .filter((line) => line && !line.startsWith('#'))
    const dropsPacks = ignored.filter((line) =>
      [PACKS_DIR, `${PACKS_DIR}/`, `/${PACKS_DIR}`, `/${PACKS_DIR}/`, '*.yaml', '**/*.yaml'].includes(line),
    )
    expect(dropsPacks).toEqual([])
  })
})
