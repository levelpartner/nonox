export interface SubmitFeedbackInput {
  message: string
  subject?: string
  /** Screenshots or PDFs, attached to the mail. */
  files?: File[]
}

/**
 * Delivery channel: Resend to the support address. `ok` is true only when the
 * server confirmed the mail.
 */
export type SupportChannel = 'email'

export interface SubmitFeedbackResult {
  ok: boolean
  channels: SupportChannel[]
  error?: string
  /** Mail delivery only: the address the answer goes to (the mail's Reply-To,
   *  the signed-in user's own), when the server reported it. */
  replyTo?: string
}

/**
 * JSON when there is nothing to attach, multipart when there is. The JSON path
 * is kept byte-identical rather than always sending multipart: it is the shape
 * every existing message uses, and a plain body is the one that still works if
 * multipart parsing is ever the thing that broke.
 */
function buildEmailRequest({ message, subject, files }: SubmitFeedbackInput): RequestInit {
  if (!files?.length) {
    return {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ subject, message }),
    }
  }

  const form = new FormData()
  if (subject) form.append('subject', subject)
  form.append('message', message)
  for (const file of files) form.append('files', file, file.name)
  // No Content-Type header: the browser has to set the multipart boundary.
  return { method: 'POST', body: form }
}

/** The Reply-To the server set on the mail. Delivery never depends on this:
 *  an unreadable body still counts as sent, just without the address. */
async function readReplyTo(res: Response): Promise<string | undefined> {
  try {
    const value = (await res.json())?.data?.reply_to
    return typeof value === 'string' && value ? value : undefined
  } catch {
    // The mail already went out (res.ok); only the address is missing, and
    // the dialog then names "your email address" instead.
    return undefined
  }
}

async function submitViaEmail(
  input: SubmitFeedbackInput
): Promise<{ ok: true; replyTo?: string } | { ok: false; error: string }> {
  try {
    const res = await fetch('/api/support/contact', buildEmailRequest(input))
    if (!res.ok) {
      const data = await res.json().catch(() => ({}))
      return { ok: false, error: data.error || 'Kunde inte skicka meddelandet' }
    }
    const replyTo = await readReplyTo(res)
    return replyTo ? { ok: true, replyTo } : { ok: true }
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : 'Nätverksfel' }
  }
}

export async function submitFeedback(input: SubmitFeedbackInput): Promise<SubmitFeedbackResult> {
  const emailResult = await submitViaEmail(input)
  if (!emailResult.ok) return { ok: false, channels: [], error: emailResult.error }
  return emailResult.replyTo ? { ok: true, channels: ['email'], replyTo: emailResult.replyTo } : { ok: true, channels: ['email'] }
}
