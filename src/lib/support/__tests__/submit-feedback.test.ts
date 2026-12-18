import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { submitFeedback } from '@/lib/support/submit-feedback'

describe('submitFeedback', () => {
  beforeEach(() => {
    vi.unstubAllGlobals()
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  function stubFetchOk() {
    const fetchSpy = vi.fn().mockResolvedValue({ ok: true, json: async () => ({}) })
    vi.stubGlobal('fetch', fetchSpy)
    return fetchSpy
  }

  it('delivers a plain message over email as JSON', async () => {
    const fetchSpy = stubFetchOk()

    const result = await submitFeedback({ subject: 'Hjälpsida', message: 'Hjälp tack' })

    expect(result).toEqual({ ok: true, channels: ['email'] })
    expect(fetchSpy).toHaveBeenCalledWith(
      '/api/support/contact',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ subject: 'Hjälpsida', message: 'Hjälp tack' }),
      })
    )
  })

  // A failing email endpoint must surface to the user, never read as sent.
  it('reports failure when the email endpoint rejects', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue({
        ok: false,
        json: async () => ({ error: 'Mailtjänsten är inte konfigurerad' }),
      })
    )

    const result = await submitFeedback({ message: 'msg' })

    expect(result.ok).toBe(false)
    expect(result.channels).toEqual([])
    expect(result.error).toBe('Mailtjänsten är inte konfigurerad')
  })

  it('reports failure when fetch itself throws', async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('Network down')))

    const result = await submitFeedback({ message: 'msg' })

    expect(result.ok).toBe(false)
    expect(result.channels).not.toContain('email')
    expect(result.error).toBe('Network down')
  })

  describe('attachments', () => {
    it('sends multipart with the files when there are any', async () => {
      const fetchSpy = stubFetchOk()
      const file = new File(['x'], 'skarmbild.png', { type: 'image/png' })

      const result = await submitFeedback({ subject: 'Trasig vy', message: 'Ser ut så här', files: [file] })

      expect(result).toEqual({ ok: true, channels: ['email'] })
      const init = fetchSpy.mock.calls[0][1]
      expect(init.body).toBeInstanceOf(FormData)
      // The browser has to set the multipart boundary itself.
      expect(init.headers).toBeUndefined()
      const form = init.body as FormData
      expect(form.get('subject')).toBe('Trasig vy')
      expect(form.get('message')).toBe('Ser ut så här')
      expect(form.getAll('files')).toHaveLength(1)
      expect((form.get('files') as File).name).toBe('skarmbild.png')
    })

    it('keeps the JSON body when the file list is empty', async () => {
      const fetchSpy = stubFetchOk()

      await submitFeedback({ subject: 'Moms', message: 'Jag fastnar', files: [] })

      expect(fetchSpy.mock.calls[0][1].body).toBe(
        JSON.stringify({ subject: 'Moms', message: 'Jag fastnar' })
      )
    })

    it('surfaces the route error when an attachment is rejected', async () => {
      vi.stubGlobal(
        'fetch',
        vi.fn().mockResolvedValue({
          ok: false,
          json: async () => ({ error: 'Du kan bifoga max 5 filer' }),
        })
      )

      const result = await submitFeedback({
        message: 'För många bilder',
        files: [new File(['x'], 'a.png', { type: 'image/png' })],
      })

      expect(result.ok).toBe(false)
      expect(result.error).toBe('Du kan bifoga max 5 filer')
    })

    // The dialog says where the answer comes (nonox#55): the address the
    // route set as the mail's Reply-To.
    it('carries the reply address the route reports for a mailed message', async () => {
      vi.stubGlobal(
        'fetch',
        vi.fn().mockResolvedValue({
          ok: true,
          json: async () => ({ data: { sent: true, reply_to: 'user@example.test' } }),
        })
      )

      const result = await submitFeedback({
        message: 'Se bilagan',
        files: [new File(['x'], 'a.png', { type: 'image/png' })],
      })

      expect(result).toEqual({ ok: true, channels: ['email'], replyTo: 'user@example.test' })
    })

    it('still counts the mail as sent when the response body is unreadable', async () => {
      vi.stubGlobal(
        'fetch',
        vi.fn().mockResolvedValue({
          ok: true,
          json: async () => {
            throw new SyntaxError('Unexpected end of JSON input')
          },
        })
      )

      const result = await submitFeedback({
        message: 'Se bilagan',
        files: [new File(['x'], 'a.png', { type: 'image/png' })],
      })

      expect(result).toStrictEqual({ ok: true, channels: ['email'] })
    })
  })
})
