import { describe, expect, it } from 'vitest'
import { demoPagesEnabled } from '../demo-pages'

describe('demoPagesEnabled', () => {
  it('answers in development', () => {
    expect(demoPagesEnabled({ NODE_ENV: 'development' })).toBe(true)
  })

  it('is closed on a production build', () => {
    expect(demoPagesEnabled({ NODE_ENV: 'production' })).toBe(false)
  })

  it('opens when the installation asks for it', () => {
    expect(demoPagesEnabled({ NODE_ENV: 'production', SANDBOX_DEMO_PAGES: 'true' })).toBe(true)
    expect(demoPagesEnabled({ NODE_ENV: 'production', SANDBOX_DEMO_PAGES: '1' })).toBe(false)
  })
})
