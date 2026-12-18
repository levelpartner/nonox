/**
 * Recommended tool loadouts per workflow, surfaced by nonox_get_agent_briefing
 * as `recommended_tools`.
 *
 * Why: client harnesses with deferred tool loading (Claude Code ToolSearch,
 * claude.ai connector search) otherwise burn 4-6 round-trips discovering tools
 * cluster by cluster before any work happens. Each loadout names the exact
 * registry tools a workflow needs, ordered by typical call sequence, so a
 * harness that supports batch selection (ToolSearch select:a,b,c) loads the
 * whole cluster in ONE call, and connector agents stop guessing search
 * keywords.
 *
 * Drift protection (same spirit as deriveToolMeta): the loadouts are validated
 * against the real tool registry and the workflow-skill registry via
 * assertRecommendedLoadoutsValid(), called at module init in server.ts right
 * after the tools array is defined. A loadout naming a tool or skill that does
 * not exist fails module load, and therefore every test that imports the
 * server. __tests__/agent-briefing.test.ts additionally pins the check.
 *
 * The list is static per issue #1098: the briefing does not currently query
 * workflow state (unbooked counts, open periods), so gating inclusion on state
 * would mean new reads in the hot bootstrap path. Every loadout is returned
 * for every company; applicability is the agent's judgment call.
 */
import { scopeSatisfied, type ApiKeyScope } from '@/lib/auth/scope-catalog'
import { workflowSkills } from './skills'
import {
  SEARCH_ONLY_READ_NOTE,
  SEARCH_ONLY_STAGED_NOTE,
  SEARCH_ONLY_WRITE_NOTE,
  type ToolCallableVia,
} from './tool-reach'

export interface WorkflowLoadout {
  /** Stable snake_case workflow key (e.g. "categorize_month"). */
  workflow: string
  /** One-line English description of what the workflow accomplishes. */
  description: string
  /** Workflow-skill slug: pass to nonox_load_skill for the full playbook. */
  skill: string
  /** Exact registry tool names, ordered by typical call sequence. */
  tools: readonly string[]
}

