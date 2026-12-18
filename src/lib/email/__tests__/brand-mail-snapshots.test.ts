/**
 * WL-13 brand-mail snapshot suite: for every template class (invite, payslip,
 * invoice) assert the three sender states:
 *
 *   - branded company  -> brand sender + brand-domain links + no platform
 *                         ("NoNox") leakage in the mail body
 *   - unbranded company-> today's output, unchanged
 *   - unverified sender domain -> platform-address fallback (fromName set,
 *                         no fromAddress; the Resend service renders the brand
 *                         name alone over the platform address)
 */
import { describe, it, expect, vi, beforeEach } from 'vitest'
import type { Brand } from '@/lib/branding/resolve'
import { makeCustomer, makeInvoice, makeCompanySettings } from '@/tests/helpers'

const resolveBrandForCompanyMock = vi.hoisted(() => vi.fn())
vi.mock('@/lib/branding/resolve', () => ({
  resolveBrandForCompany: resolveBrandForCompanyMock,
}))

vi.mock('@/lib/branding/service', () => ({
  getBranding: () => ({ appName: 'NoNox', appUrl: 'https://app.nonox.levelpartner.ai' }),
}))

import { getSenderForCompany, getBaseUrlForBrand } from '../brand-sender'
import {
  generateInviteEmailSubject,
  generateInviteEmailHtml,
  generateInviteEmailText,
} from '../invite-templates'
import { generateInvoiceEmailHtml } from '../invoice-templates'
import { buildPayslipLinkEmail } from '@/lib/salary/payslips/email-template'

function makeBrand(overrides: Partial<Brand> = {}): Brand {
  return {
    id: 'brand-1',
    teamId: 'team-1',
    domain: 'app.markesbolaget.example',
    appName: 'Märkesbolaget',
    logoUrl: null,
    brandColor: '#123456',
    chromeColor: null,
    fontKey: 'default',
    supportEmail: 'support@markesbolaget.example',
    authEmailFrom: 'noreply@post.markesbolaget.example',
    senderDomain: 'post.markesbolaget.example',
    senderDomainStatus: 'verified',
    resendDomainId: 'rd-1',
    signupMode: 'open',
    ...overrides,
  }
}

const VERIFIED = makeBrand()
const UNVERIFIED = makeBrand({ senderDomainStatus: 'pending' })

beforeEach(() => {
  vi.clearAllMocks()
  resolveBrandForCompanyMock.mockResolvedValue(null)
})

describe('invite mail (template class: invite)', () => {
  async function composeInvite() {
    const sender = await getSenderForCompany('company-1')
    const baseUrl = getBaseUrlForBrand(sender.brand)
    const data = {
      companyName: 'Kund AB',
      inviterEmail: 'sara@markesbolaget.example',
      inviteUrl: `${baseUrl}/invite/tok-1`,
      appName: sender.brand?.appName,
    }
    return {
      sender,
      subject: generateInviteEmailSubject(data),
      html: generateInviteEmailHtml(data),
      text: generateInviteEmailText(data),
    }
  }

  it('branded: brand sender, brand-domain link, no NoNox leakage', async () => {
    resolveBrandForCompanyMock.mockResolvedValue(VERIFIED)
    const mail = await composeInvite()
    expect(mail.sender).toMatchObject({
      fromName: 'Märkesbolaget',
      fromAddress: 'noreply@post.markesbolaget.example',
      replyTo: 'support@markesbolaget.example',
    })
    expect(mail.html).toContain('https://app.markesbolaget.example/invite/tok-1')
    expect(mail.subject).toContain('märkesbolaget')
    expect(mail.html).not.toMatch(/nonox/i)
    expect(mail.text).not.toMatch(/nonox/i)
    expect(mail.html).toMatchSnapshot()
  })

  it('unbranded: byte-identical to the un-overridden template on the canonical URL', async () => {
    const mail = await composeInvite()
    expect(mail.sender).toEqual({ fromName: null, fromAddress: null, replyTo: null, brand: null })
    expect(mail.html).toContain('https://app.nonox.levelpartner.ai/invite/tok-1')
    const todays = generateInviteEmailHtml({
      companyName: 'Kund AB',
      inviterEmail: 'sara@markesbolaget.example',
      inviteUrl: 'https://app.nonox.levelpartner.ai/invite/tok-1',
    })
    expect(mail.html).toBe(todays)
    expect(mail.html).toMatchSnapshot()
  })

  it('unverified sender domain: via-NoNox fallback (fromName without fromAddress)', async () => {
    resolveBrandForCompanyMock.mockResolvedValue(UNVERIFIED)
    const mail = await composeInvite()
    expect(mail.sender.fromName).toBe('Märkesbolaget')
    expect(mail.sender.fromAddress).toBeNull()
    // Links and body still carry the brand even in the fallback.
    expect(mail.html).toContain('https://app.markesbolaget.example/invite/tok-1')
    expect(mail.html).not.toMatch(/nonox/i)
  })
})

