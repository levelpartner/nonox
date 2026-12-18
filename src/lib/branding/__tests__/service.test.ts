import { describe, it, expect, beforeEach, afterEach } from 'vitest'
import { registerBrandingService } from '../service'
import { brandTextName } from '../text-name'

const ENV_KEYS = [
  'NEXT_PUBLIC_BRANDING_APP_NAME',
  'NEXT_PUBLIC_BRANDING_TEXT_NAME',
  'NEXT_PUBLIC_BRANDING_APP_DESCRIPTION',
  'BRANDING_LEGAL_ENTITY',
  'BRANDING_SUPPORT_EMAIL',
  'BRANDING_PRIVACY_EMAIL',
  'BRANDING_SECURITY_EMAIL',
  'NEXT_PUBLIC_BRANDING_AUTH_EMAIL_FROM',
  'NEXT_PUBLIC_BRANDING_LOGO_PATH',
  'NEXT_PUBLIC_BRANDING_FAVICON_PATH',
  'NEXT_PUBLIC_BRANDING_APPLE_ICON_PATH',
  'NEXT_PUBLIC_BRANDING_PWA_ICON_BASE',
  'NEXT_PUBLIC_BRANDING_THEME_COLOR',
  'NEXT_PUBLIC_BRANDING_MANIFEST_THEME_COLOR',
  'NEXT_PUBLIC_BRANDING_MANIFEST_BG_COLOR',
  'NEXT_PUBLIC_BRANDING_HIDDEN_NAV',
  'NEXT_PUBLIC_BRANDING_NAV_DENSITY',
] as const