export const RECOMMENDED_WORKFLOW_LOADOUTS: readonly WorkflowLoadout[] = [
  {
    workflow: 'categorize_month',
    description: 'Categorize and book a month of bank transactions.',
    // bookkeep is the skill whose job this is (#2982); bank-reconciliation is
    // the avstämning playbook and hands categorizing back to bookkeep (agent
    // feedback seq 841832).
    skill: 'bookkeep',
    tools: [
      'nonox_list_uncategorized_transactions',
      'nonox_suggest_categories',
      // Underlag already in NoNox, read before proposing a kontering.
      'nonox_list_unmatched_documents',
      'nonox_get_document_content',
      'nonox_categorize_transaction',
      'nonox_match_transaction_to_invoice',
      // Same-day samlingsverifikat, or one row split over several accounts.
      'nonox_bulk_book_transactions',
      // Stages the underlag link next to the booking it backs.
      'nonox_attach_document_to_transaction',
      // For transactions whose affärshändelse is already booked on an existing
      // verifikat: links without creating new bookkeeping. Categorizing such a
      // transaction would double-book it.
      'nonox_link_transaction_to_journal_entry',
      // Rows that are not business events (PSD2 ghost rows, duplicates):
      // ignore writes no verifikat and is allowed in a locked period, the
      // answer to TX_CATEGORIZE_PRIVATE_PERIOD_LOCKED (issue #1661).
      'nonox_ignore_transaction',
      // Tagging: check the registry before writing dimensions bags on
      // categorize calls (resolve-don't-select needs real codes/names).
      'nonox_list_dimensions',
      'nonox_load_skill',
      'nonox_approve_pending_operation',
    ],
  },
  {
    workflow: 'close_period',
    description: 'Reconcile, document voucher gaps, and lock a fiscal period.',
    skill: 'month-end-close',
    tools: [
      'nonox_list_fiscal_periods',
      'nonox_list_uncategorized_transactions',
      // Clears non-business rows out of the period without a verifikat; the
      // lock guard counts untriaged rows, ignored ones no longer block it.
      'nonox_ignore_transaction',
      'nonox_get_reconciliation_status',
      // Account-keyed reconciliation: the rows behind the bridge and the
      // staged link (bank accounts and skattekonto alike).
      'nonox_list_reconciliation_items',
      'nonox_reconcile_match',
      'nonox_reconcile_residual',
      'nonox_reconcile_signoff',
      'nonox_list_voucher_gaps',
      'nonox_explain_voucher_gap',
      'nonox_lock_period',
      'nonox_approve_pending_operation',
    ],
  },
  {
    workflow: 'reconcile_month',
    description: 'Reconcile every account with an outside truth (bank accounts, skattekonto) for a month and sign it off.',
    skill: 'reconcile-month',
    tools: [
      'nonox_get_reconciliation_status',
      'nonox_list_reconciliation_items',
      'nonox_reconcile_match',
      'nonox_reconcile_unmatch',
      // Near-miss on a bank account (fee, interest, rounding): link and book
      // the difference in one staged step.
      'nonox_reconcile_residual',
      // Rows with no counterpart: book them (bank side) or link to the
      // verifikat that already holds the affärshändelse.
      'nonox_categorize_transaction',
      'nonox_link_transaction_to_journal_entry',
      // A row that will never be booked (duplicate, noise line): ignore it.
      'nonox_ignore_transaction',
      'nonox_reconcile_signoff',
      'nonox_approve_pending_operation',
    ],
  },
  {
    workflow: 'invoice_run',
    description: 'Create and send customer invoices.',
    skill: 'invoicing-rules',
    tools: [
      'nonox_list_customers',
      // The customer's full record: notes carry its invoicing requirements.
      'nonox_get_customer',
      'nonox_create_customer',
      'nonox_list_articles',
      // Tagging: invoices carry default_dimensions + per-item bags; check the
      // registry before setting them on nonox_create_invoice.
      'nonox_list_dimensions',
      'nonox_create_invoice',
      'nonox_send_invoice',
      'nonox_mark_invoice_as_sent',
      'nonox_approve_pending_operation',
    ],
  },
  {
    workflow: 'vat_declaration',
    description: 'Compute, review, and file the VAT declaration.',
    skill: 'quarterly-vat-review',
    tools: [
      'nonox_get_vat_report',
      'nonox_vat_close_check',
      'nonox_get_general_ledger',
      'nonox_mark_vat_check_reviewed',
      'nonox_get_vat_settlement_proposal',
      'nonox_mark_not_momsredovisning',
      'nonox_book_vat_settlement',
      'nonox_vat_declaration_validate',
      'nonox_vat_declaration_submit',
      'nonox_vat_declaration_status',
      'nonox_approve_pending_operation',
      'nonox_prepare_payments',
    ],
  },
  {
    workflow: 'payroll_month',
    description: 'Run monthly payroll and generate the AGI.',
    skill: 'payroll-monthly',
    tools: [
      'nonox_list_employees',
      'nonox_create_salary_run',
      'nonox_set_run_salary',
      'nonox_calculate_salary_run',
      'nonox_get_salary_run',
      'nonox_book_salary_run',
      'nonox_generate_agi',
      'nonox_approve_pending_operation',
    ],
  },
  {
    workflow: 'receipt_hunt',
    description: 'Find missing underlag in the user\'s own mailbox and stage the links (Kvittojakten).',
    // The harness-neutral slug; the three chat clients load kvittojakten-<client>.
    skill: 'kvittojakten',
    tools: [
      'nonox_list_companies',
      'nonox_call_tool',
      'nonox_receipt_hunt_worklist',
      'nonox_list_unmatched_documents',
      'nonox_create_document_upload',
      'nonox_complete_document_upload',
      'nonox_link_document_to_voucher',
      'nonox_attach_document_to_transaction',
      'nonox_list_pending_operations',
      'nonox_approve_pending_operation',
    ],
  },
]

/**
 * Workflow skills that deliberately have no loadout, each with the reason.
 * Every other workflow skill must be named by a loadout above:
 * __tests__/agent-briefing.test.ts fails a skill that is in neither, so a new
 * workflow skill forces the choice. bookkeep (#2982) shipped without one and
 * categorize_month kept naming bank-reconciliation (agent feedback seq
 * 841832). Analyses (itemKind 'analysis') are not workflows and are exempt.
 */
export const WORKFLOW_SKILLS_WITHOUT_LOADOUT: Readonly<Record<string, string>> = {
  'bank-reconciliation':
    'Avstämning playbook for one bank account: the month is reconcile_month, categorizing is bookkeep (categorize_month).',
  'year-end-close':
    'Yearly and gated: nonox_run_year_end carries nonox_year_end_readiness as its pre-flight.',
  arsredovisning:
    'Yearly, one step at a time: nonox_get_arsredovisning_status names the next tool at every step, so there is no batch to load.',
  'tax-planning': 'Read-only estimates before year-end; nothing to stage or batch-load.',
  'kreditfaktura-process': 'Exception path started from one invoice, not a recurring batch.',
  'customer-onboarding': 'Decision tree for one customer record; invoice_run carries the customer tools.',
  onboarding: 'One-time company setup through the connect_* tools in the default catalog.',
  'start-company': 'One-time formation of a new aktiebolag through one tool, nonox_formation, in the default catalog.',
  'create-skill': "Authors the user's own skill with one tool, nonox_create_skill.",
  'company-facts-import': 'One-time onboarding import through nonox_remember_fact, in the default catalog.',
  'kvittojakten-claude': 'Client variant of kvittojakten, which receipt_hunt names.',
  'kvittojakten-chatgpt': 'Client variant of kvittojakten, which receipt_hunt names.',
  'kvittojakten-grok': 'Client variant of kvittojakten, which receipt_hunt names.',
}

