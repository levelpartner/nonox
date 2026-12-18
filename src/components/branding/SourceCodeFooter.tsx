import { useTranslations } from 'next-intl'
import { cn } from '@/lib/utils'

/**
 * Discreet source-code footer line (WL-06 slice A6).
 *
 * Source offer: the running service links its open source (MIT) to everyone
 * who uses it, so this renders on BOTH
 * default and branded hosts; never gate it on a brand. It links the canonical
 * repo. Dual-use component: works as a server component (privacy/dpa) and
 * inside client pages (login); next-intl supports useTranslations in both.
 */

const SOURCE_REPO_URL = 'https://github.com/levelpartner/nonox'

export function SourceCodeFooter({ className }: { className?: string }) {
  const t = useTranslations('common')
  return (
    <p className={cn('text-center text-xs text-muted-foreground', className)}>
      <a
        href={SOURCE_REPO_URL}
        target="_blank"
        rel="noopener noreferrer"
        className="underline underline-offset-2 hover:text-foreground transition-colors"
      >
        {t('source_code')}
      </a>
    </p>
  )
}
