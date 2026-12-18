/**
 * The currency NoNox's own subscription is sold and charged in. The Stripe
 * Prices behind STRIPE_PRICE_MONTHLY / STRIPE_PRICE_YEARLY (and the byrå and
 * payment-pack prices) are in this currency; a price in any other currency is
 * one the app cannot state, so it is treated as unknown.
 */
export const BILLING_CURRENCY = 'EUR'

/** True when a Stripe price or invoice currency (lower-case ISO code) is the billing currency. */
export function isBillingCurrency(currency: string | null | undefined): boolean {
  return currency?.toUpperCase() === BILLING_CURRENCY
}
