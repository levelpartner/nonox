import type { SupabaseClient } from '@supabase/supabase-js'
import { flagEnabled } from '@/lib/env/public-flags'
import { statusGrantsAccess } from '@/lib/stripe/paid-grants'
import { ACCOUNT_DELETION_PATH } from '@/lib/company/no-company-routes'
import { isUuid } from '@/lib/invariants/uuid'

/**
 * The paywall: with NONOX_REQUIRE_SUBSCRIPTION=true a company may use the app
 * only while it pays (its own Stripe subscription, its byrå's, or a grant the
 * operator gave by hand). A trial does not count: payment is needed from day
 * one. Independent of NEXT_PUBLIC_SELF_HOSTED, so an instance that runs every
 * feature locally can still charge for access. Off by default: a self-host
 * never sees it.
 */
export function subscriptionRequired(): boolean {
  return flagEnabled(process.env.NONOX_REQUIRE_SUBSCRIPTION)
}

/**
 * Dashboard paths a company without access may still open: the billing page
 * itself, the archive export (taking the books out is always possible, BFL and
 * the Data Act alike) and account deletion.
 */
const OPEN_PATH_PREFIXES = ['/settings/billing', '/import', ACCOUNT_DELETION_PATH]

export function pathOpenWithoutSubscription(pathname: string): boolean {
  return OPEN_PATH_PREFIXES.some((p) => pathname === p || pathname.startsWith(`${p}/`))
}

/** Grant sources that mean someone pays or the operator chose to give access; never 'trial'. */
const PAID_SOURCES = ['stripe', 'byra', 'manual', 'comp']

/**
 * Whether the company has paid access now. A failed read throws, so a database
 * hiccup shows an error instead of locking a paying customer out or letting a
 * non-payer in.
 */
export async function companyHasPaidAccess(
  supabase: SupabaseClient,
  companyId: string,
  teamId: string | null = null,
): Promise<boolean> {
  // Fail closed: never interpolate a non-UUID into the filter.
  if (!isUuid(companyId)) return false
  const scope = teamId && isUuid(teamId) ? `company_id.eq.${companyId},team_id.eq.${teamId}` : `company_id.eq.${companyId}`
  const [subscription, grants] = await Promise.all([
    supabase.from('company_subscriptions').select('status').eq('company_id', companyId).maybeSingle(),
    supabase.from('capability_grants').select('expires_at').or(scope).in('source', PAID_SOURCES),
  ])
  if (subscription.error) throw new Error(`company_subscriptions read failed: ${subscription.error.message}`)
  if (grants.error) throw new Error(`capability_grants read failed: ${grants.error.message}`)
  if (statusGrantsAccess((subscription.data as { status: string | null } | null)?.status)) return true
  const now = Date.now()
  return ((grants.data ?? []) as Array<{ expires_at: string | null }>).some(
    (g) => g.expires_at === null || new Date(g.expires_at).getTime() > now,
  )
}
