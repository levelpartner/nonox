/**
 * Cloudflare Email Sending (REST) Email Service Implementation
 *
 * Sends through POST /accounts/{account_id}/email/sending/send. Selected by
 * EMAIL_PROVIDER=cloudflare (or auto-detected from CLOUDFLARE_EMAIL_API_TOKEN
 * when neither Resend nor SMTP is configured): see email-provider.ts.
 *
 * Environment:
 *   CLOUDFLARE_EMAIL_API_TOKEN   required: API token with "Email Sending Write"
 *   CLOUDFLARE_EMAIL_ACCOUNT_ID  required: the Cloudflare account id
 *   CLOUDFLARE_EMAIL_FROM        required: From address on a domain onboarded
 *                                to Email Sending (no-reply@<domain>)
 *
 * Attachments go inline as base64 (25 MiB per message in total). The API has
 * no idempotency key, so idempotencyKey is ignored, as with SMTP.
 */

import { createLogger } from '@/lib/logger'
import { getBranding } from '@/lib/branding/service'
import type { EmailService, SendEmailOptions, SendEmailResult } from '@/lib/email/service'

const log = createLogger('email-cloudflare')

const EMAIL_PATTERN = /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/

interface CloudflareSettings {
  token: string
  accountId: string
  fromEmail: string
}

function readSettings(): CloudflareSettings | null {
  const token = process.env.CLOUDFLARE_EMAIL_API_TOKEN?.trim()
  const accountId = process.env.CLOUDFLARE_EMAIL_ACCOUNT_ID?.trim()
  const fromEmail = process.env.CLOUDFLARE_EMAIL_FROM?.trim()
  if (!token || !accountId || !fromEmail) return null
  return { token, accountId, fromEmail }
}

function list(v: string | string[] | undefined): string[] {
  if (!v) return []
  return (Array.isArray(v) ? v : [v]).map((s) => s.trim()).filter(Boolean)
}

function sanitizeName(s: string): string {
  return s.replace(/[\r\n<>"]/g, '').trim()
}

export class CloudflareEmailService implements EmailService {
  constructor(private readonly fetchImpl: typeof fetch = fetch) {}

  isConfigured(): boolean {
    return readSettings() !== null
  }

  async sendEmail(options: SendEmailOptions): Promise<SendEmailResult> {
    const settings = readSettings()
    if (!settings) return { success: false, provider: 'cloudflare', error: 'Email service is not configured' }
    const to = list(options.to)
    const cc = list(options.cc)
    const bcc = list(options.bcc)
    const all = [...to, ...cc, ...bcc]
    if (!to.length || all.some((r) => !EMAIL_PATTERN.test(r))) {
      return { success: false, provider: 'cloudflare', outcomeUnknown: false, error: 'Invalid recipient' }
    }

    const name = sanitizeName(options.from?.name ?? options.fromName ?? getBranding().appName)
    const address = options.from?.address ?? options.fromAddress ?? settings.fromEmail
    const body = {
      from: name ? { address, name } : address,
      to,
      ...(cc.length ? { cc } : {}),
      ...(bcc.length ? { bcc } : {}),
      ...(options.replyTo ? { reply_to: options.replyTo } : {}),
      subject: options.subject,
      html: options.html,
      ...(options.text ? { text: options.text } : {}),
      ...(options.attachments?.length
        ? {
            attachments: options.attachments.map((a) => ({
              content: typeof a.content === 'string' ? a.content : Buffer.from(a.content).toString('base64'),
              disposition: 'attachment' as const,
              filename: a.filename,
              type: a.contentType ?? 'application/octet-stream',
            })),
          }
        : {}),
    }

    let res: Response
    try {
      res = await this.fetchImpl(
        `https://api.cloudflare.com/client/v4/accounts/${encodeURIComponent(settings.accountId)}/email/sending/send`,
        {
          method: 'POST',
          headers: { Authorization: `Bearer ${settings.token}`, 'Content-Type': 'application/json' },
          body: JSON.stringify(body),
        },
      )
    } catch (err) {
      // No answer: the mail may or may not have been taken.
      log.warn('Cloudflare send failed', { error: (err as Error).message })
      return { success: false, provider: 'cloudflare', outcomeUnknown: true, error: (err as Error).message }
    }

    const data = (await res.json().catch(() => null)) as {
      success?: boolean
      errors?: Array<{ code?: number; message?: string }>
      result?: { message_id?: string }
    } | null
    if (!res.ok || !data?.success) {
      const detail = data?.errors?.map((e) => `${e.code ?? ''} ${e.message ?? ''}`.trim()).join('; ') ?? ''
      log.warn('Cloudflare send refused', { status: res.status, detail })
      // Every documented error says no email was sent, so the outcome is known.
      return {
        success: false,
        provider: 'cloudflare',
        outcomeUnknown: false,
        error: `Cloudflare answered ${res.status}${detail ? `: ${detail}` : ''}`,
      }
    }
    return { success: true, provider: 'cloudflare', messageId: data.result?.message_id }
  }
}