describe('branding service', () => {
  const originalEnv: Record<string, string | undefined> = {}

  beforeEach(() => {
    for (const key of ENV_KEYS) {
      originalEnv[key] = process.env[key]
      delete process.env[key]
    }
  })

  afterEach(async () => {
    for (const key of ENV_KEYS) {
      if (originalEnv[key] === undefined) delete process.env[key]
      else process.env[key] = originalEnv[key]
    }
    const { registerBrandingService } = await import('../service')
    registerBrandingService({})
  })

  it('returns nonox defaults when nothing is overridden', async () => {
    const { getBranding } = await import('../service')
    const b = getBranding()
    expect(b.appName).toBe('NoNox')
    expect(b.appDescription).toBe('Ekonomihantering')
    expect(b.legalEntity).toBe('levelpartner.ai')
    expect(b.supportEmail).toBe('support@nonox.levelpartner.ai')
    expect(b.privacyEmail).toBe('privacy@nonox.levelpartner.ai')
    expect(b.securityEmail).toBe('support@nonox.levelpartner.ai')
    expect(b.authEmailFrom).toBe('noreply@nonox.levelpartner.ai')
    expect(b.logoPath).toBe('/nonox-icon.png')
    expect(b.faviconPath).toBe('/favicon.ico')
    expect(b.appleTouchIconPath).toBe('/icons/icon-192.png')
    expect(b.pwaIconBasePath).toBe('/icons')
    expect(b.themeColor).toBe('#ffffff')
    expect(b.manifestThemeColor).toBe('#1a1a1a')
    expect(b.manifestBackgroundColor).toBe('#ffffff')
    expect(b.hiddenNavHrefs).toEqual([])
    expect(b.navDensity).toBe('standard')
  })

  it('accepts NEXT_PUBLIC_BRANDING_NAV_DENSITY=slim', async () => {
    process.env.NEXT_PUBLIC_BRANDING_NAV_DENSITY = 'slim'
    const { getBranding } = await import('../service')
    expect(getBranding().navDensity).toBe('slim')
  })

  it('ignores invalid NEXT_PUBLIC_BRANDING_NAV_DENSITY values', async () => {
    process.env.NEXT_PUBLIC_BRANDING_NAV_DENSITY = 'compact'
    const { getBranding } = await import('../service')
    expect(getBranding().navDensity).toBe('standard')
  })

  it('extension override can set navDensity', async () => {
    const { getBranding, registerBrandingService } = await import('../service')
    registerBrandingService({ navDensity: 'slim' })
    expect(getBranding().navDensity).toBe('slim')
  })

  it('parses NEXT_PUBLIC_BRANDING_HIDDEN_NAV as comma-separated hrefs', async () => {
    process.env.NEXT_PUBLIC_BRANDING_HIDDEN_NAV = '/salary,/salary/employees,/customers'
    const { getBranding } = await import('../service')
    expect(getBranding().hiddenNavHrefs).toEqual(['/salary', '/salary/employees', '/customers'])
  })

  it('trims whitespace and drops empty entries in hidden nav list', async () => {
    process.env.NEXT_PUBLIC_BRANDING_HIDDEN_NAV = ' /salary , ,/customers, '
    const { getBranding } = await import('../service')
    expect(getBranding().hiddenNavHrefs).toEqual(['/salary', '/customers'])
  })

  it('empty NEXT_PUBLIC_BRANDING_HIDDEN_NAV keeps default empty list', async () => {
    process.env.NEXT_PUBLIC_BRANDING_HIDDEN_NAV = ''
    const { getBranding } = await import('../service')
    expect(getBranding().hiddenNavHrefs).toEqual([])
  })

  it('extension override replaces hiddenNavHrefs', async () => {
    process.env.NEXT_PUBLIC_BRANDING_HIDDEN_NAV = '/salary'
    const { getBranding, registerBrandingService } = await import('../service')
    registerBrandingService({ hiddenNavHrefs: ['/customers', '/suppliers'] })
    expect(getBranding().hiddenNavHrefs).toEqual(['/customers', '/suppliers'])
  })

  it('env vars override defaults', async () => {
    process.env.NEXT_PUBLIC_BRANDING_APP_NAME = 'Exempelholding'
    process.env.BRANDING_SUPPORT_EMAIL = 'hello@exempelholding.example'
    process.env.NEXT_PUBLIC_BRANDING_LOGO_PATH = '/exempelholding-logo.svg'
    process.env.NEXT_PUBLIC_BRANDING_AUTH_EMAIL_FROM = 'noreply@exempelholding.example'
    const { getBranding } = await import('../service')
    const b = getBranding()
    expect(b.appName).toBe('Exempelholding')
    expect(b.supportEmail).toBe('hello@exempelholding.example')
    expect(b.logoPath).toBe('/exempelholding-logo.svg')
    expect(b.authEmailFrom).toBe('noreply@exempelholding.example')
    expect(b.appDescription).toBe('Ekonomihantering')
  })

  it('extension override beats env vars', async () => {
    process.env.NEXT_PUBLIC_BRANDING_APP_NAME = 'EnvName'
    const { getBranding, registerBrandingService } = await import('../service')
    registerBrandingService({ appName: 'ExtensionName' })
    expect(getBranding().appName).toBe('ExtensionName')
  })

  it('extension partial override leaves untouched fields at default', async () => {
    const { getBranding, registerBrandingService } = await import('../service')
    registerBrandingService({ appName: 'Exempelholding' })
    const b = getBranding()
    expect(b.appName).toBe('Exempelholding')
    expect(b.legalEntity).toBe('levelpartner.ai')
    expect(b.supportEmail).toBe('support@nonox.levelpartner.ai')
  })

  it('empty string env var does not override', async () => {
    process.env.NEXT_PUBLIC_BRANDING_APP_NAME = ''
    const { getBranding } = await import('../service')
    expect(getBranding().appName).toBe('NoNox')
  })

  it('clearing extension override returns to env/default resolution', async () => {
    const { getBranding, registerBrandingService } = await import('../service')
    registerBrandingService({ appName: 'Exempelholding' })
    expect(getBranding().appName).toBe('Exempelholding')
    registerBrandingService({})
    expect(getBranding().appName).toBe('NoNox')
  })
})

describe('brandTextName', () => {
  afterEach(() => registerBrandingService({}))

  it('lowercases the name when no textName is set (upstream style)', () => {
    registerBrandingService({ appName: 'Siffra' })
    expect(brandTextName('Siffra')).toBe('siffra')
  })

  it('uses textName for the deployment name and lowercases any other brand', () => {
    registerBrandingService({ appName: 'NoNox', textName: 'NoNox' })
    expect(brandTextName('NoNox')).toBe('NoNox')
    expect(brandTextName('Kundbyrå')).toBe('kundbyrå')
  })

  it('reads textName from env, as client screens do', () => {
    const saved = { ...process.env }
    process.env.NEXT_PUBLIC_BRANDING_APP_NAME = 'NoNox'
    process.env.NEXT_PUBLIC_BRANDING_TEXT_NAME = 'NoNox'
    try {
      expect(brandTextName('NoNox')).toBe('NoNox')
    } finally {
      process.env = saved
    }
  })
})
