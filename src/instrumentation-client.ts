import { purgeLegacyAnalyticsStorage } from '@/lib/analytics/purge-legacy-storage'
import { installStaleDeployListener } from '@/lib/browser/stale-deploy'
import { toleratePageTranslation } from '@/lib/browser/page-translation'

// Clear anything Recapt left on the device.
purgeLegacyAnalyticsStorage()

// A click on a Server Action an older build defined (a tab opened before a
// deploy) throws UnrecognizedActionError; DeployReloadPrompt then offers the
// reload instead of leaving a dead click (lib/browser/stale-deploy.ts).
installStaleDeployListener(window)

// A page the browser translates swaps React's text nodes for its own; React's
// next removeChild or insertBefore on one then threw, and the error boundary
// replaced the page (lib/browser/page-translation.ts). Before hydration, so
// every update React makes goes through it.
toleratePageTranslation(window.Node)
