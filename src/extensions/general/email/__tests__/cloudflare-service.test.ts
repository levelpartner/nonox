import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { CloudflareEmailService } from '../lib/cloudflare-service'
import { resolveEmailProvider } from '../lib/email-provider'

function json(status: number, body: unknown) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })
}

describe('CloudflareEmailService', () => {
  beforeEach(() => {
    vi.stubEnv('CLOUDFLARE_EMAIL_API_TOKEN', 'tok')
    vi.stubEnv('CLOUDFLARE_EMAIL_ACCOUNT_ID', 'acct-1')
    vi.stubEnv('CLOUDFLARE_EMAIL_FROM', 'no-reply@nonox.example')
  })
  afterEach(() => vi.unstubAllEnvs())

  it('is not configured without all three settings', () => {
    vi.stubEnv('CLOUDFLARE_EMAIL_FROM', '')
    expect(new CloudflareEmailService().isConfigured()).toBe(false)
  })

  it('posts the REST body with snake_case reply_to and base64 attachments', async () => {
    const fetchImpl = vi.fn().mockResolvedValue(json(200, { success: true, errors: [], result: { message_id: 'm1' } }))
    const service = new CloudflareEmailService(fetchImpl as unknown as typeof fetch)

    const result = await service.sendEmail({
      to: 'kund@example.se',
      cc: 'kopia@example.se',
      subject: 'Faktura',
      html: '<p>Hej</p>',
      text: 'Hej',
      replyTo: 'bolaget@example.se',
      fromName: 'Bolaget AB',
      attachments: [{ filename: 'F-1.pdf', content: Buffer.from('%PDF'), contentType: 'application/pdf' }],
    })

    expect(result).toEqual({ success: true, provider: 'cloudflare', messageId: 'm1' })
    const [url, init] = fetchImpl.mock.calls[0]
    expect(url).toBe('https://api.cloudflare.com/client/v4/accounts/acct-1/email/sending/send')
    expect(init.headers.Authorization).toBe('Bearer tok')
    const body = JSON.parse(init.body as string)
    expect(body).toMatchObject({
      from: { address: 'no-reply@nonox.example', name: 'Bolaget AB' },
      to: ['kund@example.se'],
      cc: ['kopia@example.se'],
      reply_to: 'bolaget@example.se',
      subject: 'Faktura',
      text: 'Hej',
      attachments: [{ content: Buffer.from('%PDF').toString('base64'), disposition: 'attachment', filename: 'F-1.pdf', type: 'application/pdf' }],
    })
  })

  it('reports a refusal with a known outcome', async () => {
    const fetchImpl = vi.fn().mockResolvedValue(
      json(403, { success: false, errors: [{ code: 10204, message: 'email.sending.error.email.sender_not_configured' }] }),
    )
    const result = await new CloudflareEmailService(fetchImpl as unknown as typeof fetch).sendEmail({ to: 'a@example.se', subject: 's', html: 'h' })
    expect(result).toMatchObject({ success: false, provider: 'cloudflare', outcomeUnknown: false })
    expect(result.error).toContain('10204')
  })

  it('treats no answer as an unknown outcome', async () => {
    const fetchImpl = vi.fn().mockRejectedValue(new Error('socket hang up'))
    const result = await new CloudflareEmailService(fetchImpl as unknown as typeof fetch).sendEmail({ to: 'a@example.se', subject: 's', html: 'h' })
    expect(result).toMatchObject({ success: false, outcomeUnknown: true })
  })

  it('refuses an invalid recipient without calling the API', async () => {
    const fetchImpl = vi.fn()
    const result = await new CloudflareEmailService(fetchImpl as unknown as typeof fetch).sendEmail({ to: 'not-an-email', subject: 's', html: 'h' })
    expect(result).toMatchObject({ success: false, outcomeUnknown: false })
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  it('is picked when it is the only provider configured', () => {
    vi.stubEnv('RESEND_API_KEY', '')
    vi.stubEnv('SMTP_HOST', '')
    vi.stubEnv('EMAIL_PROVIDER', '')
    expect(resolveEmailProvider()).toBe('cloudflare')
  })
})
