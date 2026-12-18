'use client'

import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState } from 'react'
import dynamic from 'next/dynamic'
import { useTranslations } from 'next-intl'
import { cn } from '@/lib/utils'
import {
  ChevronLeftIcon,
  DocumentTextIcon,
  EnvelopeIcon,
  PaperAirplaneIcon,
  PaperClipIcon,
  XMarkIcon,
} from '@/components/icons'
import {
  DIALOG_DESCRIPTION_CLASS,
  DIALOG_TITLE_CLASS,
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
} from '@/components/ui/dialog'
import { POPOVER_ENTER_UP_CLASS } from '@/components/ui/popover-surface'
import { Button } from '@/components/ui/button'
import { Skeleton } from '@/components/ui/skeleton'
import { Textarea } from '@/components/ui/textarea'
import { useToast } from '@/components/ui/use-toast'
import { submitFeedback } from '@/lib/support/submit-feedback'
import { clearSupportDraft, readSupportDraft, writeSupportDraft } from '@/lib/support/draft'
import { useCompanyOptional } from '@/contexts/CompanyContext'
import {
  SUPPORT_ATTACHMENT_ACCEPT,
  SUPPORT_MAX_ATTACHMENTS,
  SUPPORT_MAX_ATTACHMENT_TOTAL_BYTES,
  SUPPORT_MAX_ATTACHMENT_TOTAL_MB,
  isSupportedAttachmentType,
  pastedImageFiles,
} from '@/lib/support/attachments'
import { shrinkImageForUpload } from '@/lib/documents/shrink-image'
import { isShrinkableImage } from '@/lib/documents/upload-size'
import { dialogMaxHeight, fitTextarea } from '@/components/support/composer-fit'
import { dialogViewportStyle, useVisualViewport } from '@/components/ui/visual-viewport'
import { mergeIntoDraft } from '@/lib/support/assistant-handoff'
import { openSupportDock } from '@/lib/support/dock'

// The AI assistant's panel is fetched when the dialog first shows it: this
// dialog is part of every page's shell (the user menu), and a page should not
// carry the panel, its stream reader and the markdown loader for a dialog
// most visits never open.
const SupportAsk = dynamic(() => import('@/components/support/SupportAsk').then((mod) => mod.SupportAsk), {
  ssr: false,
  loading: () => (
    <div className="flex flex-col gap-2" aria-busy="true">
      <Skeleton className="h-12 w-full rounded-lg" />
      <Skeleton className="h-12 w-full rounded-lg" />
    </div>
  ),
})

interface SupportLinkProps {
  /** 'hidden' renders no trigger: the dialog is controlled through `open`. */
  variant?: 'inline' | 'muted' | 'hidden'
  subject?: string
  children?: React.ReactNode
  className?: string
  open?: boolean
  onOpenChange?: (open: boolean) => void
  /**
   * False opens the dialog on the form to a person even where the company
   * has the AI assistant: for a door that reports something (an error page,
   * closing the account) or leads to an answer from the staff (the reply
   * mail's link). Default: the assistant first, where the company has it.
   */
  assistant?: boolean
  /**
   * 'panel' is the dock's own instance (components/support/SupportDock.tsx):
   * the same support, drawn as a panel in the corner beside the page and not
   * as a dialog over it. No door passes this.
   */
  presentation?: 'dialog' | 'panel'
  /**
   * The door opened the docked panel and no dialog of its own. For a door in
   * a menu, which stays open for a dialog mounted inside it and has no reason
   * to once the support is somewhere else.
   */
  onDocked?: () => void
}

type AttachmentError = 'unsupported' | 'too_many' | 'too_large'

/**
 * loading  before the dialog has picked its start view
 * ask      the AI assistant (components/support/SupportAsk.tsx): the start
 *          page where the company has it, with the form to a person one step away
 * email    the form to a person, attachments allowed, delivered by mail
 * sent     delivered by mail
 */
type View = 'loading' | 'ask' | 'email' | 'sent'

