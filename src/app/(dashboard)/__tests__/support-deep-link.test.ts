/**
 * crm#1393: the "we have answered, log in" mail links to /?support=1, which
 * SupportDialogHost turns into the open support dialog. The host was mounted
 * only in the no-company shell, so for everyone with a company the link
 * opened nothing and the answer looked gone. Components are not rendered in
 * this suite (vitest runs in `node`), so the wiring is pinned on the source.
 */
import { describe, it, expect } from 'vitest'
import fs from 'node:fs'
import path from 'node:path'

const layout = fs.readFileSync(path.resolve(__dirname, '../layout.tsx'), 'utf8')

/** Each `return (` of the layout component is one shell the app can render. */
function shells(source: string): string[] {
  const body = source.slice(source.indexOf('export default async function DashboardLayout'))
  return body.split(/\n\s*return \(\n/).slice(1)
}

describe('the ?support=1 deep link', () => {
  it('is mounted in every dashboard shell, the company one included', () => {
    const all = shells(layout)
    expect(all.length).toBeGreaterThanOrEqual(3)
    for (const shell of all) expect(shell).toContain('<SupportDialogHost />')
  })

  it('the company shell (the one with the trial dialog) mounts it', () => {
    const company = shells(layout).find((s) => s.includes('<TrialExpiredDialog'))
    expect(company).toBeDefined()
    expect(company).toContain('<SupportDialogHost />')
  })
})
