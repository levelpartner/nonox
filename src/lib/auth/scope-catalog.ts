/**
 * API-key scope catalogue: scope ids, labels, groups and the MCP tool map.
 *
 * Pure data with no server imports, so client components (the settings
 * panel) can bundle it without dragging in crypto or the service-role
 * Supabase client that lib/auth/api-keys.ts needs. api-keys.ts re-exports
 * everything here; server code keeps importing from there.
 */

// ── API Key Scopes ──────────────────────────────────────────

export const API_KEY_SCOPES = {
  'transactions:read':  { label: 'Transaktioner: läs',  description: 'Lista transaktioner, mallförslag, kategoriförslag' },
  // The signatory link alone (bank-feed.invite), for a portal that hands the
  // firmatecknare the link to connect the bank and must not book, ignore,
  // match, sync or disconnect anything. Included in transactions:write.
  'transactions:bank_invite': { label: 'Transaktioner: bankinbjudan', description: 'Skapa länken där firmatecknaren kopplar, byter eller förnyar banken med BankID; inget annat i transaktioner' },
  'transactions:write': { label: 'Transaktioner: skriv', description: 'Kategorisera, av-kategorisera, ignorera, kvittomatchning, koppling mot faktura' },
  'customers:read':     { label: 'Kunder: läs',         description: 'Lista kunder' },
  'customers:write':    { label: 'Kunder: skriv',       description: 'Skapa och uppdatera kunder' },
  'articles:read':      { label: 'Artiklar: läs',       description: 'Lista artiklar i artikelregistret' },
  'articles:write':     { label: 'Artiklar: skriv',     description: 'Skapa och uppdatera artiklar' },
  'invoices:read':      { label: 'Fakturor: läs',       description: 'Lista fakturor och kundorder' },
  // Narrow write scopes (crm#1548): an integration that may only prepare
  // what a person then sends, books or pays. Each is included in its write
  // scope (SCOPE_INCLUDED_IN), so a key holding the write scope keeps every
  // door it had; a key holding only the narrow one opens nothing else.
  'invoices:draft':     { label: 'Fakturor: utkast',    description: 'Skapa och ändra fakturautkast och offerter; aldrig skicka, bokföra, kreditera eller markera betald' },
  'invoices:write':     { label: 'Fakturor: skriv',     description: 'Skapa, skicka, markera betald/skickad; kundorder (skapa, bekräfta, leverera, fakturera)' },
  'suppliers:read':     { label: 'Leverantörer: läs',   description: 'Lista leverantörer och leverantörsfakturor, hitta verifikat-kandidater' },
  'suppliers:register': { label: 'Leverantörer: registrera', description: 'Registrera och ändra leverantörsfakturor som inte bokförs vid registreringen; aldrig godkänna, bokföra, kreditera eller betala' },
  'suppliers:write':    { label: 'Leverantörer: skriv', description: 'Skapa leverantörer; godkänn, kreditera, betal-länka och hantera leverantörsfakturor' },
  'reports:read':       { label: 'Rapporter: läs',      description: 'Kontoplan, huvudbok, balansräkning, resultaträkning, moms, KPI, reskontra, perioder, bankavstämning, SIE-export' },
  // The dimension registry alone, to tag invoice lines without reading the
  // books (crm#1548). Included in reports:read and invoices:read.
  'dimensions:read':    { label: 'Dimensioner: läs',    description: 'Lista dimensioner och deras värden (kostnadsställe, projekt, egna) för att märka rader' },
  'bookkeeping:write':  { label: 'Bokföring: skriv',    description: 'Stänga/låsa perioder, ingående balans, bokslut, SIE-import, voucher-gap-förklaringar, kontoplan (skapa/ändra konton), verifikat-anteckningar' },
  'payroll:read':       { label: 'Löner: läs',          description: 'Lista anställda, lönekörningar, lönejournal, körjournal' },
  'payroll:write':      { label: 'Löner: skriv',        description: 'Skapa lönekörning, beräkna, generera AGI, logga körjournalresor' },
  // v1 REST API: added Phase 1
  'companies:read':     { label: 'Företag: läs',        description: 'Lista och visa företagsprofiler som API-nyckeln har tillgång till' },
  'companies:write':    { label: 'Företag: skriv',      description: 'Skapa nya företag och uppdatera företagsinställningar (nonox_create_company, stagade verktyg, REST POST /api/v1/companies och PATCH /api/v1/companies/{companyId}/settings)' },
  'events:read':        { label: 'Händelser: läs',      description: 'Polla händelseloggen (event_log) som webhook-fallback' },
  'webhooks:manage':    { label: 'Webhooks: hantera',   description: 'Skapa, lista, uppdatera och radera webhook-prenumerationer' },
  // Service accounts (lib/service-accounts): a non-human principal with a
  // human sponsor, and the keys it acts with. Opt-in on purpose: no key held
  // it before it existed, so no existing grant silently gained the power to
  // mint credentials. A service account's own key never uses it.
  'service_accounts:manage': { label: 'Tjänstekonton: hantera', description: 'Skapa, lista och återkalla tjänstekonton och deras nycklar (REST /api/v1/companies/{companyId}/service-accounts; MCP listar och stagar återkallelse, skapar aldrig nycklar); endast ägare och administratörer' },
  'operations:read':    { label: 'Operationer: läs',    description: 'Hämta status för långkörande operationer (importer, bokslut, omvärdering)' },
  'documents:read':     { label: 'Dokument: läs',       description: 'Lista och hämta dokumentbilagor' },
  'documents:write':    { label: 'Dokument: skriv',     description: 'Ladda upp och koppla dokument till verifikationer' },
  'compliance:read':    { label: 'Compliance: läs',     description: 'Pre-flight-kontroller: momsstängning, bokslutsberedskap, voucher-gap, IB/UB-kontinuitet; Skatteverket-status (moms + AGI)' },
  'skatteverket:write': { label: 'Skatteverket: skriv', description: 'Lämna momsdeklaration och arbetsgivardeklaration (AGI) till Skatteverket (stagas; signeras med BankID)' },
  'agent:read':         { label: 'Agent: läs',          description: 'Specialiserad bokföringsassistent: profil, laddade specialister/atomer, minnen (briefing + skill-katalog); mejla dig en sammanfattning, bara till din egen inloggningsadress' },
  'agent:write':        { label: 'Agent: skriv',        description: 'Spara och ta bort agentens minnen om företaget (remember_fact, forget_fact), ställa och stänga frågor till företaget och koppla egna förslag till en fråga (ask_question, close_question, link_question_operation) och spara, ändra och ta bort egna skills (create_skill)' },
  // Shown to users as "Agentförslag", the name of the review list under
  // Att göra (issue #3408): "stagade operationer" read as developer jargon.
  'pending_operations:read':    { label: 'Agentförslag: läs',     description: 'Lista agentförslag som väntar på ditt godkännande' },
  'pending_operations:approve': { label: 'Agentförslag: godkänn', description: 'Godkänn eller avvisa agentförslag via API/MCP: då bokförs de utan din granskning i appen' },
  // Reconciliation (account-keyed: bank accounts + skattekonto). Reads cover
  // the account list, the bridge and the item buckets; writes cover links
  // (match/unmatch) and ignore flags. Links never touch the ledger.
  'reconciliation:read':  { label: 'Avstämning: läs',   description: 'Konton att stämma av, bryggan per konto och raderna bakom den (bank + skattekonto)' },
  'reconciliation:write': { label: 'Avstämning: skriv', description: 'Koppla och koppla bort händelser mot verifikat, ignorera rader (MCP stagar; REST skriver direkt)' },
  'reconciliation:signoff': { label: 'Avstämning: signera', description: 'Markera ett konto som avstämt t.o.m. ett datum och öppna en signering igen (MCP stagar; REST skriver direkt)' },
  // Rows of the liquidity forecast (lib/forecast): expected money in or out
  // that the books do not hold yet. Not bookkeeping, so REST and MCP both
  // write directly (decision 2026-10-28) and it is not a STAGING_SCOPE. The
  // forecast and the rows are read with reports:read.
  'forecast:write':     { label: 'Likviditetsprognos: skriv', description: 'Lägg till, uppdatera och stryk rader i likviditetsprognosen (skrivs direkt, når aldrig bokföringen)' },
  // The accounting firm's recurring tasks per client (lib/byra/tasks, #4166):
  // the firm's planning, never bookkeeping, so REST and MCP both write
  // directly, as the forecast's rows, and never in the client's own approval
  // list. The week is read with companies:read.
  'tasks:write':        { label: 'Byråuppgifter: skriv', description: 'Lägg upp, ändra, ta bort och bocka av byråns återkommande uppgifter per klient (skrivs direkt, når aldrig bokföringen)' },
} as const

