import { describe, it, expect, vi, afterEach } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import { companyHasPaidAccess, pathOpenWithoutSubscription, subscriptionRequired } from '../subscription-gate'

const COMPANY = '11111111-1111-4111-8111-111111111111'

/** A client whose two reads answer the given subscription row and grant rows. */
function client(subscription: { status: string } | null, grants: Array<{ expires_at: string | null }>, fail?: 'sub' | 'grants') {
  const from = vi.fn((table: string) => {
    if (table === 'company_subscriptions') {
      const chain = {
        select: () => chain,
        eq: () => chain,
        maybeSingle: async () => (fail === 'sub' ? { data: null, error: { message: 'down' } } : { data: subscription, error: null }),
      }
      return chain
    }
    const chain = {
      select: () => chain,
      or: vi.fn(() => chain),
      in: async (_col: string, sources: string[]) => {
        expect(sources).not.toContain('trial')
        return fail === 'grants' ? { data: null, error: { message: 'down' } } : { data: grants, error: null }
      },
    }
    return chain
  })
  return { from } as unknown as SupabaseClient
}

describe('subscription gate', () => {
  afterEach(() => vi.unstubAllEnvs())

  it('is off unless NONOX_REQUIRE_SUBSCRIPTION=true', () => {
    expect(subscriptionRequired()).toBe(false)
    vi.stubEnv('NONOX_REQUIRE_SUBSCRIPTION', 'true')
    expect(subscriptionRequired()).toBe(true)
  })

  it('keeps billing, the archive export and account deletion open', () => {
    expect(pathOpenWithoutSubscription('/settings/billing')).toBe(true)
    expect(pathOpenWithoutSubscription('/import')).toBe(true)
    expect(pathOpenWithoutSubscription('/settings/security')).toBe(true)
    expect(pathOpenWithoutSubscription('/bookkeeping')).toBe(false)
    expect(pathOpenWithoutSubscription('/settings/billingx')).toBe(false)
  })

  it('grants access for an active, trialing or past_due subscription', async () => {
    for (const status of ['active', 'trialing', 'past_due']) {
      expect(await companyHasPaidAccess(client({ status }, []), COMPANY)).toBe(true)
    }
  })

  it('refuses a canceled subscription with no paid grant', async () => {
    expect(await companyHasPaidAccess(client({ status: 'canceled' }, []), COMPANY)).toBe(false)
    expect(await companyHasPaidAccess(client(null, []), COMPANY)).toBe(false)
  })

  it('counts a live manual, comp, byrå or stripe grant, never an expired one', async () => {
    const future = new Date(Date.now() + 86_400_000).toISOString()
    const past = new Date(Date.now() - 86_400_000).toISOString()
    expect(await companyHasPaidAccess(client(null, [{ expires_at: future }]), COMPANY)).toBe(true)
    expect(await companyHasPaidAccess(client(null, [{ expires_at: null }]), COMPANY)).toBe(true)
    expect(await companyHasPaidAccess(client(null, [{ expires_at: past }]), COMPANY)).toBe(false)
  })

  it('throws on a failed read instead of guessing', async () => {
    await expect(companyHasPaidAccess(client(null, [], 'sub'), COMPANY)).rejects.toThrow(/company_subscriptions/)
    await expect(companyHasPaidAccess(client(null, [], 'grants'), COMPANY)).rejects.toThrow(/capability_grants/)
  })

  it('refuses a non-UUID company id without reading', async () => {
    const c = client({ status: 'active' }, [])
    expect(await companyHasPaidAccess(c, 'not-a-uuid')).toBe(false)
    expect((c as unknown as { from: ReturnType<typeof vi.fn> }).from).not.toHaveBeenCalled()
  })
})
