import type { SupabaseClient } from '@supabase/supabase-js'
import type { AiToolDef } from '@/lib/ai'
import { agentToolRegistry } from '@/lib/agent/tools/registry'
import type { AgentActorContext } from '@/lib/agent/tools/types'

/**
 * The read-only tools the single-call assistant may call to answer questions
 * about the ledger (audit Option A: "single-call actions over the existing MCP
 * tool functions"). This is what makes the console behave like an MCP client:
 * the model asks for a report, we run the real tool, feed the JSON back.
 *
 * The list is the read slice of general.help's old tool whitelist: the
 * analytical reports and the lookups across the working set. Write/staging
 * tools (categorize, create_invoice, approve_supplier_invoice, stage_year_end,
 * …) and the memory-write tools (remember/forget) are deliberately absent: the
 * console has no ApprovalCard surface, so it reads and guides only; write
 * actions belong to the page-specific intents where a single entity is in
 * focus and the user expects a staged card.
 *
 * The mcp-server extension registers the tool loader when lib/init loads it,
 * which instrumentation.ts starts at boot and the first lookup waits for
 * (lib/initialized.ts). In a core-only build
 * nothing is registered, so this returns an empty list and the assistant
 * answers from the prompt + snapshot alone: the graceful, correct degradation.
 */
export const LEDGER_READ_TOOLS: readonly string[] = [
  // Reports (the canonical analytical surface)
  'nonox_get_income_statement',
  'nonox_get_balance_sheet',
  'nonox_get_trial_balance',
  'nonox_get_general_ledger',
  'nonox_get_kpi_report',
  'nonox_get_vat_report',
  'nonox_vat_close_check',
  'nonox_get_ar_ledger',
  'nonox_get_supplier_ledger',
  'nonox_get_reconciliation_status',
  'nonox_get_salary_journal',
  'nonox_year_end_readiness',
  // Lookups across the working set
  'nonox_query_journal',
  'nonox_list_uncategorized_transactions',
  'nonox_list_transactions_without_documents',
  'nonox_list_invoices',
  'nonox_list_customers',
  'nonox_list_suppliers',
  'nonox_list_supplier_invoices',
  'nonox_list_accounts',
  'nonox_list_fiscal_periods',
  'nonox_list_employees',
  'nonox_list_inbox_items',
  'nonox_list_unmatched_documents',
  'nonox_list_voucher_gaps',
  'nonox_explain_voucher_gap',
  'nonox_get_counterparty_templates',
]

/**
 * Build the read-only tool defs for one company/user, bound to the same actor
 * context the streaming runtime uses (`agent_chat` + the conversation id, for
 * BFL audit). Each def's execute dispatches the real registered tool.
 */
export async function buildLedgerTools(
  supabase: SupabaseClient,
  companyId: string,
  userId: string,
  conversationId?: string,
  // The support assistant adds the skill readers to the list
  // (lib/agent/support/service.ts); the filter below holds for any list.
  names: readonly string[] = LEDGER_READ_TOOLS,
): Promise<AiToolDef[]> {
  const actor: AgentActorContext = {
    type: 'agent_chat',
    ...(conversationId ? { id: conversationId } : {}),
  }

  return (await agentToolRegistry.getMany([...names]))
    // Belt-and-suspenders on top of the curated whitelist: never expose a tool
    // the registry itself marks writable or destructive, even if it somehow
    // ended up on the list.
    .filter((t) => t.annotations?.readOnlyHint !== false && t.annotations?.destructiveHint !== true)
    .map((t) => ({
      name: t.name,
      description: t.description,
      jsonSchema: t.inputSchema,
      execute: (args: Record<string, unknown>) =>
        t.execute(args, companyId, userId, supabase, actor),
    }))
}