export type ApiKeyScope = keyof typeof API_KEY_SCOPES

export const ALL_SCOPES: ApiKeyScope[] = Object.keys(API_KEY_SCOPES) as ApiKeyScope[]

/**
 * Narrow scopes and the broader grants that include them. A door that needs
 * `invoices:draft` opens for a key holding `invoices:write` too, so moving a
 * door onto a narrow scope never takes it from an existing key. Inclusion
 * runs one way only: a narrow scope never satisfies a broader door.
 * hasScope (lib/auth/api-keys.ts) reads this; nothing else may widen a scope.
 */
export const SCOPE_INCLUDED_IN: Readonly<Partial<Record<ApiKeyScope, readonly ApiKeyScope[]>>> = {
  'invoices:draft': ['invoices:write'],
  'suppliers:register': ['suppliers:write'],
  'transactions:bank_invite': ['transactions:write'],
  'dimensions:read': ['reports:read', 'invoices:read'],
}

/** Does a key holding `keyScopes` satisfy a door that requires `required`? */
export function scopeSatisfied(keyScopes: readonly string[], required: ApiKeyScope): boolean {
  if (keyScopes.includes(required)) return true
  return SCOPE_INCLUDED_IN[required]?.some((broader) => keyScopes.includes(broader)) ?? false
}

/** The read-only scopes assigned to keys with no explicit scopes (legacy/null). */
export const DEFAULT_SCOPES: ApiKeyScope[] = [
  'transactions:read',
  'customers:read',
  'articles:read',
  'invoices:read',
  'suppliers:read',
  'reports:read',
]

/**
 * Default scope grant for OAuth-issued keys when the client did not pass an
 * explicit `scope` parameter at /authorize. Read-only by design: every
 * write or approval scope must be requested explicitly by the client AND
 * affirmatively ticked by the user on the consent screen.
 *
 * Rationale (do not weaken without a documented security decision):
 *   - GDPR Art. 25(2) data-protection-by-default: the minimum-necessary
 *     access set must be the silent baseline.
 *   - ISO 27001:2022 A.5.18 / A.8.2 / SOC 2 CC6.3: privileged capabilities
 *     (write, approve) must not be bundled into a default grant.
 *   - Segregation of Duties (findStageApproveConflict below): granting any
 *     STAGING_SCOPES member together with `pending_operations:approve` on a
 *     single key lets an automated agent both stage AND commit financial
 *     postings without a human-in-the-loop review. Keeping the default
 *     read-only prevents this combination from being silently issued.
 *   - BFL 5 kap 5§ / BFNAR 2013:2 behandlingshistorik: write paths that
 *     create or modify verifikationer must be opt-in at the authorization
 *     layer; conversational acknowledgement at the agent layer is not an
 *     auditable substitute.
 */
export const DEFAULT_OAUTH_SCOPES: ApiKeyScope[] = [
  'transactions:read',
  'customers:read',
  'articles:read',
  'invoices:read',
  'suppliers:read',
  'reports:read',
  'companies:read',
  'events:read',
  'operations:read',
  'documents:read',
  'compliance:read',
  'payroll:read',
  'pending_operations:read',
]

/**
 * Scopes that allow staging a pending_operation. Used to detect a
 * segregation-of-duties conflict when paired with `pending_operations:approve`
 * on the same API key (ISO 27001:2022 A.5.3, SOC 2 CC6.1).
 *
 * Documented system control (BFNAR 2013:2 systemdokumentation): `agent:write`
 * is deliberately NOT a staging scope. The memory tools it gates
 * (nonox_remember_fact/forget_fact) write advisory agent context: they
 * cannot create, mutate, or stage räkenskapsinformation, so memory-write +
 * approve on one key does not let an agent both stage and commit bookkeeping.
 * If a future memory surface ever feeds DIRECTLY into voucher generation
 * (rather than via a separately staged-and-approved operation), revisit this
 * classification.
 */
export const STAGING_SCOPES: ApiKeyScope[] = [
  'transactions:bank_invite',
  'transactions:write',
  'customers:write',
  'articles:write',
  'invoices:draft',
  'invoices:write',
  'suppliers:register',
  'suppliers:write',
  'bookkeeping:write',
  'payroll:write',
  'documents:write',
  'companies:write',
  // Skatteverket submit tools stage submit_vat_declaration / submit_agi, so a
  // key holding both this and pending_operations:approve is a SoD conflict:
  // findStageApproveConflict picks it up automatically from this list.
  'skatteverket:write',
  // nonox_reconcile_match / nonox_reconcile_unmatch stage reconciliation_*
  // operations; same SoD reasoning.
  'reconciliation:write',
  // nonox_reconcile_signoff stages reconciliation_signoff.
  'reconciliation:signoff',
]

/**
 * Scopes whose MCP writes commit on the call instead of staging for a
 * person's approval (OperationMcpBinding.direct). Only data that never
 * reaches the books belongs here: forecast:write writes the liquidity
 * forecast's rows, planning data that no verifikat reads (decision
 * 2026-10-28), and tasks:write the accounting firm's recurring tasks, its
 * own planning of the work (#4166). Every scope that creates or changes
 * räkenskapsinformation stages (STAGING_SCOPES).
 */
export const DIRECT_WRITE_SCOPES: readonly ApiKeyScope[] = ['forecast:write', 'tasks:write']

/**
 * Detect a segregation-of-duties conflict between staging and approval scopes
 * on the same key. Returns the offending staging scope, or null when the
 * combination is clean. Callers may choose to block, warn, or record an
 * acknowledged risk acceptance.
 *
 * Granting both stage+approve to the same actor lets an automated agent both
 * stage AND commit financial postings without a human-in-the-loop review,
 * which is the explicit control surface for BFNAR 2013:2 (behandlingshistorik)
 * and BFL 5 kap 5§ traceability requirements.
 */
export function findStageApproveConflict(scopes: ApiKeyScope[]): ApiKeyScope | null {
  if (!scopes.includes('pending_operations:approve')) return null
  return scopes.find((s) => STAGING_SCOPES.includes(s)) ?? null
}

/**
 * One entry per scope group, shared by every surface that lets a human pick
 * scopes (settings panel, OAuth consent page). Every scope in API_KEY_SCOPES
 * belongs to exactly one group: lib/auth/__tests__/scope-catalog.test.ts
 * enforces it, so a scope added to the catalogue without a group fails CI
 * instead of silently vanishing from the pickers.
 */
export type ScopeGroup = {
  /** Stable id: React key and i18n suffix (`group_<domain>`) in the panel. */
  domain: string
  /** Swedish label for surfaces without next-intl (the OAuth consent page). */
  label: string
  /** Display order: the `:read` scope first, then the elevated ones. */
  scopes: readonly ApiKeyScope[]
}

