import type { SupabaseClient } from '@supabase/supabase-js'
import { codedRefusal } from '@/lib/errors/refusal'

const EXTERNAL_LEDGER_REPORTS = new Set([
  'nonox_get_trial_balance','nonox_get_vat_report','nonox_vat_review_widget','nonox_vat_close_check',
  'nonox_get_kpi_report','nonox_get_income_statement','nonox_get_balance_sheet','nonox_get_general_ledger',
  'nonox_get_ar_ledger','nonox_get_supplier_ledger','nonox_get_dimension_pnl','nonox_get_salary_journal',
  'nonox_query_journal','nonox_get_reconciliation_status','nonox_year_end_readiness',
  'nonox_preview_arsredovisning','nonox_validate_arsredovisning',
  // The iXBRL pre-flight builds the live draft from the same books, over MCP
  // and v1 alike (lib/operations/arsredovisning.ts); its v1 id is no reports.* one.
  'nonox_validate_arsredovisning_ixbrl','arsredovisning.validate-ixbrl',
  'nonox_vat_declaration_validate',
  // Stages the momsdeklaration from the same books, and its preview shows
  // their figures to the approver; the approval reads them again under the
  // lease (skatteverket/lib/vat-submit.ts).
  'nonox_vat_declaration_submit',
  // Filing reports served by the operation registry (lib/operations/filing-reports.ts,
  // vat-settlement.ts): the v1 doors hold the lease by their reports.* id.
  'nonox_get_ink2_declaration','nonox_get_ink3_underlag','nonox_get_ne_bilaga','nonox_get_periodisk_sammanstallning',
  'nonox_get_cash_flow_statement','nonox_get_bokslutsbilagor','nonox_get_behandlingshistorik',
  'nonox_get_vat_settlement_proposal',
  'nonox_get_forenklat_arsbokslut',
  // Reports of the registry (filing-reports.ts, budgets.ts) whose v1 doors
  // hold the lease by their reports.* id: the MCP tools read the same books.
  'nonox_get_dimension_cross','nonox_get_dimension_cross_lines','nonox_budget_vs_actual',
  // Defined measures (lib/operations/measures.ts) read the same ledger: the
  // MCP tools by name, the v1 doors by operation id. The list reads nothing.
  'nonox_get_measure','nonox_explain_measure','measures.get','measures.explain',
  // The unexplained queue (lib/operations/unexplained.ts): every door runs the
  // checks over the ledger, the list included.
  'nonox_list_unexplained','nonox_get_unexplained','nonox_explain_unexplained',
  'unexplained.list','unexplained.get','unexplained.explain',
])

/** An external report has no persistent dashboard banner. Hold the complete
 * response, including PDF rendering, behind the same database read lease.
 * Status polling and reference-data reads remain available during recovery.
 */
export function withSIEExternalReport<T>(supabase:SupabaseClient,companyId:string|undefined,
  operation:string,read:()=>Promise<T>):Promise<T> {
  return companyId && (operation.startsWith('reports.') || EXTERNAL_LEDGER_REPORTS.has(operation))
    ? withSIEPeriodRead(supabase,companyId,'report_export',read) : read()
}

/**
 * Why an SIE import cannot be undone right now because of a lock, read-only
 * (sie_undo_lock_refusal, migration 20261005193558, crm#1022): each storno is
 * dated like the voucher it reverses, so a closed or locked fiscal year, or a
 * company lock date on or after the first imported voucher, refuses the undo.
 * The answer is the Swedish sentence request_sie_import_undo would raise,
 * naming the locked range and what to unlock, or null when nothing is locked.
 * For previews and stage-time checks; the undo RPC asks the same question
 * itself when it runs.
 */
export async function readSIEUndoLockRefusal(supabase: SupabaseClient, companyId: string,
  importId: string,
): Promise<string | null> {
  const {data,error} = await supabase.rpc('sie_undo_lock_refusal',{p_company_id:companyId,p_import_id:importId})
  if (error) throw Object.assign(new Error(error.message), { code: error.code })
  return typeof data === 'string' && data ? data : null
}

/**
 * acquire_sie_period_read refuses every report, export and filing of a
 * company while one of its SIE imports is queued, running or stopped mid-way
 * (55000, its sentence prefixed SIE_IMPORT_HOLD, migration 20260913200705).
 * The import doors answer that state SIE_IMPORT_UNFINISHED
 * (lib/import/sie-jobs.ts), so a read does too: its registry sentence and the
 * tool that reads the import, where the generic CONFLICT gave the database's
 * words and no way on.
 */
const READ_HOLD = /^SIE_IMPORT_HOLD\b/
const READ_HOLD_EN = 'An SIE import of the company is not finished: reports, exports and filings of its books wait until it is completed or undone.'

/** Keep a multi-request export/filing outside unfinished imports. */
export async function withSIEPeriodRead<T>(supabase: SupabaseClient, companyId: string,
  purpose: 'sie_export' | 'vat_submission' | 'report_export', read: () => Promise<T>,
): Promise<T> {
  const {data:token,error} = await supabase.rpc('acquire_sie_period_read',{p_company_id:companyId,p_purpose:purpose})
  if (error?.code === '55000' && READ_HOLD.test(error.message)) throw codedRefusal('SIE_IMPORT_UNFINISHED', READ_HOLD_EN)
  if (error || !token) throw Object.assign(new Error(error?.message ?? 'Importkontrollen kunde inte genomföras.'), {
    code: error?.code === '55000' ? 'CONFLICT' : error?.code,
  })
  try {
    const result = await read()
    const finished = await supabase.rpc('finish_sie_period_read',{p_company_id:companyId,p_token:token,p_require_valid:true})
    if (finished.error) throw new Error(finished.error.message)
    return result
  } catch (error) {
    await supabase.rpc('finish_sie_period_read',{p_company_id:companyId,p_token:token,p_require_valid:false})
    throw error
  }
}
