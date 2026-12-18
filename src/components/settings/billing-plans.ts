import type { BillingPlan } from '@/lib/stripe/client'

export type PlanPrice = { exVat: number; perMonthEquivalent: number }

/** The price card for a plan billed at `exVat` (BILLING_CURRENCY, no VAT added) per interval. */
export function planPrice(plan: BillingPlan, exVat: number): PlanPrice {
  return {
    exVat,
    perMonthEquivalent: plan === 'yearly' ? Math.floor(exVat / 12) : exVat,
  }
}

/**
 * List prices in EUR (BILLING_CURRENCY), mirroring the Stripe Prices behind
 * STRIPE_PRICE_MONTHLY / STRIPE_PRICE_YEARLY. No VAT is added (checkout runs
 * without automatic_tax, 2026-12-16), so the price is the whole charge.
 * Displayed to companies that are not paying yet; the charge itself is
 * whatever Stripe computes.
 *
 * Set 2026-12-16 to 25 a month or 240 a year (20 a month billed yearly),
 * replacing the SEK prices 249 / 2 388. A subscription started before that
 * keeps its Stripe price, so a paying company is shown the amount its own
 * subscription carries (`subscriptionAmountExVat` from /api/billing/status),
 * never this list.
 */
export const PLAN_PRICES: Record<BillingPlan, PlanPrice> = {
  monthly: planPrice('monthly', 25),
  yearly: planPrice('yearly', 240),
}
