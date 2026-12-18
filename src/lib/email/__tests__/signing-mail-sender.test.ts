/**
 * Who the signing mails are from (../signing-mail-sender.ts): a company
 * without a brand sends as "<company> via <platform>" on the platform's own
 * address; a company with a brand keeps the WL-13 identity unchanged; a
 * company with its own verified sending domain gets it on top of either; the
 * logo never stops a mail.
 */
import { beforeEach, describe, expect, it, vi } from 'vitest'

const sender = vi.hoisted(() => ({ getSenderForCompany: vi.fn() }))
vi.mock('@/lib/email/brand-sender', () => sender)
const own = vi.hoisted(() => ({ resolveInvoiceSender: vi.fn() }))
vi.mock('@/lib/email/invoice-sender', () => own)
const signingBrand = vi.hoisted(() => ({ signingSenderBrand: vi.fn() }))
vi.mock('@/lib/signing/brand', () => signingBrand)
const logo = vi.hoisted(() => ({ resolveSigningLogo: vi.fn() }))
vi.mock('@/lib/signing/logo', async (original) => ({ ...(await original<typeof import('@/lib/signing/logo')>()), resolveSigningLogo: logo.resolveSigningLogo }))
vi.mock('@/lib/supabase/server', () => ({ createServiceClient: () => ({}) }))

import { resolveSigningMailIdentity, signingFromIdentity } from '../signing-mail-sender'

const brand = { appName: 'Byrån Ekonomi', domain: 'ekonomi.byran.example' } as never
const LOGO_URL = 'https://storage.example.test/logos/c/logo-1.png'

beforeEach(() => {
  vi.clearAllMocks()
  sender.getSenderForCompany.mockResolvedValue({ fromName: null, fromAddress: null, replyTo: null, brand: null })
  own.resolveInvoiceSender.mockResolvedValue(undefined)
  signingBrand.signingSenderBrand.mockResolvedValue({ logoUrl: LOGO_URL, platformName: 'NoNox' })
  logo.resolveSigningLogo.mockResolvedValue({ dataUrl: 'data:image/png;base64,AA', width: 494, height: 505 })
})

describe('signingFromIdentity', () => {
  it('sends a brandless company as "<company> via <platform>" on the platform address', () => {
    expect(signingFromIdentity({ fromName: null, fromAddress: null, replyTo: null, brand: null }, ' levelpartner.ai ', 'NoNox')).toEqual({
      fromName: 'levelpartner.ai via NoNox',
      fromAddress: null,
      replyTo: null,
    })
    expect(signingFromIdentity({ fromName: null, fromAddress: null, replyTo: null, brand: null }, '  ', 'NoNox').fromName).toBe('NoNox')
  })

  it('keeps a brand\'s WL-13 identity as it is, without "via"', () => {
    expect(signingFromIdentity({ fromName: 'Byrån Ekonomi', fromAddress: 'noreply@byran.example', replyTo: 'kontakt@byran.example', brand }, 'Bolaget AB', 'Byrån Ekonomi')).toEqual({
      fromName: 'Byrån Ekonomi',
      fromAddress: 'noreply@byran.example',
      replyTo: 'kontakt@byran.example',
    })
    expect(signingFromIdentity({ fromName: 'Byrån Ekonomi', fromAddress: null, replyTo: 'kontakt@byran.example', brand }, 'Bolaget AB', 'Byrån Ekonomi').fromName).toBe('Byrån Ekonomi')
  })
})

describe('resolveSigningMailIdentity', () => {
  it('answers the sender, the platform and the logo at its mail size', async () => {
    expect(await resolveSigningMailIdentity('company-1', 'levelpartner.ai')).toEqual({
      from: null,
      fromName: 'levelpartner.ai via NoNox',
      fromAddress: null,
      replyTo: null,
      platformName: 'NoNox',
      logo: { src: LOGO_URL, width: 47, height: 48 },
    })
    expect(signingBrand.signingSenderBrand).toHaveBeenCalledWith({}, 'company-1')
    expect(logo.resolveSigningLogo).toHaveBeenCalledWith(LOGO_URL)
  })

  it('still mails, with initials, when the logo or the brand lookup fails', async () => {
    logo.resolveSigningLogo.mockRejectedValue(new Error('timeout'))
    expect((await resolveSigningMailIdentity('company-1', 'Bolaget AB')).logo).toBeNull()

    signingBrand.signingSenderBrand.mockRejectedValue(new Error('db down'))
    sender.getSenderForCompany.mockResolvedValue({ fromName: 'Byrån Ekonomi', fromAddress: null, replyTo: 'kontakt@byran.example', brand })
    expect(await resolveSigningMailIdentity('company-1', 'Bolaget AB')).toEqual({
      from: null,
      fromName: 'Byrån Ekonomi',
      fromAddress: null,
      replyTo: 'kontakt@byran.example',
      platformName: 'Byrån Ekonomi',
      logo: null,
    })
  })

  it('answers the own verified sending domain the invoice mail uses, and keeps the platform name for when it is refused', async () => {
    own.resolveInvoiceSender.mockResolvedValue({ name: 'Bolaget AB', address: 'faktura@bolaget.example' })
    expect(await resolveSigningMailIdentity('company-1', 'Bolaget AB')).toMatchObject({
      from: { name: 'Bolaget AB', address: 'faktura@bolaget.example' },
      fromName: 'Bolaget AB via NoNox',
      fromAddress: null,
      platformName: 'NoNox',
    })
    expect(own.resolveInvoiceSender).toHaveBeenCalledWith({}, 'company-1', 'Bolaget AB')
  })

  it('still mails, from our address, when the own domain cannot be read', async () => {
    own.resolveInvoiceSender.mockRejectedValue(new Error('db down'))
    expect(await resolveSigningMailIdentity('company-1', 'Bolaget AB')).toMatchObject({ from: null, fromName: 'Bolaget AB via NoNox' })
  })
})
