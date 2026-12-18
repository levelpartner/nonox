import { describe, it, expect } from 'vitest'
import { suggestToolNames } from '../tool-suggest'
import { tools } from '../server'

const catalog = [
  { name: 'nonox_reverse_journal_entry', description: 'Stage a storno of a posted journal entry.' },
  { name: 'nonox_query_journal', description: 'Read journal entries with lines.', annotations: { effect: 'read_only' as const } },
  { name: 'nonox_list_accounts', description: 'Chart of accounts.', annotations: { effect: 'read_only' as const } },
  { name: 'nonox_list_cash_accounts', description: 'Bank accounts and their ledger account.', annotations: { effect: 'read_only' as const }, keywords: ['bankkonto'] },
  { name: 'nonox_create_invoice', description: 'Stage a customer invoice.' },
]

describe('suggestToolNames', () => {
  it('ranks a read tool first for a read-shaped guess', () => {
    expect(suggestToolNames('nonox_get_journal_entry', catalog)[0].name).toBe('nonox_query_journal')
  })

  it('matches plural and singular forms', () => {
    expect(suggestToolNames('nonox_get_account', catalog).map((t) => t.name)).toContain('nonox_list_accounts')
  })

  it('strips any namespace prefix, including a client-added mcp_ one', () => {
    expect(suggestToolNames('mcp_nonox_nonox_list_cash_accounts', catalog)[0].name).toBe('nonox_list_cash_accounts')
  })

  it('suggests nothing for a guess made only of verbs', () => {
    expect(suggestToolNames('nonox_get', catalog)).toEqual([])
  })

  it('suggests nothing when no subject word matches anything', () => {
    expect(suggestToolNames('nonox_get_weather', catalog)).toEqual([])
  })

  it('caps the list', () => {
    expect(suggestToolNames('nonox_list_accounts', catalog, 1)).toHaveLength(1)
  })
})

// Each catalog below is built so the candidates score the same; the order of
// the answer is then the tie-break alone, checked in both registry orders so
// registry order cannot pass the test by luck.
describe('suggestToolNames: equal scores', () => {
  const bothOrders = <T>(list: T[]) => [list, [...list].reverse()]
  const first = (guess: string, list: Parameters<typeof suggestToolNames>[1]) => suggestToolNames(guess, list)[0].name

  it('goes to the guess verb when the names are equally close: list_salary_runs for a list_ guess', () => {
    const payroll = [
      { name: 'nonox_get_salary_run', description: 'One salary run.', annotations: { effect: 'read_only' as const } },
      { name: 'nonox_list_salary_runs', description: 'Salary runs, oldest first.', annotations: { effect: 'read_only' as const } },
    ]
    for (const list of bothOrders(payroll)) {
      expect(first('nonox_list_salary_run', list)).toBe('nonox_list_salary_runs')
      expect(first('nonox_get_salary_runs', list)).toBe('nonox_get_salary_run')
      // A client-stacked namespace still leaves the verb first.
      expect(first('mcp__nonox__nonox_list_salary_run', list)).toBe('nonox_list_salary_runs')
    }
  })

  it('goes to a read over a write for a read guess', () => {
    const skattekonto = [
      { name: 'nonox_book_skattekonto_row', description: 'Stage booking one row.' },
      {
        name: 'nonox_list_reconciliation_items',
        description: 'Rows behind one reconciliation.',
        annotations: { effect: 'read_only' as const },
        keywords: ['skattekonto rows'],
      },
    ]
    for (const list of bothOrders(skattekonto)) {
      expect(first('nonox_get_skattekonto_rows', list)).toBe('nonox_list_reconciliation_items')
    }
  })

  it('goes to the closer name before the verb: get_supplier keeps list_suppliers first', () => {
    const suppliers = [
      { name: 'nonox_get_supplier_payment_batch', description: 'One payment batch.', annotations: { effect: 'read_only' as const } },
      { name: 'nonox_list_suppliers', description: 'The supplier register.', annotations: { effect: 'read_only' as const } },
    ]
    for (const list of bothOrders(suppliers)) {
      expect(first('nonox_get_supplier', list)).toBe('nonox_list_suppliers')
    }
  })
})

// Prod telemetry 2026-09-23..28: guessed names the real catalog answered badly.
describe('suggestToolNames on the real catalog', () => {
  const names = (guess: string) => suggestToolNames(guess, tools).map((t) => t.name)

  it('answers a list_ guess with the list tool', () => {
    expect(names('nonox_list_salary_run')[0]).toBe('nonox_list_salary_runs')
  })

  it('suggests nonox_get_party for nonox_get_customer', () => {
    expect(names('nonox_get_customer')).toContain('nonox_get_party')
  })

  it.each([
    'nonox_waive_document_requirement',
    'nonox_waive_missing_document',
    'nonox_waive_underlag',
    'nonox_mark_document_not_required',
    'nonox_set_no_document_needed',
    'nonox_mark_verifikat_waived',
  ])('puts nonox_mark_no_document_required first for %s', (guess) => {
    expect(names(guess)[0]).toBe('nonox_mark_no_document_required')
  })

  it('answers nonox_list_skattekonto_rows with the read, not the two booking writes', () => {
    expect(names('nonox_list_skattekonto_rows')[0]).toBe('nonox_list_reconciliation_items')
  })

  it('answers nonox_get_recent_rejections with nonox_list_pending_operations', () => {
    expect(names('nonox_get_recent_rejections')[0]).toBe('nonox_list_pending_operations')
  })
})