export const SCOPE_GROUPS: readonly ScopeGroup[] = [
  { domain: 'companies',          label: 'Företag',             scopes: ['companies:read', 'companies:write'] },
  { domain: 'transactions',       label: 'Transaktioner',       scopes: ['transactions:read', 'transactions:bank_invite', 'transactions:write'] },
  { domain: 'reconciliation',     label: 'Avstämning',          scopes: ['reconciliation:read', 'reconciliation:write', 'reconciliation:signoff'] },
  { domain: 'customers',          label: 'Kunder',              scopes: ['customers:read', 'customers:write'] },
  { domain: 'articles',           label: 'Artiklar',            scopes: ['articles:read', 'articles:write'] },
  { domain: 'invoices',           label: 'Fakturor',            scopes: ['invoices:read', 'invoices:draft', 'invoices:write'] },
  { domain: 'suppliers',          label: 'Leverantörer',        scopes: ['suppliers:read', 'suppliers:register', 'suppliers:write'] },
  { domain: 'dimensions',         label: 'Dimensioner',         scopes: ['dimensions:read'] },
  { domain: 'reports',            label: 'Rapporter',           scopes: ['reports:read'] },
  { domain: 'forecast',           label: 'Likviditetsprognos',  scopes: ['forecast:write'] },
  { domain: 'tasks',              label: 'Byråuppgifter',       scopes: ['tasks:write'] },
  { domain: 'bookkeeping',        label: 'Bokföring',           scopes: ['bookkeeping:write'] },
  { domain: 'payroll',            label: 'Löner',               scopes: ['payroll:read', 'payroll:write'] },
  { domain: 'documents',          label: 'Dokument',            scopes: ['documents:read', 'documents:write'] },
  { domain: 'pending_operations', label: 'Agentförslag',        scopes: ['pending_operations:read', 'pending_operations:approve'] },
  { domain: 'agent',              label: 'Agent',               scopes: ['agent:read', 'agent:write'] },
  { domain: 'skatteverket',       label: 'Skatteverket',        scopes: ['skatteverket:write'] },
  { domain: 'compliance',         label: 'Compliance',          scopes: ['compliance:read'] },
  { domain: 'events',             label: 'Händelser',           scopes: ['events:read'] },
  { domain: 'webhooks',           label: 'Webhooks',            scopes: ['webhooks:manage'] },
  { domain: 'service_accounts',   label: 'Tjänstekonton',       scopes: ['service_accounts:manage'] },
  { domain: 'operations',         label: 'Operationer',         scopes: ['operations:read'] },
]

/**
 * Read scopes are the implicit baseline; everything else (write, manage,
 * approve, signoff) is an elevated grant and is rendered as such.
 */
export function scopeKind(scope: ApiKeyScope): 'read' | 'write' {
  return scope.endsWith(':read') ? 'read' : 'write'
}

/**
 * Map MCP tool name → required scope. Every registered tool is in exactly one
 * of this map and UNSCOPED_TOOLS; the dispatcher refuses a tool in neither, so
 * a new tool without a scope fails closed instead of opening to every key.
 */
