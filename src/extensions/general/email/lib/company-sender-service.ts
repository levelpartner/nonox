import { Resend } from 'resend'
import type { EmailService, SendEmailOptions, SendEmailResult } from '@/lib/email/service'
import { createServiceClientNoCookies } from '@/lib/auth/api-keys'
import { createLogger } from '@/lib/logger'
import { loadCompanyResendKey } from './company-resend'
import { resolveEmailProvider } from './email-provider'
import { ResendEmailService, platformSenderIdempotencyKey } from './resend-service'

const log = createLogger('email-company-sender')

/** The mail as the platform sends it: the company name on the platform address. */
export function withoutCompanySender(options: SendEmailOptions): SendEmailOptions {
  const { from, ...rest } = options
  return {
    ...rest,
    fromName: from?.name ?? rest.fromName,
    idempotencyKey: rest.idempotencyKey ? platformSenderIdempotencyKey(rest.idempotencyKey) : undefined,
  }
}

/**
 * Mail from a company's own verified domain goes out through that company's
 * Resend account; everything else through the platform provider. When the
 * company has no key, or its account refuses the mail outright, the mail goes
 * out from the platform sender instead, so a sending domain can never stop
 * an invoice. Only an installation that itself runs on Resend sends a
 * company domain from the platform account (the original behaviour).
 */
export function wrapWithCompanySenders(platform: EmailService): EmailService {
  return {
    isConfigured: () => platform.isConfigured(),
    async sendEmail(options: SendEmailOptions): Promise<SendEmailResult> {
      if (!options.from) return platform.sendEmail(options)
      const companyId = options.from.companyId

      let key: string | null = null
      if (companyId) {
        try {
          key = await loadCompanyResendKey(createServiceClientNoCookies(), companyId)
        } catch (err) {
          log.warn('could not load the company Resend key, sending as the platform', {
            companyId,
            error: err instanceof Error ? err.message : String(err),
          })
        }
      }
      if (!key) {
        return resolveEmailProvider() === 'resend' ? platform.sendEmail(options) : platform.sendEmail(withoutCompanySender(options))
      }

      const result = await new ResendEmailService(new Resend(key)).sendEmail(options)
      if (result.success || result.outcomeUnknown !== false) return result
      log.warn('the company Resend account refused the mail, sending as the platform', { companyId, error: result.error })
      return platform.sendEmail(withoutCompanySender(options))
    },
  }
}
