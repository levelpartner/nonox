import { describe, it, expect } from 'vitest'
import { isReadOnlyTool } from '../read-only-tools'
import { getIntent } from '@/lib/agent/intents/registry'

describe('isReadOnlyTool', () => {
  it('keeps read tools and discovery', () => {
    expect(isReadOnlyTool('nonox_query_journal')).toBe(true)
    expect(isReadOnlyTool('nonox_get_income_statement')).toBe(true)
    expect(isReadOnlyTool('nonox_load_skill')).toBe(true)
  })

  it('drops tools that stage or write', () => {
    expect(isReadOnlyTool('nonox_categorize_transaction')).toBe(false)
    expect(isReadOnlyTool('nonox_remember_fact')).toBe(false)
  })

  it('drops the bridges and fails closed on an unknown tool', () => {
    expect(isReadOnlyTool('nonox_stage_tool')).toBe(false)
    expect(isReadOnlyTool('nonox_call_tool')).toBe(false)
    expect(isReadOnlyTool('nonox_not_a_tool')).toBe(false)
  })

  it('leaves the categorization intent with reads only', () => {
    const tools = getIntent('transaction.categorization')?.tools ?? []
    const kept = tools.filter(isReadOnlyTool)
    expect(kept).toContain('nonox_query_journal')
    expect(kept).not.toContain('nonox_categorize_transaction')
  })
})
