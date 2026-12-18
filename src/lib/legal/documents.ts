/**
 * The published legal documents: the one place their dates and versions live.
 *
 * The pages render `updatedAt`; the acceptance flow records `acceptanceVersion`.
 * They are separate on purpose: a typo fix or a newly listed field moves
 * `updatedAt` only, while a change the customer has to agree to again (new
 * rights for us, new obligations for them) moves `acceptanceVersion`, and
 * that is what puts the re-acceptance prompt in front of existing users.
 *
 * The privacy policy is information, not a contract, so it carries no
 * acceptance version: it is linked from the acceptance prompt, never agreed to.
 */

export type LegalDocumentKey = 'terms' | 'privacy' | 'dpa' | 'subprocessors'

/**
 * The company behind the hosted service, as the documents name it. Name,
 * registration, address and seat come from the deployment (APP_ENV_JSON on
 * hosted); e-handelslagen 8 § wants them on the site. The pages that print
 * them render at request time (dynamic = 'force-dynamic'), so a change needs
 * no rebuild.
 */
const orgNumber = process.env.NONOX_LEGAL_ORG_NUMBER ?? ''
export const LEGAL_PROVIDER = {
  name: process.env.NONOX_LEGAL_NAME || 'levelpartner.ai',
  // How the company is registered, as printed after its name: "org.nr 559...",
  // or for a company registered abroad e.g. "EIN 12-3456789".
  registration: process.env.NONOX_LEGAL_REGISTRATION || (orgNumber ? `org.nr ${orgNumber}` : ''),
  orgNumber,
  vatNumber: process.env.NONOX_LEGAL_VAT_NUMBER ?? '',
  address: process.env.NONOX_LEGAL_ADDRESS ?? '',
  seat: process.env.NONOX_LEGAL_SEAT ?? '',
  email: 'support@nonox.levelpartner.ai',
} as const

/** The provider's name followed by its registration, when there is one: "JSMN EQT LLC, EIN ...". */
export function legalProviderNamed(): string {
  return [LEGAL_PROVIDER.name, LEGAL_PROVIDER.registration].filter(Boolean).join(', ')
}

/** The footer line under every legal page: only the details the deployment has. */
export function legalProviderLine(): string {
  const p = LEGAL_PROVIDER
  return [p.name, p.registration, p.vatNumber && `Momsreg.nr ${p.vatNumber}`, p.address, p.seat && `Säte: ${p.seat}`, p.email]
    .filter(Boolean)
    .join(' · ')
}

export interface LegalDocument {
  key: LegalDocumentKey
  /** Public path inside the app. */
  path: string
  /** Shown on the page as "Senast uppdaterad". ISO date. */
  updatedAt: string
  /** The version a user accepts. ISO date of the last change that needs re-acceptance; null when the document is never accepted. */
  acceptanceVersion: string | null
  /** Earlier wordings that still bind the customers who agreed to them, each at its own public path. */
  previousVersionPaths?: string[]
}

export const LEGAL_DOCUMENTS: Record<LegalDocumentKey, LegalDocument> = {
  terms: {
    key: 'terms',
    path: '/terms',
    // 14.4 no longer points at an earlier wording: none was ever accepted by
    // a NoNox customer (the service opened 2026-12-13), so that page is gone.
    updatedAt: '2026-12-16',
    // The version the signup records in legal_acceptances (14.4). Moved
    // 2026-12-16: the provider is now the deployment's NONOX_LEGAL_NAME (JSMN
    // EQT LLC on hosted) and no VAT is added, so every user accepts once more.
    // The only accounts that had accepted 2026-11-04 were the owner's own.
    acceptanceVersion: '2026-12-16',
  },
  privacy: {
    key: 'privacy',
    path: '/privacy',
    // Email via Cloudflare, and Stripe for the subscription (2026-12-16).
    // Site cookies renamed nonox_*, embedded-content sentence removed (2026-12-18).
    updatedAt: '2026-12-18',
    acceptanceVersion: null,
  },
  dpa: {
    key: 'dpa',
    path: '/dpa',
    // Point 2 lists showing the bookkeeping to the customer's users in other
    // interfaces the provider runs, which read it through the API with the
    // user's own key and only hold it briefly in memory (2026-12-07).
    // Point 13 now matches terms v2 9.3 (18 months of export, then sealed and
    // released on written request). The acceptance version stays: the customer still reaches the records for the
    // whole archiving period, so nothing is taken away.
    // The processor is the deployment's NONOX_LEGAL_NAME (2026-12-16).
    updatedAt: '2026-12-16',
    acceptanceVersion: '2026-12-16',
  },
  // Part of the DPA (its point 6), kept on its own page so it can change
  // without a new DPA version: a new sub-processor is announced 30 days ahead
  // instead of re-accepted.
  subprocessors: {
    key: 'subprocessors',
    path: '/subprocessors',
    // Cloudflare, already listed, sends the email (2026-12-16).
    updatedAt: '2026-12-16',
    acceptanceVersion: null,
  },
}

/** Every legal page path, earlier versions included; the middleware serves these without a session. */
export const LEGAL_PATHS: string[] = (Object.values(LEGAL_DOCUMENTS) as LegalDocument[]).flatMap(
  (d) => [d.path, ...(d.previousVersionPaths ?? [])],
)

/** The documents a user must have accepted at their current version. */
export const ACCEPTED_DOCUMENTS: LegalDocumentKey[] = (
  Object.values(LEGAL_DOCUMENTS) as LegalDocument[]
)
  .filter((d) => d.acceptanceVersion !== null)
  .map((d) => d.key)