const SENT_CLOSE_MS = 6_000

function totalBytes(files: File[]): number {
  return files.reduce((sum, file) => sum + file.size, 0)
}

/**
 * The support dialog: the AI assistant where the company has it, and the
 * form to a person, delivered by mail.
 */
export function SupportLink({
  variant = 'inline',
  subject,
  children,
  className,
  open: openProp,
  onOpenChange,
  assistant = true,
  presentation = 'dialog',
  onDocked,
}: SupportLinkProps) {
  const t = useTranslations('support_link')
  const tCommon = useTranslations('common')
  const titleId = useId()
  const { toast } = useToast()
  const companyCtx = useCompanyOptional()

  const [openState, setOpenState] = useState(false)
  const open = openProp ?? openState
  const [view, setView] = useState<View>('loading')
  const [composeBack, setComposeBack] = useState<'ask' | null>(null)
  // The AI assistant: where the layout says this company and user have it.
  const assistantOn = assistant && companyCtx?.supportAssistant === true && Boolean(companyCtx.company?.id)
  const [message, setMessage] = useState('')
  const [attachments, setAttachments] = useState<File[]>([])
  const [isPreparing, setIsPreparing] = useState(false)
  const [isSending, setIsSending] = useState(false)
  // Where the answer to a mailed message goes (the mail's Reply-To), for 'sent'.
  const [sentTo, setSentTo] = useState<string | null>(null)
  const fileInputRef = useRef<HTMLInputElement>(null)
  const attachmentGenerationRef = useRef(0)
  const panelRef = useRef<HTMLDivElement>(null)
  const textareaRef = useRef<HTMLTextAreaElement>(null)
  const viewport = useVisualViewport(open)

  const setOpen = useCallback(
    (next: boolean) => {
      if (openProp === undefined) setOpenState(next)
      onOpenChange?.(next)
    },
    [openProp, onOpenChange]
  )

  // Deferred a tick so the effect itself sets no state (react-hooks rule).
  // The stored draft is picked up here: this instance may be freshly
  // mounted, or the text may have been typed through another trigger.
  useEffect(() => {
    if (!open) return
    const id = setTimeout(() => {
      setMessage((current) => current || readSupportDraft())
      setComposeBack(assistantOn ? 'ask' : null)
      setView(assistantOn ? 'ask' : 'email')
    }, 0)
    return () => clearTimeout(id)
  }, [open, assistantOn])

  // The message box grows with its text, so a long message reads in full
  // while it is written, up to what the dialog's max height leaves beside the
  // rest of the dialog; past that it scrolls inside (PH 216). Re-fitted on
  // everything that changes its text, its width or the room around it.
  useLayoutEffect(() => {
    const el = textareaRef.current
    if (!el) return
    fitTextarea(el, panelRef.current, dialogMaxHeight(panelRef.current, viewport?.height ?? window.innerHeight))
  }, [message, view, viewport, attachments.length, composeBack])

  if (companyCtx?.isSandbox) return null

  function showAttachmentError(error: AttachmentError) {
    if (error === 'unsupported') {
      toast({ title: t('attach_unsupported'), variant: 'destructive' })
      return
    }
    if (error === 'too_many') {
      toast({
        title: t('attach_too_many', { count: SUPPORT_MAX_ATTACHMENTS }),
        variant: 'destructive',
      })
      return
    }
    toast({
      title: t('attach_too_large', { limit: SUPPORT_MAX_ATTACHMENT_TOTAL_MB }),
      variant: 'destructive',
    })
  }

  async function addFiles(incoming: File[]) {
    if (!incoming.length || isPreparing || isSending) return

    const generation = attachmentGenerationRef.current
    setIsPreparing(true)
    try {
      const next = [...attachments]
      let firstError: AttachmentError | null = null

      for (const original of incoming) {
        if (!isSupportedAttachmentType(original.type)) {
          firstError ??= 'unsupported'
          continue
        }
        if (next.length >= SUPPORT_MAX_ATTACHMENTS) {
          firstError ??= 'too_many'
          break
        }

        const remaining = SUPPORT_MAX_ATTACHMENT_TOTAL_BYTES - totalBytes(next)
        const file = original.size > remaining && isShrinkableImage(original.type)
          ? await shrinkImageForUpload(original, remaining)
          : original

        if (file.size > remaining) {
          firstError ??= 'too_large'
          continue
        }
        next.push(file)
      }

      if (generation === attachmentGenerationRef.current) {
        setAttachments(next)
        if (firstError) showAttachmentError(firstError)
      }
    } finally {
      setIsPreparing(false)
    }
  }

  // A screenshot pasted into the message joins the attachments through the
  // picker's own checks; a text paste lands in the box as before.
  function handlePaste(event: React.ClipboardEvent<HTMLTextAreaElement>) {
    const images = pastedImageFiles(event.clipboardData)
    if (images.length === 0) return
    event.preventDefault()
    void addFiles(images)
  }

  function resetAttachments() {
    attachmentGenerationRef.current += 1
    setAttachments([])
    if (fileInputRef.current) fileInputRef.current.value = ''
  }

  // Typed text is never dropped on close: it stays in the draft until it is
  // delivered (support ticket 102: an outside click used to discard it).
  function updateMessage(text: string) {
    setMessage(text)
    writeSupportDraft(text)
  }

  function clearMessage() {
    setMessage('')
    clearSupportDraft()
  }

  function handleOpenChange(next: boolean) {
    // A door to the assistant opens the docked panel where the page has one
    // and the screen has room: an answer that says where to go stays readable
    // while the user goes there (lib/support/dock.ts). Without a dock, on a
    // phone, and for a door to the staff, the dialog opens as before.
    if (next && presentation === 'dialog' && assistantOn && openSupportDock({ subject })) {
      onDocked?.()
      return
    }
    setOpen(next)
    if (!next) {
      resetAttachments()
      setView('loading')
    }
  }

  // With something typed or attached, an outside click or Escape must not
  // dismiss the dialog: those are easy to do by accident. The explicit
  // Avbryt / X still close it, and the text is kept as a draft either way.
  const hasUnsentInput = message.trim().length > 0 || attachments.length > 0
  function guardDismiss(event: Event) {
    if (hasUnsentInput) event.preventDefault()
  }

  async function handleCompose(e: React.FormEvent) {
    e.preventDefault()
    if (message.trim().length < 5) return

    setIsSending(true)
    const result = await submitFeedback({
      subject,
      message: message.trim(),
      files: attachments,
    })
    setIsSending(false)

    if (!result.ok) {
      toast({
        title: t('send_failed_title'),
        description: result.error || t('send_failed_fallback'),
        variant: 'destructive',
      })
      return
    }

    clearMessage()
    resetAttachments()
    setSentTo(result.replyTo ?? null)
    setView('sent')
    // Long enough to read where the answer will come, not only "thanks".
    setTimeout(() => handleOpenChange(false), SENT_CLOSE_MS)
  }

  // From the assistant to the form to a person.
  function showStaff() {
    setComposeBack('ask')
    setView('email')
  }

  // An answer sent on to a person: the form opens with the conversation as
  // its message, after whatever the user had already typed there, and the
  // user reads it before sending.
  function handOffToStaff(conversation: string) {
    updateMessage(mergeIntoDraft(message, conversation))
    setComposeBack('ask')
    setView('email')
  }

  const triggerLabel = (
    <>
      {children ?? t('default_label')}
    </>
  )

  const trigger =
    variant === 'hidden' ? null : variant === 'muted' ? (
      <button
        type="button"
        className={cn(
          'inline-flex items-center gap-1.5 text-xs text-muted-foreground hover:text-foreground transition-colors cursor-pointer',
          className
        )}
      >
        <EnvelopeIcon className="h-3 w-3" />
        {triggerLabel}
      </button>
    ) : (
      <button
        type="button"
        className={cn(
          'inline-flex items-center gap-1 text-primary hover:text-primary/80 underline-offset-4 hover:underline transition-colors text-sm cursor-pointer',
          className
        )}
      >
        {triggerLabel}
      </button>
    )

  const composeForm = (
    <form onSubmit={handleCompose}>
      <Textarea
        ref={textareaRef}
        value={message}
        onChange={(e) => updateMessage(e.target.value)}
        onPaste={handlePaste}
        placeholder={t('placeholder')}
        className="min-h-[120px] resize-none"
        maxLength={5000}
        disabled={isSending}
        autoFocus
      />
      <p className="text-xs text-muted-foreground mt-1.5">
        {t('char_count', { count: message.length })}
      </p>

      {attachments.length > 0 ? (
        <ul className="mt-3 space-y-2">
          {attachments.map((file, index) => (
            <li
              key={`${file.name}-${file.size}-${index}`}
              className="ph-no-capture flex min-w-0 items-center gap-2 rounded-lg px-3 py-1 bg-control shadow-raised"
            >
              <DocumentTextIcon className="h-4 w-4 shrink-0 text-muted-foreground" aria-hidden="true" />
              <span className="min-w-0 flex-1 truncate text-xs">
                {file.name}
              </span>
              <Button
                type="button"
                variant="ghost"
                size="icon"
                onClick={() => setAttachments((current) => current.filter((_, i) => i !== index))}
                disabled={isSending || isPreparing}
                aria-label={t('remove_attachment')}
                className="shrink-0"
              >
                <XMarkIcon className="h-4 w-4" />
              </Button>
            </li>
          ))}
        </ul>
      ) : null}

      <div className="mt-3 flex flex-col items-start gap-2 sm:flex-row sm:items-center">
        <input
          ref={fileInputRef}
          type="file"
          multiple
          accept={SUPPORT_ATTACHMENT_ACCEPT}
          className="hidden"
          disabled={isSending || isPreparing}
          onChange={(e) => {
            void addFiles(Array.from(e.target.files ?? []))
            e.target.value = ''
          }}
        />
        <Button
          type="button"
          variant="outline"
          disabled={isSending || attachments.length >= SUPPORT_MAX_ATTACHMENTS}
          loading={isPreparing}
          onClick={() => fileInputRef.current?.click()}
        >
          {!isPreparing && <PaperClipIcon className="h-3.5 w-3.5" />}
          {t('attach_label')}
        </Button>
        <span className="text-xs text-muted-foreground">
          {t('attach_hint', {
            count: SUPPORT_MAX_ATTACHMENTS,
            limit: SUPPORT_MAX_ATTACHMENT_TOTAL_MB,
          })}
        </span>
      </div>

      <DialogFooter className="mt-4">
        <Button
          type="button"
          variant="ghost"
          onClick={() => handleOpenChange(false)}
          disabled={isSending}
        >
          {t('cancel')}
        </Button>
        <Button
          type="submit"
          disabled={isPreparing || message.trim().length < 5}
          loading={isSending}
        >
          {isSending ? t('sending') : (
            <>
              <PaperAirplaneIcon className="h-4 w-4" />
              {t('send')}
            </>
          )}
        </Button>
      </DialogFooter>
    </form>
  )

  const description = view === 'ask' ? t('ask_description') : t('dialog_description')

  // Everything under the header: the same in the dialog and in the panel.
  const views = (
    <>
        {view === 'loading' && (
          <div className="flex flex-col gap-2" aria-busy="true">
            <Skeleton className="h-12 w-full rounded-lg" />
            <Skeleton className="h-12 w-full rounded-lg" />
          </div>
        )}

        {view === 'ask' && companyCtx?.company?.id && (
          <SupportAsk
            companyId={companyCtx.company.id}
            onWriteToSupport={showStaff}
            onHandoff={handOffToStaff}
            // A link in an answer leads to a page: the dialog gets out of its
            // way, the panel is beside it and stays.
            onNavigate={presentation === 'panel' ? undefined : () => handleOpenChange(false)}
          />
        )}

        {view === 'sent' && (
          <div className="flex flex-col items-center py-6 gap-3">
            <div className="p-3 rounded-full bg-success/10">
              <PaperAirplaneIcon className="h-6 w-6 text-success" />
            </div>
            <p className="text-sm font-medium">{t('sent_by_email')}</p>
            <p className="text-center text-sm text-muted-foreground break-words">
              {sentTo ? t('reply_to_address', { email: sentTo }) : t('reply_to_own_address')}
            </p>
          </div>
        )}

        {view === 'email' && composeBack && (
          <div>
            <Button type="button" variant="ghost" className="-ml-3" onClick={() => setView('ask')}>
              <ChevronLeftIcon className="h-4 w-4" />
              {t('ask_back')}
            </Button>
          </div>
        )}

        {view === 'email' && composeForm}

    </>
  )

  if (presentation === 'panel') {
    if (!open) return null
    return (
      <div
        ref={panelRef}
        role="dialog"
        aria-labelledby={titleId}
        // Beside the page, never over it: a click or a key in here must not
        // dismiss a non-modal dialog the user is filling in while reading
        // (DialogContent counts data-agent-ui as inside itself).
        data-agent-ui=""
        // Escape closes the panel only from inside it, and never with unsent
        // text: pressed anywhere else it belongs to whatever is open there.
        onKeyDown={(event) => {
          if (event.key !== 'Escape' || event.defaultPrevented || event.nativeEvent.isComposing) return
          if (hasUnsentInput) return
          handleOpenChange(false)
        }}
        className={cn(
          // The dialog's surface and insets, anchored where the floating
          // button is (components/support/SupportAskTrigger.tsx), under the
          // veil of a modal dialog (z-50) and lifted over a page's bottom bar
          // the way the button is. From md up: a narrower screen has no room
          // beside the page, and the doors open the dialog there (dock.ts).
          'fixed bottom-4 right-4 z-[45] hidden max-h-[min(720px,calc(100dvh-6rem))] w-[420px] grid-cols-[minmax(0,1fr)] gap-5 overflow-y-auto scrollbar-visible rounded-xl bg-popover px-5 pb-5 pt-5 text-popover-foreground shadow-float md:grid md:[body:has([data-page-bottom-bar])_&]:bottom-20',
          POPOVER_ENTER_UP_CLASS,
        )}
      >
        <DialogHeader>
          <h2 id={titleId} data-ph-unmask="" className={DIALOG_TITLE_CLASS}>
            {t('dialog_title')}
          </h2>
          <p data-ph-unmask="" className={DIALOG_DESCRIPTION_CLASS}>
            {description}
          </p>
        </DialogHeader>
        {views}
        <Button
          type="button"
          variant="ghost"
          size="icon"
          aria-label={tCommon('close')}
          data-attr="support-panel-close"
          className="absolute right-3 top-4 text-muted-foreground"
          onClick={() => handleOpenChange(false)}
        >
          <XMarkIcon className="h-4 w-4" />
        </Button>
      </div>
    )
  }

  return (
    <Dialog open={open} onOpenChange={handleOpenChange}>
      {trigger && <DialogTrigger asChild>{trigger}</DialogTrigger>}
      {/* Told the visual viewport: an on-screen keyboard shrinks only that
          one, so a dialog measured from the layout viewport sits half behind
          the keyboard on a tablet (PH 216). Where it sits and how tall it may
          be stays the shared dialog's own rule. */}
      <DialogContent
        size={view === 'ask' ? 'form' : 'confirm'}
        ref={panelRef}
        style={dialogViewportStyle(viewport)}
        onInteractOutside={guardDismiss}
        onEscapeKeyDown={guardDismiss}
      >
        <DialogHeader>
          <DialogTitle>{t('dialog_title')}</DialogTitle>
          <DialogDescription>{description}</DialogDescription>
        </DialogHeader>
        {views}
      </DialogContent>
    </Dialog>
  )
}