describe('payslip mail (template class: payslip)', () => {
  async function composePayslip() {
    const sender = await getSenderForCompany('company-1')
    const baseUrl = getBaseUrlForBrand(sender.brand)
    return {
      sender,
      ...buildPayslipLinkEmail({
        employeeFirstName: 'Anna',
        companyName: 'Kund AB',
        periodYear: 2026,
        periodMonth: 6,
        paymentDate: '2026-06-25',
        url: `${baseUrl}/payslip/tok-1`,
      }),
    }
  }

  it('branded: brand sender and brand-domain link', async () => {
    resolveBrandForCompanyMock.mockResolvedValue(VERIFIED)
    const mail = await composePayslip()
    expect(mail.sender).toMatchObject({
      fromName: 'Märkesbolaget',
      fromAddress: 'noreply@post.markesbolaget.example',
    })
    expect(mail.html).toContain('https://app.markesbolaget.example/payslip/tok-1')
    expect(mail.html).not.toMatch(/nonox/i)
    expect(mail.html).toMatchSnapshot()
  })

  it('unbranded: canonical link, platform sender, unchanged body', async () => {
    const mail = await composePayslip()
    expect(mail.sender.fromName).toBeNull()
    expect(mail.sender.fromAddress).toBeNull()
    expect(mail.html).toContain('https://app.nonox.levelpartner.ai/payslip/tok-1')
    expect(mail.html).toMatchSnapshot()
  })

  it('unverified sender domain: via-NoNox fallback', async () => {
    resolveBrandForCompanyMock.mockResolvedValue(UNVERIFIED)
    const mail = await composePayslip()
    expect(mail.sender.fromName).toBe('Märkesbolaget')
    expect(mail.sender.fromAddress).toBeNull()
  })
})

describe('invoice mail (template class: invoice)', () => {
  const company = makeCompanySettings({
    company_name: 'Kund AB',
    org_number: '556000-0000',
  })
  const customer = makeCustomer({ name: 'Erik Andersson', email: 'erik@example.se', language: 'sv' })
  const invoice = makeInvoice({
    invoice_number: 'F-1001',
    invoice_date: '2026-07-01',
    due_date: '2026-07-31',
    total: 1250,
    currency: 'SEK',
  })

  it('branded: mail rides the brand sender domain, COMPANY stays the display sender', async () => {
    resolveBrandForCompanyMock.mockResolvedValue(VERIFIED)
    const sender = await getSenderForCompany('company-1')
    // The call site (sendTrackedInvoiceEmail) keeps fromName = company name
    // and only picks up fromAddress from the brand.
    expect(sender.fromAddress).toBe('noreply@post.markesbolaget.example')
    const html = generateInvoiceEmailHtml({ invoice, customer, company })
    // Template content is company-branded and platform-free by design;
    // the brand must not inject itself into the customer-facing body.
    expect(html).not.toMatch(/nonox/i)
    expect(html).not.toContain('Märkesbolaget')
    expect(html).toContain('Kund AB')
  })

  it('unbranded: template output unchanged and platform-free', async () => {
    const sender = await getSenderForCompany('company-1')
    expect(sender.fromAddress).toBeNull()
    const html = generateInvoiceEmailHtml({ invoice, customer, company })
    expect(html).not.toMatch(/nonox/i)
    expect(html).toMatchSnapshot()
  })

  it('unverified sender domain: no fromAddress, so the From header stays byte-identical', async () => {
    resolveBrandForCompanyMock.mockResolvedValue(UNVERIFIED)
    const sender = await getSenderForCompany('company-1')
    expect(sender.fromAddress).toBeNull()
  })
})
