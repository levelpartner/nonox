import type { Extension } from '@/lib/extensions/types'
import { registerBrandingService } from '@/lib/branding/service'

// NoNox brand values. Support, privacy and security addresses and the legal
// entity are deployment-specific: set BRANDING_SUPPORT_EMAIL,
// BRANDING_PRIVACY_EMAIL, BRANDING_SECURITY_EMAIL and BRANDING_LEGAL_ENTITY
// (cloudflare/README.md). See docs/WHITELABEL.md for every field.
registerBrandingService({
  appName: 'NoNox',
  textName: 'NoNox',
  appDescription: 'Bokföring & redovisning',
  logoPath: '/nonox-icon.svg',
  faviconPath: '/nonox-icon.svg',
  themeColor: '#0D0D0D',
  manifestThemeColor: '#0D0D0D',
  manifestBackgroundColor: '#0D0D0D',
})

export const nonoxBrandingExtension: Extension = {
  id: 'nonox-branding',
  name: 'NoNox branding',
  version: '1.0.0',
}