/** What annotateLoadoutTools needs to know about one registry tool. */
export interface RecommendedToolClassification {
  /** Scope the tool requires (TOOL_SCOPE_MAP); null for unscoped tools. */
  required_scope: string | null
  callable_via: ToolCallableVia
}

/** One tool inside a recommended_tools loadout, as the briefing returns it. */
export interface RecommendedToolEntry {
  name: string
  /**
   * false: this API key, on a client that only loads tools/list, cannot
   * invoke the tool. blocked_by + note say why.
   */
  callable: boolean
  blocked_by?: 'scope' | 'catalog'
  note?: string
}

/**
 * Flags every tool of a loadout as callable or not for THIS key and a
 * tools/list-only client, without dropping any: the agent should see what the
 * workflow needs and why a step is out of reach (feedback seq 372962: a key
 * without reconciliation:* scopes was handed the reconcile_month loadout and
 * every call failed on scope; search-only writes in it were reported as
 * missing tools). Callable tools come first, call order preserved within each
 * half, so a harness that batch-loads the head of the list gets only tools
 * that work.
 */
export function annotateLoadoutTools(
  toolNames: readonly string[],
  classify: (toolName: string) => RecommendedToolClassification,
  grantedScopes: ReadonlySet<string>,
): RecommendedToolEntry[] {
  const entries = toolNames.map((name): RecommendedToolEntry => {
    const { required_scope, callable_via } = classify(name)
    // Scope first: it is enforced server-side for every client, so it blocks
    // even a client that can name unlisted tools, and the key owner fixes it.
    // A narrow scope is met by the broader grant including it (invoices:write
    // meets invoices:draft), as hasScope decides at the call.
    if (required_scope && !scopeSatisfied([...grantedScopes], required_scope as ApiKeyScope)) {
      return {
        name,
        callable: false,
        blocked_by: 'scope',
        note: `requires ${required_scope}: not granted to this API key`,
      }
    }
    if (callable_via === 'none') {
      return { name, callable: false, blocked_by: 'catalog', note: SEARCH_ONLY_WRITE_NOTE }
    }
    if (callable_via === 'call_tool') {
      return { name, callable: true, note: SEARCH_ONLY_READ_NOTE }
    }
    if (callable_via === 'stage_tool') {
      return { name, callable: true, note: SEARCH_ONLY_STAGED_NOTE }
    }
    return { name, callable: true }
  })
  return [...entries.filter((e) => e.callable), ...entries.filter((e) => !e.callable)]
}

/**
 * Fails fast when a loadout references a tool or workflow skill that does not
 * exist. Called at module init in server.ts (after the tools array is built)
 * so any rename/removal in the registry breaks the build and the test suite
 * immediately instead of shipping a briefing that recommends phantom tools.
 */
export function assertRecommendedLoadoutsValid(knownToolNames: ReadonlySet<string>): void {
  const knownSkillSlugs = new Set(workflowSkills.map((s) => s.slug))
  const seenWorkflows = new Set<string>()
  for (const loadout of RECOMMENDED_WORKFLOW_LOADOUTS) {
    if (seenWorkflows.has(loadout.workflow)) {
      throw new Error(
        `recommended_tools: duplicate workflow key "${loadout.workflow}" in RECOMMENDED_WORKFLOW_LOADOUTS.`
      )
    }
    seenWorkflows.add(loadout.workflow)
    if (!knownSkillSlugs.has(loadout.skill)) {
      throw new Error(
        `recommended_tools: workflow "${loadout.workflow}" references unknown skill slug "${loadout.skill}". ` +
          'Update RECOMMENDED_WORKFLOW_LOADOUTS in recommended-tools.ts.'
      )
    }
    for (const toolName of loadout.tools) {
      if (!knownToolNames.has(toolName)) {
        throw new Error(
          `recommended_tools: workflow "${loadout.workflow}" references unknown tool "${toolName}". ` +
            'Update RECOMMENDED_WORKFLOW_LOADOUTS in recommended-tools.ts when renaming or removing tools.'
        )
      }
    }
  }
}
