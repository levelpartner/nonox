import { describe, it, expect, vi, beforeEach } from 'vitest'
import { createQueuedMockSupabase } from '@/tests/helpers'
import type { SupabaseClient } from '@supabase/supabase-js'

const { listMock, sendMock } = vi.hoisted(() => ({ listMock: vi.fn(), sendMock: vi.fn() }))
vi.mock('resend', () => ({
  Resend: class {
    constructor(public key: string) {}
    domains = { list: listMock }
    emails = { send: sendMock }
  },
}))
vi.mock('@/lib/logger', () => ({
  createLogger: () => ({ info: vi.fn(), warn: vi.fn(), error: vi.fn(), debug: vi.fn() }),
}))

vi.mock('@/lib/auth/api-keys', () => ({ createServiceClientNoCookies: () => ({}) }))

import {
  openCompanyResendKey,
  removeCompanyResendKey,
  saveCompanyResendKey,
  sealCompanyResendKey,
} from '@/extensions/general/email/lib/company-resend'
import { withoutCompanySender } from '@/extensions/general/email/lib/company-sender-service'

beforeEach(() => {
  vi.clearAllMocks()
  process.env.PERSONNUMMER_ENCRYPTION_KEY = 'test-key-material'
})

describe('sealed company Resend key', () => {
  it('opens for the same company only', () => {
    const sealed = sealCompanyResendKey('company-1', 're_secret_123')
    expect(sealed).not.toContain('re_secret_123')
    expect(openCompanyResendKey('company-1', sealed)).toBe('re_secret_123')
    expect(() => openCompanyResendKey('company-2', sealed)).toThrow()
  })
})

describe('saveCompanyResendKey', () => {
  const writer = () => createQueuedMockSupabase()

  it('refuses a value that is not a Resend key without calling Resend', async () => {
    const { supabase } = writer()
    const result = await saveCompanyResendKey(supabase as unknown as SupabaseClient, 'company-1', 'sk_live_x')
    expect(result.ok).toBe(false)
    expect(listMock).not.toHaveBeenCalled()
  })

  it('explains a sending-only key', async () => {
    listMock.mockResolvedValue({ data: null, error: { name: 'restricted_api_key', message: 'restricted' } })
    const { supabase } = writer()
    const result = await saveCompanyResendKey(supabase as unknown as SupabaseClient, 'company-1', 're_123456789abc')
    expect(result).toMatchObject({ ok: false, status: 400 })
    if (!result.ok) expect(result.error).toMatch(/Full access/)
  })

  it('stores the key sealed with a four-character hint', async () => {
    listMock.mockResolvedValue({ data: { data: [] }, error: null })
    const { supabase, enqueue } = writer()
    enqueue({ data: { key_hint: 'abcd', updated_at: 'now' }, error: null })
    const result = await saveCompanyResendKey(supabase as unknown as SupabaseClient, 'company-1', 're_123456789abcd')
    expect(result).toEqual({ ok: true, data: { key_hint: 'abcd', updated_at: 'now' } })
  })
})

describe('removeCompanyResendKey', () => {
  it('refuses while the company has a sending domain', async () => {
    const { supabase, enqueue } = createQueuedMockSupabase()
    enqueue({ data: null, error: null, count: 1 })
    const result = await removeCompanyResendKey(supabase as unknown as SupabaseClient, 'company-1')
    expect(result).toMatchObject({ ok: false, status: 409 })
  })
})

describe('withoutCompanySender', () => {
  it('keeps the company name on the platform address with its own idempotency key', () => {
    const options = withoutCompanySender({
      to: 'kund@example.se',
      subject: 'Faktura',
      html: '<p>x</p>',
      from: { name: 'Hans Bolag AB', address: 'faktura@hansbolag.example', companyId: 'company-1' },
      idempotencyKey: 'inv-1',
    })
    expect(options.from).toBeUndefined()
    expect(options.fromName).toBe('Hans Bolag AB')
    expect(options.idempotencyKey).toBe('inv-1:platform-sender')
  })
})
