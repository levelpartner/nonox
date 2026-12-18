import { getBranding } from './service'

/** How running text names the product: the configured textName for this deployment's own name, otherwise lowercase (the upstream style). */
export function brandTextName(appName: string): string {
  const base = getBranding()
  return base.textName && appName === base.appName ? base.textName : appName.toLowerCase()
}