export const TOOL_SCOPE_MAP: Record<string, ApiKeyScope> = {
  // Companies
  nonox_list_companies:                  'companies:read',
  nonox_create_company:                  'companies:write',
  nonox_formation:                       'companies:write',
  nonox_lookup_company:                  'companies:read',
  // Multi-company (one connection, every company): the scoped read tools
  // need companies:read for the scope itself; run_across_companies then
  // checks the inner tool's own scope per call, and stage_across_companies
  // requires the inner write tool's scope on top of this one.
  nonox_client_overview:                 'companies:read',
  // The accounting firm's recurring tasks: the week across its clients is a
  // company-less read like the overview; the writes are per client (#4166).
  nonox_list_byra_tasks:                 'companies:read',
  nonox_create_byra_task:                'tasks:write',
  nonox_update_byra_task:                'tasks:write',
  nonox_remove_byra_task:                'tasks:write',
  nonox_complete_byra_task:              'tasks:write',
  nonox_portfolio_readiness:             'reports:read',
  nonox_run_across_companies:            'companies:read',
  nonox_stage_across_companies:          'companies:read',
  nonox_connect_bank:                    'companies:read',
  nonox_sync_bank:                       'transactions:write',
  nonox_list_feed_connections:           'transactions:read',
  nonox_backfill_feed:                   'transactions:write',
  nonox_connect_skatteverket:            'companies:read',
  nonox_connect_migration:               'companies:read',
  nonox_get_company_settings:            'companies:read',
  nonox_get_tax_account_ledger_setting:  'companies:read',
  nonox_update_company_settings:         'companies:write',
  // Packages (Lön, Kundfakturor, ...): their status, and the staged switch an owner or admin approves.
  nonox_list_packages:                   'companies:read',
  nonox_enable_package:                  'companies:write',
  nonox_disable_package:                 'companies:write',
  // Service accounts: the same opt-in scope as the v1 doors; a service
  // account's own key never holds it.
  nonox_list_service_accounts:           'service_accounts:manage',
  nonox_revoke_service_account:          'service_accounts:manage',
  // Transactions
  nonox_list_uncategorized_transactions:     'transactions:read',
  nonox_list_cash_accounts:                  'transactions:read',
  nonox_list_transactions_without_documents: 'transactions:read',
  nonox_get_transaction:                     'transactions:read',
  nonox_create_transactions:                 'transactions:write',
  nonox_categorize_transaction:              'transactions:write',
  nonox_ignore_transaction:                  'transactions:write',
  nonox_bulk_ignore_transactions:            'transactions:write',
  nonox_receipt_matcher:                     'transactions:write',
  nonox_get_counterparty_templates:          'transactions:read',
  nonox_suggest_categories:                  'transactions:read',
  nonox_match_transaction_to_invoice:        'transactions:write',
  nonox_link_transaction_to_journal_entry:   'transactions:write',
  nonox_match_batch_allocate:                'transactions:write',
  // Att bokföra's ready-made supplier payments under one approval (lib/invoices/ready-supplier-payments.ts).
  nonox_match_ready_supplier_payments:       'transactions:write',
  // Reconciliation (account-keyed). nonox_get_reconciliation_status keeps its
  // historical reports:read so existing keys are not cut off.
  nonox_list_reconciliation_items:           'reconciliation:read',
  nonox_reconcile_match:                     'reconciliation:write',
  nonox_reconcile_unmatch:                   'reconciliation:write',
  nonox_reconcile_signoff:                   'reconciliation:signoff',
  // Residual booking writes a verifikat: the same scope that books a bank row.
  nonox_reconcile_residual:                  'transactions:write',
  nonox_bulk_book_transactions:              'transactions:write',
  nonox_bulk_book_inbox_items:               'transactions:write',
  nonox_auto_match_period:                   'transactions:write',
  // Skattekonto row booking writes a verifikat from an outside (SKV) row:
  // same scope family as reconcile_residual / bulk_book above.
  nonox_book_skattekonto_row:                'transactions:write',
  nonox_book_skattekonto_rows:               'transactions:write',
  // Customers
  nonox_list_customers:                  'customers:read',
  // Reached through a supplier, or a bare party_id, it also needs
  // suppliers:read: see argumentScopeFor below.
  nonox_get_party:                       'customers:read',
  nonox_get_customer:                    'customers:read',
  nonox_create_customer:                 'customers:write',
  nonox_update_customer:                 'customers:write',
  nonox_merge_customers:                 'customers:write',
  // Archive one customer or up to 200 under one approval (lib/customers/archive-many.ts).
  nonox_archive_customers:               'customers:write',
  // Articles (artikelregister)
  nonox_list_articles:                   'articles:read',
  nonox_create_article:                  'articles:write',
  nonox_update_article:                  'articles:write',
  // Deactivate one article or up to 200 under one approval (lib/articles/deactivate-many.ts).
  nonox_deactivate_articles:             'articles:write',
  // Invoices
  nonox_list_invoices:                   'invoices:read',
  nonox_get_invoice:                     'invoices:read',
  nonox_get_invoice_deliveries:          'invoices:read',
  nonox_get_invoice_pdf:                 'invoices:read',
  nonox_list_invoice_underlag:           'invoices:read',
  // Drafts only (the update refuses anything past draft): invoices:draft,
  // which invoices:write includes. Every door out of draft stays on write.
  nonox_create_invoice:                  'invoices:draft',
  nonox_create_self_billed_invoice:      'invoices:write',
  nonox_update_invoice:                  'invoices:draft',
  nonox_delete_draft_invoice:            'invoices:write',
  nonox_send_invoice:                    'invoices:write',
  nonox_bulk_send_invoices:              'invoices:write',
  nonox_attach_invoice_underlag:         'invoices:write',
  nonox_detach_invoice_underlag:         'invoices:write',
  nonox_mark_invoice_as_paid:            'invoices:write',
  nonox_mark_invoice_as_sent:            'invoices:write',
  // An invoice already booked elsewhere (SIE) into the kundreskontra: stages, books nothing
  nonox_register_booked_invoice:         'invoices:write',
  // Kundorder (sales orders): the pre-invoice document. Reads and staged
  // writes ride the invoice scopes (an order exists only to become one).
  nonox_list_sales_orders:               'invoices:read',
  nonox_get_sales_order:                 'invoices:read',
  nonox_create_sales_order:              'invoices:write',
  nonox_transition_sales_order:          'invoices:write',
  nonox_register_sales_order_delivery:   'invoices:write',
  nonox_create_invoice_from_sales_order: 'invoices:write',
  // Recurring invoice schedules (staged template writes; no send/book at commit)
  nonox_list_recurring_schedules:        'invoices:read',
  nonox_create_recurring_schedule:       'invoices:write',
  nonox_update_recurring_schedule:       'invoices:write',
  // Suppliers
  nonox_list_suppliers:                  'suppliers:read',
  nonox_get_supplier:                    'suppliers:read',
  nonox_list_supplier_invoices:          'suppliers:read',
  nonox_get_supplier_invoice:            'suppliers:read',
  // Reports
  nonox_get_trial_balance:               'reports:read',
  nonox_get_vat_report:                  'reports:read',
  nonox_vat_review_widget:               'reports:read',
  nonox_vat_close_check:                 'reports:read',
  nonox_list_vat_filings:                'reports:read',
  nonox_get_kpi_report:                  'reports:read',
  nonox_get_income_statement:            'reports:read',
  nonox_list_accounts:                   'reports:read',
  // Kontoplan management: staged reference-data writes
  nonox_create_account:                  'bookkeeping:write',
  nonox_update_account:                  'bookkeeping:write',
  // Verifikat annotation (notes-only edit: allowed on posted entries)
  nonox_set_voucher_note:                'bookkeeping:write',
  nonox_set_eu_sale_buyer:               'bookkeeping:write',
  // Post an existing draft in its own series (staged, high risk)
  nonox_post_draft_entry:                'bookkeeping:write',
  // Cancel an uncommitted draft (no voucher number, row kept as cancelled)
  nonox_cancel_draft_entry:              'bookkeeping:write',
  nonox_get_balance_sheet:               'reports:read',
  nonox_get_general_ledger:              'reports:read',
  nonox_query_journal:                   'reports:read',
  nonox_get_ar_ledger:                   'reports:read',
  nonox_get_supplier_ledger:             'reports:read',
  // Liquidity forecast (lib/operations/cash-forecast.ts): read with the
  // reports, its rows written directly under forecast:write (not bookkeeping).
  nonox_get_cash_forecast:               'reports:read',
  nonox_list_cash_forecast_rows:         'reports:read',
  nonox_upsert_cash_forecast_rows:       'forecast:write',
  nonox_cancel_cash_forecast_row:        'forecast:write',
  nonox_list_fiscal_periods:             'reports:read',
  nonox_get_reconciliation_status:       'reports:read',
  nonox_list_accrual_schedules:          'reports:read',
  nonox_list_deadlines:                  'reports:read',
  // Dimensions (kostnadsställe/projekt) registry: dimensions:read, which
  // reports:read and invoices:read include; the staged value-create is a
  // bookkeeping write (dimensions PR3).
  nonox_list_dimensions:                 'dimensions:read',
  nonox_list_dimension_values:           'dimensions:read',
  nonox_create_dimension_value:          'bookkeeping:write',
  // Operation registry, wave 4: Peppol, årsredovisning, IB, AP actions.
  nonox_get_invoice_peppol_readiness: 'invoices:read',
  nonox_send_invoice_peppol: 'invoices:write',
  nonox_list_invoice_peppol_deliveries: 'invoices:read',
  nonox_get_peppol_registration: 'companies:read',
  nonox_register_peppol_participant: 'companies:write',
  nonox_request_peppol_access: 'companies:write',
  nonox_update_arsredovisning_narrative: 'bookkeeping:write',
  nonox_update_arsredovisning_compliance: 'bookkeeping:write',
  nonox_create_arsredovisning_version: 'bookkeeping:write',
  nonox_file_arsredovisning: 'bookkeeping:write',
  nonox_add_arsredovisning_signature: 'bookkeeping:write',
  nonox_remove_arsredovisning_signature: 'bookkeeping:write',
  nonox_list_arsredovisning_signatories: 'reports:read',
  nonox_validate_arsredovisning_ixbrl: 'reports:read',
  nonox_get_arsredovisning_status: 'reports:read',
  nonox_set_opening_balances_manual: 'bookkeeping:write',
  nonox_correct_opening_balances: 'bookkeeping:write',
  nonox_preview_opening_balance_split: 'reports:read',
  nonox_split_opening_balances_per_project: 'bookkeeping:write',
  nonox_list_pos_connections: 'transactions:read',
  nonox_list_pos_venues: 'transactions:read',
  nonox_connect_pos_venue: 'companies:write',
  nonox_disconnect_pos_connection: 'companies:write',
  nonox_update_pos_settings: 'companies:write',
  nonox_list_pos_sales_days: 'transactions:read',
  nonox_get_pos_sales_day: 'transactions:read',
  nonox_book_pos_sales_day: 'bookkeeping:write',
  nonox_get_pos_clearing_balance: 'transactions:read',
  nonox_list_webshop_orders: 'transactions:read',
  nonox_get_webshop_order: 'transactions:read',
  nonox_book_webshop_order: 'bookkeeping:write',
  nonox_book_webshop_day: 'bookkeeping:write',
  nonox_get_oss_underlag: 'reports:read',
  // Dröjsmålsränta per customer invoice (lib/operations/late-payment-interest.ts).
  nonox_get_late_payment_interest: 'invoices:read',
  nonox_list_spend_connections: 'transactions:read',
  nonox_disconnect_spend_connection: 'companies:write',
  nonox_update_spend_settings: 'companies:write',
  nonox_list_spend_items: 'transactions:read',
  nonox_get_spend_item: 'transactions:read',
  nonox_book_spend_item: 'bookkeeping:write',
  nonox_book_spend_items: 'bookkeeping:write',
  // Collections (served while COLLECTIONS_ENABLED is set).
  nonox_list_collection_candidates: 'invoices:read',
  nonox_get_collection_case: 'invoices:read',
  nonox_send_invoice_to_collection: 'invoices:write',
  nonox_collection_case_action: 'invoices:write',
  nonox_list_collection_settlements: 'invoices:read',
  nonox_book_collected_payment: 'invoices:write',
  nonox_book_collection_settlement: 'bookkeeping:write',
  // Kundförlust (served while CUSTOMER_LOSS_ENABLED is set).
  nonox_record_customer_loss: 'invoices:write',
  // Riksbanken's SEK rate for a currency on a date (lib/operations/exchange-rates.ts).
  nonox_get_exchange_rate: 'reports:read',
  nonox_list_inventory_counts: 'reports:read',
  nonox_get_inventory_count: 'reports:read',
  nonox_save_inventory_count: 'bookkeeping:write',
  nonox_book_inventory_count: 'bookkeeping:write',
  // Kvittning (served while COUNTERPARTY_SETOFF_ENABLED is set).
  nonox_get_counterparty_balance: 'reports:read',
  nonox_book_counterparty_setoff: 'invoices:write',
  nonox_delete_supplier_invoice: 'suppliers:write',
  nonox_uncredit_supplier_invoice: 'suppliers:write',
  nonox_update_supplier_invoice: 'suppliers:write',
  nonox_update_supplier_invoice_item_account: 'suppliers:write',
  nonox_change_supplier_invoice_supplier: 'suppliers:write',
  nonox_agi_validate_huvuduppgift: 'compliance:read',
  // Operation registry, wave 3: documents, transactions, rättelse, filing.
  nonox_delete_document: 'documents:write',
  nonox_strike_document_link: 'documents:write',
  nonox_set_document_type: 'documents:write',
  nonox_detach_document_from_transaction: 'transactions:write',
  nonox_delete_inbox_item: 'documents:write',
  nonox_unmatch_inbox_item_transaction: 'documents:write',
  nonox_set_inbox_purchase_category: 'documents:write',
  nonox_undo_bank_import: 'transactions:write',
  nonox_correct_entry_metadata: 'bookkeeping:write',
  nonox_correct_entry_lines: 'bookkeeping:write',
  nonox_replan_accrual_schedule: 'bookkeeping:write',
  nonox_create_accrual_schedule: 'bookkeeping:write',
  nonox_cancel_accrual_schedule: 'bookkeeping:write',
  // K3 (lib/operations/k3.ts)
  nonox_post_asset_value_adjustment: 'bookkeeping:write',
  nonox_replace_asset_component: 'bookkeeping:write',
  nonox_set_asset_tax_plan: 'bookkeeping:write',
  nonox_split_asset_at_k3_transition: 'bookkeeping:write',
  nonox_set_deferred_tax_inputs: 'bookkeeping:write',
  nonox_set_development_model: 'companies:write',
  nonox_get_k3_transition: 'reports:read',
  nonox_start_k3_transition: 'bookkeeping:write',
  nonox_update_k3_transition: 'bookkeeping:write',
  nonox_delete_k3_transition: 'bookkeeping:write',
  nonox_commit_k3_transition: 'bookkeeping:write',
  nonox_redate_entry: 'bookkeeping:write',
  nonox_mark_no_document_required: 'bookkeeping:write',
  nonox_mark_no_document_required_by_filter: 'bookkeeping:write',
  nonox_get_rattelse_log: 'reports:read',
  nonox_get_ink2_declaration: 'reports:read',
  nonox_get_ink3_underlag: 'reports:read',
  nonox_get_ne_bilaga: 'reports:read',
  nonox_get_periodisk_sammanstallning: 'reports:read',
  nonox_get_cash_flow_statement: 'reports:read',
  nonox_get_behandlingshistorik: 'reports:read',
  nonox_get_bokslutsbilagor: 'reports:read',
  nonox_get_forenklat_arsbokslut: 'reports:read',
  nonox_list_measures: 'reports:read',
  nonox_get_measure: 'reports:read',
  nonox_explain_measure: 'reports:read',
  nonox_list_unexplained: 'reports:read',
  nonox_get_unexplained: 'reports:read',
  nonox_explain_unexplained: 'reports:read',
  nonox_get_vat_settlement_proposal: 'reports:read',
  nonox_book_vat_settlement: 'bookkeeping:write',
  nonox_mark_vat_period_filed: 'bookkeeping:write',
  nonox_unmark_vat_period_filed: 'bookkeeping:write',
  nonox_mark_vat_check_reviewed: 'bookkeeping:write',
  nonox_acknowledge_opening_balance_review: 'bookkeeping:write',
  nonox_mark_not_momsredovisning: 'bookkeeping:write',
  nonox_withdraw_not_momsredovisning: 'bookkeeping:write',
  nonox_mark_agi_period_filed: 'payroll:write',
  nonox_complete_deadline: 'bookkeeping:write',
  // Remove a deadline from the list (lib/deadlines/removal.ts), the scope of ticking one off.
  nonox_delete_deadline: 'bookkeeping:write',
  // Add a deadline by hand (lib/deadlines/creation.ts), the scope of ticking one off.
  nonox_create_deadline: 'bookkeeping:write',
  // Rename, pause, resume or always review a learned booking rule (lib/operations/counterparty-templates.ts).
  nonox_rename_counterparty_template: 'bookkeeping:write',
  nonox_update_counterparty_template: 'bookkeeping:write',
  // Operation registry, wave 2: booking, payment files, utlägg, payroll.
  nonox_send_payslips: 'payroll:write',
  nonox_revert_salary_run: 'payroll:write',
  // Approval without booking (lib/operations/salary-run-lifecycle.ts).
  nonox_approve_salary_run: 'payroll:write',
  nonox_unapprove_salary_run: 'payroll:write',
  nonox_attach_salary_expense_claims: 'payroll:write',
  // Payroll over MCP, run structure (lib/operations/salary-run-structure.ts).
  nonox_list_salary_runs: 'payroll:read',
  nonox_add_salary_run_employee: 'payroll:write',
  nonox_remove_salary_run_employee: 'payroll:write',
  nonox_add_payslip_line: 'payroll:write',
  nonox_delete_payslip_line: 'payroll:write',
  nonox_correct_salary_run: 'payroll:write',
  nonox_mark_salary_run_paid: 'payroll:write',
  // The review step's adjustment of skatt and avgifter (lib/operations/salary-run-adjustment.ts).
  nonox_set_payslip_adjustment: 'payroll:write',
  // A salary run's net pay as draft bank payments (lib/operations/salary-run-bank-payment.ts).
  nonox_prepare_salary_payments: 'payroll:write',
  nonox_list_salary_payment_files: 'payroll:read',
  // Fora's monthly report, summary only (lib/operations/salary-fora-report.ts).
  nonox_get_fora_report: 'payroll:read',
  // Payroll over MCP, employee setup (lib/operations/salary-employee-setup.ts).
  nonox_list_worked_days: 'payroll:read',
  nonox_set_worked_days: 'payroll:write',
  nonox_delete_worked_days: 'payroll:write',
  nonox_list_employee_benefits: 'payroll:read',
  nonox_add_employee_benefit: 'payroll:write',
  nonox_update_employee_benefit: 'payroll:write',
  nonox_delete_employee_benefit: 'payroll:write',
  nonox_list_employee_recurring_lines: 'payroll:read',
  nonox_add_employee_recurring_line: 'payroll:write',
  nonox_update_employee_recurring_line: 'payroll:write',
  nonox_list_salary_pay_types: 'payroll:read',
  nonox_create_salary_pay_type: 'payroll:write',
  nonox_update_salary_pay_type: 'payroll:write',
  // The pay-input register (lib/operations/salary-pay-inputs.ts).
  nonox_list_pay_inputs: 'payroll:read',
  nonox_set_pay_inputs: 'payroll:write',
  nonox_delete_pay_inputs: 'payroll:write',
  nonox_delete_employee_recurring_line: 'payroll:write',
  nonox_delete_employee: 'payroll:write',
  nonox_preview_supplier_payment_batch: 'suppliers:read',
  nonox_list_supplier_payment_batches: 'suppliers:read',
  nonox_get_supplier_payment_batch: 'suppliers:read',
  nonox_create_supplier_payment_batch: 'suppliers:write',
  nonox_cancel_supplier_payment_batch: 'suppliers:write',
  nonox_list_payment_orders: 'suppliers:read',
  nonox_get_payment_order: 'suppliers:read',
  nonox_get_payments_availability: 'suppliers:read',
  nonox_get_payments_usage: 'suppliers:read',
  nonox_get_payments_verification: 'suppliers:read',
  nonox_prepare_payments: 'suppliers:write',
  nonox_cancel_payment_order: 'suppliers:write',
  // An agent's approval of drafts to accounts paid before (lib/operations/payment-orders.ts).
  nonox_approve_payment_orders: 'suppliers:write',
  // A person's approval of drafts to an account nobody confirmed: stages it for
  // a person (web UI or BankID link only), like nonox_confirm_supplier_payee.
  nonox_request_payment_approval: 'suppliers:write',
  nonox_get_payments_signing_link: 'suppliers:read',
  nonox_request_payment_signature: 'suppliers:write',
  // BankID document signing (lib/operations/signing-requests.ts).
  nonox_request_signature: 'documents:write',
  nonox_list_signing_requests: 'documents:read',
  nonox_get_signing_request: 'documents:read',
  nonox_remind_signer: 'documents:write',
  nonox_request_arsredovisning_signatures: 'bookkeeping:write',
  // Bolaget registers: aktiebok, share classes, roles, firmateckning, verkliga huvudmän (lib/operations/bolaget.ts).
  nonox_get_share_register: 'companies:read',
  nonox_list_share_events: 'companies:read',
  nonox_register_share_event: 'companies:write',
  nonox_create_share_class: 'companies:write',
  nonox_update_share_class: 'companies:write',
  nonox_list_company_roles: 'companies:read',
  nonox_add_company_role: 'companies:write',
  nonox_end_company_role: 'companies:write',
  nonox_correct_company_role: 'companies:write',
  nonox_remove_company_role: 'companies:write',
  nonox_set_signatory_rule: 'companies:write',
  nonox_get_beneficial_owners: 'companies:read',
  nonox_confirm_beneficial_owners: 'companies:write',
  // Bolaget capital events: dividends, KU31 status, tillskott, emissions (lib/operations/bolaget-capital.ts).
  nonox_get_capital_events: 'companies:read',
  nonox_get_ku31_status: 'companies:read',
  nonox_create_dividend: 'companies:write',
  nonox_book_dividend: 'bookkeeping:write',
  nonox_pay_dividend: 'bookkeeping:write',
  nonox_cancel_dividend: 'bookkeeping:write',
  nonox_record_ledger_dividend: 'companies:write',
  nonox_create_shareholder_contribution: 'bookkeeping:write',
  nonox_create_capital_change: 'companies:write',
  nonox_book_capital_change: 'bookkeeping:write',
  // Bolaget owner tax: K10 underlag, owner loans, KU20 status (lib/operations/bolaget-owner-tax.ts).
  nonox_get_k10_underlag: 'payroll:read',
  nonox_get_owner_loans: 'companies:read',
  nonox_get_ku20_status: 'companies:read',
  nonox_set_k10_owner_inputs: 'companies:write',
  nonox_create_owner_loan: 'companies:write',
  nonox_update_owner_loan: 'companies:write',
  nonox_set_owner_loan_interest: 'companies:write',
  // Bolaget meetings and minutes (lib/operations/corporate-meetings.ts).
  nonox_list_corporate_meetings: 'companies:read',
  nonox_get_corporate_meeting: 'companies:read',
  nonox_create_corporate_meeting: 'companies:write',
  nonox_update_corporate_meeting: 'companies:write',
  nonox_record_corporate_decision: 'companies:write',
  nonox_hold_corporate_meeting: 'companies:write',
  // Commitments and holdings (lib/operations/commitments.ts, Bolaget rollout).
  nonox_list_agreements: 'companies:read',
  nonox_list_agreement_obligations: 'companies:read',
  nonox_create_agreement: 'companies:write',
  nonox_update_agreement: 'companies:write',
  nonox_end_agreement: 'companies:write',
  nonox_list_securities: 'companies:read',
  nonox_create_security: 'companies:write',
  nonox_update_security: 'companies:write',
  nonox_list_group_links: 'companies:read',
  nonox_create_group_link: 'companies:write',
  nonox_update_group_link: 'companies:write',
  // The attest policy for supplier invoices (lib/operations/supplier-invoice-attest.ts).
  nonox_get_attest_policy: 'suppliers:read',
  nonox_get_supplier_invoice_attestations: 'suppliers:read',
  // Changed supplier bank details: stages a person's approval (web UI only).
  nonox_confirm_supplier_payee: 'suppliers:write',
  // Bankgiro Lookup (lib/operations/bankgiro-lookup.ts): the registered name
  // behind a payee's giro, and the company's own registered giro numbers.
  nonox_lookup_bankgiro_creditor: 'suppliers:read',
  nonox_list_company_giro_numbers: 'companies:read',
  // Bank reading through Open Payments (lib/operations/bank-feed.ts): the
  // reads and the signatory link; the BankID act itself has no tool.
  nonox_list_bank_feed_banks: 'transactions:read',
  nonox_get_bank_feed_bank: 'transactions:read',
  nonox_bank_feed_overview: 'transactions:read',
  nonox_bank_feed_switch_progress: 'transactions:read',
  nonox_bank_feed_connect_link: 'transactions:bank_invite',
  nonox_book_invoice: 'invoices:write',
  nonox_bulk_book_invoices: 'invoices:write',
  nonox_book_supplier_invoice: 'suppliers:write',
  nonox_list_expense_claims: 'suppliers:read',
  nonox_get_expense_claim: 'suppliers:read',
  nonox_create_expense_claim: 'suppliers:write',
  nonox_delete_expense_claim: 'suppliers:write',
  nonox_record_expense_payout: 'suppliers:write',
  nonox_match_expense_payout: 'transactions:write',
  // Operation registry, wave 1: setup capabilities.
  nonox_create_cash_account: 'companies:write',
  nonox_update_cash_account: 'companies:write',
  nonox_set_primary_cash_account: 'companies:write',
  nonox_set_invoice_payee_default: 'companies:write',
  nonox_change_bank_ledgers: 'companies:write',
  nonox_create_fiscal_period: 'bookkeeping:write',
  nonox_update_fiscal_period: 'bookkeeping:write',
  nonox_close_fiscal_period_external: 'bookkeeping:write',
  nonox_reopen_fiscal_period_external: 'bookkeeping:write',
  nonox_delete_fiscal_period: 'bookkeeping:write',
  nonox_delete_account: 'bookkeeping:write',
  nonox_activate_accounts: 'bookkeeping:write',
  nonox_deactivate_accounts: 'bookkeeping:write',
  nonox_set_oss_account_countries: 'bookkeeping:write',
  nonox_update_company_tax_profile: 'companies:write',
  nonox_update_bookkeeping_lock: 'companies:write',
  nonox_create_dimension:                'bookkeeping:write',
  nonox_update_dimension:                'bookkeeping:write',
  nonox_delete_dimension:                'bookkeeping:write',
  // Account dimension rules (operations dimension-rules.*).
  nonox_list_dimension_rules:            'reports:read',
  nonox_create_dimension_rule:           'bookkeeping:write',
  nonox_update_dimension_rule:           'bookkeeping:write',
  nonox_delete_dimension_rule:           'bookkeeping:write',
  // Budgets (operations budgets.* and reports.budget-vs-actual, nonox#134).
  nonox_list_budgets:                    'reports:read',
  nonox_get_budget:                      'reports:read',
  nonox_budget_vs_actual:                'reports:read',
  nonox_create_budget:                   'bookkeeping:write',
  nonox_update_budget:                   'bookkeeping:write',
  nonox_delete_budget:                   'bookkeeping:write',
  nonox_upsert_budget_lines:             'bookkeeping:write',
  nonox_copy_actuals_to_budget:          'bookkeeping:write',
  nonox_spread_budget:                   'bookkeeping:write',
  // Retag history of posted lines (operation dimensions.retag-log).
  nonox_list_dimension_retag_log:        'reports:read',
  nonox_get_dimension_pnl:               'reports:read',
  // Resultat across two dimensions (operations reports.dimension-cross*, nonox#133).
  nonox_get_dimension_cross:             'reports:read',
  nonox_get_dimension_cross_lines:       'reports:read',
  // Staged bulk retag of posted-line dimensions (dimensions PR6).
  nonox_tag_journal_lines:               'bookkeeping:write',
  // Document inbox
  nonox_create_document_upload:          'transactions:write',
  nonox_complete_document_upload:        'transactions:write',
  nonox_upload_document:                 'transactions:write',
  nonox_list_inbox_items:                'transactions:read',
  nonox_get_inbox_item:                  'transactions:read',
  // The received-mail history, the Inkorg's Inkomna mejl panel (operation inbox-items.list-inbound-mail).
  nonox_list_inbound_mail:               'documents:read',
  // The purchase-category taxonomy inbox items read as purchase_category.
  nonox_list_purchase_categories:        'transactions:read',
  nonox_list_unmatched_documents:        'transactions:read',
  nonox_get_document_content:            'transactions:read',
  // Arkiv: the record behind documents, agreements and facts (reads), and
  // a staged fact proposal (write).
  nonox_search_records:                  'documents:read',
  nonox_get_record:                      'documents:read',
  nonox_get_record_links:                'documents:read',
  nonox_get_fact_history:                'documents:read',
  nonox_get_source:                      'documents:read',
  nonox_list_records:                    'documents:read',
  nonox_read_document:                   'documents:read',
  nonox_ask_document:                    'documents:read',
  nonox_resolve_missing:                 'agent:write',
  nonox_get_neighbourhood:               'documents:read',
  nonox_propose_fact:                    'agent:write',
  nonox_attach_document_to_transaction:  'transactions:write',
  nonox_link_document_to_voucher:        'bookkeeping:write',
  nonox_link_documents_to_vouchers:      'bookkeeping:write',
  // Körjournal (mileage): trip log reads/writes are payroll surface
  // (milersättning, 7331); booking the verifikat is a journal write.
  nonox_list_mileage_trips:              'payroll:read',
  nonox_log_mileage_trip:                'payroll:write',
  nonox_book_mileage_period:             'bookkeeping:write',
  // Payroll
  nonox_list_employees:                  'payroll:read',
  nonox_get_salary_run:                  'payroll:read',
  nonox_get_salary_journal:              'payroll:read',
  nonox_create_salary_run:               'payroll:write',
  nonox_calculate_salary_run:            'payroll:write',
  nonox_book_salary_run:                 'payroll:write',
  nonox_generate_agi:                    'payroll:write',
  // Payroll gap-closure: reads + staged writes (1.6-1.8, 2.4)
  nonox_get_employee:                    'payroll:read',
  nonox_get_payslip:                     'payroll:read',
  nonox_list_absence:                    'payroll:read',
  nonox_update_payslip_line:             'payroll:write',
  nonox_set_run_salary:                  'payroll:write',
  nonox_update_salary_run:               'payroll:write',
  nonox_register_absence:                'payroll:write',
  nonox_delete_absence:                  'payroll:write',
  nonox_create_employee:                 'payroll:write',
  nonox_update_employee:                 'payroll:write',
  nonox_set_employee_opening_balances:   'payroll:write',
  nonox_get_vacation_balance:            'payroll:read',
  nonox_close_vacation_year:             'payroll:write',
  // Bookkeeping write (Stream 1 Phase 1): high-risk, always staged
  nonox_close_period:                    'bookkeeping:write',
  nonox_lock_period:                     'bookkeeping:write',
  nonox_unlock_period:                   'bookkeeping:write',
  nonox_run_year_end:                    'bookkeeping:write',
  nonox_post_kontantmetod_cutoff:        'bookkeeping:write',
  nonox_year_end_readiness:              'reports:read',
  nonox_set_opening_balances:            'bookkeeping:write',
  nonox_run_currency_revaluation:        'bookkeeping:write',
  nonox_explain_voucher_gap:             'bookkeeping:write',
  nonox_list_voucher_gaps:               'reports:read',
  // Transaction reversal (medium-risk)
  nonox_uncategorize_transaction:        'transactions:write',
  // SIE export (read-only) + import (write)
  nonox_export_sie:                      'reports:read',
  nonox_audit_package:                   'reports:read',
  nonox_import_sie:                      'bookkeeping:write',
  nonox_sie_import_status:              'reports:read',
  // Preflight is analysis, not a ledger write, and the byte-exact upload URL
  // only stages a file for it (documents bucket, 50 MB cap, two-hour TTL,
  // per-company pending prefix). A read key can therefore check a file
  // before anyone holds a write key; the ledger write stays the staged
  // nonox_import_sie (an agent evaluation, 2026-09-16).
  nonox_sie_preflight:                   'reports:read',
  nonox_create_sie_upload:               'reports:read',
  // Rot/rut begäran om utbetalning (records a payout request on generate)
  nonox_generate_rot_rut_file:           'invoices:write',
  // Supplier CRUD
  nonox_create_supplier:                 'suppliers:write',
  nonox_update_supplier:                 'suppliers:write',
  nonox_archive_supplier:                'suppliers:write',
  // Supplier invoice lifecycle
  nonox_approve_supplier_invoice:        'suppliers:write',
  nonox_credit_supplier_invoice:         'suppliers:write',
  nonox_create_supplier_invoice_from_inbox: 'suppliers:write',
  nonox_set_inbox_extracted_data:        'suppliers:write',
  // A supplier invoice already booked elsewhere (SIE) into the leverantörsreskontra: stages, books nothing
  nonox_register_booked_supplier_invoice: 'suppliers:write',
  // Supplier invoice payment via existing verifikat (no new bokföring)
  nonox_find_voucher_candidates_for_supplier_invoice: 'suppliers:read',
  nonox_link_supplier_invoice_to_voucher: 'suppliers:write',
  // Invoice conversion + crediting
  nonox_convert_invoice:                 'invoices:write',
  nonox_set_quote_status:                'invoices:write',
  nonox_cancel_quote_or_proforma:        'invoices:write',
  nonox_credit_invoice:                  'invoices:write',
  nonox_link_credit_note_to_invoice:     'invoices:write',
  // Phase 4: arbitrary-line bookkeeping primitives (high-risk, always staged)
  nonox_create_voucher:                  'bookkeeping:write',
  nonox_correct_entry:                   'bookkeeping:write',
  nonox_reverse_journal_entry:           'bookkeeping:write',
  // Agent surface (Phase 6 MCP parity): briefing tool exposes company-specific
  // profile + memory so it's scoped; nonox_list_skills / nonox_load_skill
  // keep public discovery unscoped. The dispatcher gates own/ bodies, and
  // list_skills adds private company skills only with agent:read.
  nonox_get_agent_briefing:              'agent:read',
  nonox_get_task:                        'agent:read',
  // Writes nothing in the company and mails only the connection's own user:
  // whoever may start a routine (nonox_get_task) may have its summary mailed.
  nonox_email_summary:                   'agent:read',
  // Agent memory write (previously UNMAPPED → callable by any key). Mapping to
  // agent:write; existing non-revoked keys are grandfathered in the
  // 20260619140000 migration so this does not regress them.
  nonox_remember_fact:                   'agent:write',
  nonox_forget_fact:                     'agent:write',
  // The question list (lib/questions): filing, closing and linking a staged
  // operation to a question write no räkenskapsinformation; the list is read
  // with the briefing's scope.
  nonox_ask_question:                    'agent:write',
  nonox_close_question:                  'agent:write',
  nonox_link_question_operation:         'agent:write',
  nonox_list_questions:                  'agent:read',
  nonox_create_skill:                    'agent:write',
  // Pending operations approval (mirrors the /pending web UI)
  nonox_list_pending_operations:         'pending_operations:read',
  nonox_approve_pending_operation:       'pending_operations:approve',
  nonox_approve_from_view:               'pending_operations:approve',
  nonox_reject_pending_operation:        'pending_operations:approve',
  // Skatteverket filing (PR5). Reads are compliance:read (status of moms/AGI);
  // the two submit tools require the opt-in skatteverket:write staging scope.
  nonox_vat_declaration_validate:        'compliance:read',
  nonox_vat_declaration_status:          'compliance:read',
  nonox_agi_status:                      'compliance:read',
  nonox_vat_declaration_submit:          'skatteverket:write',
  nonox_agi_submit:                      'skatteverket:write',

  // ── Audit retrofit (agent-native audit P0: unmapped = default-allow) ──
  // These tools shipped without a scope mapping, making them callable by ANY
  // authenticated key. Mapping them is accept-the-break by decision
  // (2026-07-13): keys that relied on the default-allow hole lose access
  // until granted the proper scope. Release-note callout required for the
  // four WRITES below.
  nonox_link_invoice_to_voucher:              'invoices:write',
  nonox_undo_sie_import:                      'bookkeeping:write',
  nonox_post_annual_depreciation:             'bookkeeping:write',
  nonox_import_rot_rut_beslut:                'invoices:write',
  // Rot/rut begäran history (status, beslut, settlement, refused share)
  nonox_list_rot_rut_payout_requests:         'invoices:read',
  // Skatteverkets utbetalning: bank row booked against its begäran (stages)
  nonox_settle_rot_rut_payout:                'transactions:write',
  // Existing payout verifikat linked to its begäran (stages, books nothing)
  nonox_link_rot_rut_payout_voucher:          'invoices:write',
  // Anläggningsregister: reads ride reports:read (register data feeds the
  // depreciation proposal); writes are bookkeeping:write like the posting.
  nonox_list_assets:                          'reports:read',
  nonox_get_asset:                            'reports:read',
  nonox_create_asset:                         'bookkeeping:write',
  nonox_update_asset:                         'bookkeeping:write',
  nonox_dispose_asset:                        'bookkeeping:write',
  nonox_delete_asset:                         'bookkeeping:write',
  nonox_list_verifikat_without_documents:     'transactions:read',
  nonox_receipt_hunt_worklist:                'transactions:read',
  nonox_find_voucher_candidates_for_invoice:  'invoices:read',
  nonox_propose_dispositioner:                'reports:read',
  nonox_propose_accruals:                     'reports:read',
  nonox_propose_annual_depreciation:          'reports:read',
  nonox_preview_arsredovisning:               'reports:read',
  nonox_validate_arsredovisning:              'reports:read',
  nonox_list_arsredovisning_versions:         'reports:read',
  nonox_get_arsredovisning_filing_status:     'reports:read',
  nonox_get_arsredovisning_files:             'reports:read',
  nonox_preview_ef_declaration:               'reports:read',
  // The underskottsregister, IL 40 kap. (lib/operations/tax-loss-carryforwards.ts).
  nonox_list_tax_loss_carryforwards:          'reports:read',
  nonox_get_tax_loss_carryforward:            'reports:read',
  nonox_save_tax_loss_carryforward:           'bookkeeping:write',
}

