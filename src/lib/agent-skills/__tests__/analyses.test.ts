import { describe, expect, it } from 'vitest'
import { analysisSkills } from '../analyses'
import { workflowSkills } from '../workflows'

describe("NoNox's own analyses", () => {
  it('ships three analyses, loadable like any built-in skill', () => {
    expect(analysisSkills.map((s) => s.slug)).toEqual(['analys-manadsoversikt', 'analys-kassaprognos', 'analys-kostnadskoll'])
    for (const s of analysisSkills) {
      expect(workflowSkills).toContain(s)
      expect(s).toMatchObject({ itemKind: 'analysis', source: 'nonox', tier: 'workflow' })
    }
  })

  it('builds the cash forecast from cash-forecast.get instead of recomputing it from invoices and the journal', () => {
    const kassa = analysisSkills.find((s) => s.slug === 'analys-kassaprognos')!
    expect(kassa.body).toContain('`nonox_get_cash_forecast`')
    expect(kassa.body).toContain('räkna inte om den')
    for (const recomputed of ['nonox_query_journal', 'nonox_list_invoices', 'nonox_list_supplier_invoices', 'nonox_list_uncategorized_transactions']) {
      expect(kassa.body, recomputed).not.toContain(recomputed)
    }
  })

  it('asks for a dashboard drawn without external libraries, from NoNox figures only, and changes nothing', () => {
    for (const s of analysisSkills) {
      expect(s.body).toContain('artifact')
      expect(s.body).toContain('enkel SVG')
      expect(s.body).toContain('Använd bara belopp du hämtat från NoNox')
      expect(s.body).toContain('Ändra ingenting i NoNox')
    }
  })
})
