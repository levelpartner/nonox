/**
 * Loads lib/init (the core event handlers and every enabled extension) for
 * this server process, and is the only module in the app that imports it.
 *
 * Next.js runs register() once per server process before the first request
 * is handled, but never during `next build`. It registers the loader that
 * whenInitialized() (lib/initialized.ts) waits for, and does not start it:
 * the load still runs on first use (the first event emitted or registry read),
 * as it has since 2026-10-11, so a request that neither emits nor reads a
 * registry loads no extension and a cold start pays nothing for them. A failed
 * load is retried by the next caller. startInitializing() exists for a later
 * opt-in once cold-start latency with a background load has been measured. Because lib/init is reached from here and not through the event bus,
 * a route, page or server action no longer compiles lib/init and every
 * extension into its own graph (`npm run check:guards`: static-init-import,
 * lazy-init-reach).
 *
 * Node.js runtime only: the edge build of this file never sees lib/init.
 *
 * It also reads the per-company feature switches (company_features) once,
 * waiting at most a second, and hands the switches their background refresh
 * (lib/company-features/load.ts): the first request already sees a feature an
 * operator switched on in the table.
 */
export async function register() {
  if (process.env.NEXT_RUNTIME === 'nodejs') {
    const { registerInitLoader } = await import('@/lib/initialized')
    registerInitLoader(() => import('@/lib/init').then((m) => m.ensureInitialized()))
    const { startCompanyFeatures } = await import('@/lib/company-features/load')
    await startCompanyFeatures()
  }
}