/**
 * The tools that deliberately need no scope (available to any authenticated
 * key). Discovery, static skill bodies and the feedback channel stay open so
 * an agent can orient itself before its key's scopes are known; private skill
 * bodies are gated at dispatch. The two bridges carry no data of their own:
 * the dispatcher checks the scope of the tool they name.
 */
export const UNSCOPED_TOOLS: ReadonlySet<string> = new Set([
  'nonox_search_tools',
  'nonox_list_skills',
  'nonox_load_skill',
  'nonox_feedback',
  'nonox_call_tool',
  'nonox_stage_tool',
  // The stager takes its own staged operation back. Ownership is the gate
  // (lib/pending-operations/withdraw.ts): the operation must carry the
  // calling key as its stager, which proves the write scope it staged with.
  // No single scope fits, and pending_operations:approve must not be needed.
  'nonox_withdraw_pending_operation',
])

/**
 * A scope a call needs on top of its TOOL_SCOPE_MAP entry, decided by the
 * call's arguments. nonox_get_party reads a customer's party under
 * customers:read; through supplier_id, or a bare party_id that may be a
 * supplier's, it also needs suppliers:read.
 */
export function argumentScopeFor(toolName: string, args: Record<string, unknown>): ApiKeyScope | null {
  if (toolName === 'nonox_get_party') {
    const given = (key: string) => typeof args[key] === 'string' && (args[key] as string).trim() !== ''
    return given('supplier_id') || given('party_id') ? 'suppliers:read' : null
  }
  if (toolName === 'nonox_get_record') {
    const kind = typeof args.record_ref === 'string' ? args.record_ref.trim().split(':')[0] : ''
    return RECORD_KIND_SCOPES[kind] ?? null
  }
  return null
}

/**
 * nonox_get_record opens a ledger record only under the scope of the tool
 * that reads it on its own: a documents:read key must not read a bank row or
 * an invoice through the archive. The kind is the record_ref prefix, which
 * these kinds require (a bare uuid resolves the archive kinds only).
 */
const RECORD_KIND_SCOPES: Record<string, ApiKeyScope> = {
  transaction: 'transactions:read',
  invoice: 'invoices:read',
  supplier_invoice: 'suppliers:read',
  skattekonto_transaction: 'reconciliation:read',
}

/**
 * The part of a nonox_get_record answer a kind serves only under a further
 * scope, while the rest stays under documents:read. A journal_entry's lines,
 * status and correction history are the ledger, read under the scope of
 * nonox_query_journal; its header and documents are not. The tool reads the
 * key's scopes from the dispatcher's __keyScopes and answers without the part
 * when they are missing (a call the dispatcher did not make), as
 * nonox_propose_accruals does for payroll detail.
 */
export const RECORD_KIND_DETAIL_SCOPES: Readonly<Record<string, ApiKeyScope>> = {
  journal_entry: 'reports:read',
}

/**
 * Number of MCP tools gated by each scope, derived from TOOL_SCOPE_MAP at
 * module load. 0 means the scope only gates REST endpoints. Never hand-write
 * these numbers into labels: they drift the moment a tool is added.
 */
export const TOOL_COUNT_BY_SCOPE: Readonly<Record<ApiKeyScope, number>> = (() => {
  const counts = Object.fromEntries(ALL_SCOPES.map((s) => [s, 0])) as Record<ApiKeyScope, number>
  for (const scope of Object.values(TOOL_SCOPE_MAP)) counts[scope] += 1
  return counts
})()
