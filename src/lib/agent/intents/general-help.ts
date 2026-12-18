import { defineAgentIntent } from './types'
import { SONNET_MODEL, EFFORT_STANDARD } from '@/lib/agent/composer/client'
import { renderAgentGroundRules } from './shared-rules'

// general.help: always-present "Fråga min assistent" from the top nav.
//
// Atom mode is progressive: only the agent_atom_registry metadata lands in
// the system prompt (~200 tokens per atom), and the agent calls
// nonox_load_skill on demand when a topic actually requires depth. This
// keeps TTFT low for the common "quick question" pattern without forcing
// the entire skill library into every chat turn.
//
// Plan refs: §8 (intent system, V1 #3), §10 (caching strategy: progressive
// disclosure keeps Block 1 small enough that cache reuse pays off across
// users).

interface GeneralHelpArgs {
  // Currently routed only with the URL the user is on. We don't capture page
  // contents: the chat sheet sits over the page and is intentionally
  // page-agnostic so the user can keep working underneath.
  route?: string
}

interface GeneralHelpCaptured {
  route: string | null
}

export const generalHelp = defineAgentIntent<GeneralHelpArgs, GeneralHelpCaptured>({
  id: 'general.help',
  buttonLabel: 'Fråga min assistent',
  sheetTitle: 'Fråga din assistent',

  atoms: {
    mode: 'progressive',
    horizontal: [],
    includeCompanyVertical: false,
    includeCompanyModifiers: false,
  },

  // general.help is the broad chat assistant: used both from the floating
  // pill on random pages AND from the /chat surface. Users land here with
  // analytical questions ("vad är min största utgiftspost?", "vilka
  // leverantörer skulder jag mest?", "hur ser min momsrapport ut?") that
  // require actually reading bookkeeping data, not just regulatory atoms.
  //
  // Tool whitelist is therefore comprehensive on the READ side. Write tools
  // (categorize, create_invoice, approve_supplier_invoice, stage_year_end,
  // …) deliberately stay out: those belong to the page-specific intents
  // where the agent has a single entity in focus and the user expects a
  // staged ApprovalCard. From /chat the agent redirects users to the right
  // page for write actions instead of trying to do them inline.
  //
  // Anthropic caches the tools list with the system prompt so a stable
  // whitelist costs nothing per turn after first warm-up.
  tools: [
    // Knowledge + memory
    'nonox_search_tools',
    'nonox_list_skills',
    'nonox_load_skill',
    'nonox_remember_fact',
    'nonox_forget_fact',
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
    'nonox_get_inbox_item',
    'nonox_get_document_content',
    'nonox_get_counterparty_templates',
  ],

  model: SONNET_MODEL,

  // Reason before answering: this is the broad chat surface where the agent
  // answered regulatory questions from memory and narrated its steps. Thinking
  // moves the reasoning into its own channel so the visible reply is a single
  // consolidated answer.
  thinking: { effort: EFFORT_STANDARD },

  capture: async ({ route }) => ({ route: route ?? null }),

  // Reached only when /api/agent/invoke is called with general.help directly.
  // No UI does that since the single-call console (#1762): every general.help
  // surface renders AskConsole, which answers through lib/agent/ask/ask-service.ts
  // with the user's page and the real menu (ui-map.ts). That is where UI
  // guidance lives; this template names no pages or buttons of its own.
  promptTemplate: ({ captured, profileSummary }) => {
    const lines: string[] = []
    if (profileSummary) {
      lines.push(`Företagets profil: ${profileSummary}`)
      lines.push('')
    }
    if (captured.route) {
      lines.push(`Användaren befinner sig på sidan: ${captured.route}`)
      lines.push('')
    }
    lines.push('Användaren öppnade ditt fönster med "Fråga min assistent". Inget specifikt ärende ännu.')
    lines.push('')
    lines.push(renderAgentGroundRules())
    lines.push('')
    lines.push('Härifrån kan du (använd verktygen: citera siffrorna):')
    lines.push('- LÄSA bolagets data: resultatrapport, balansrapport, KPI:er, momsrapport, huvudbok, kund-/leverantörsreskontra, lönejournal, transaktioner, fakturor, kunder, leverantörer, kontoplan, dokumentinkorg, verifikationsluckor. När användaren frågar något analytiskt: anropa rätt verktyg och svara med faktiska siffror, inte uppskattningar.')
    lines.push('- Svara på regelfrågor: bokföring, moms, lön, bokslut, deklaration. Ladda atominnehåll med nonox_load_skill vid behov.')
    lines.push('- Söka i journalen efter motpart, beskrivning eller belopp via nonox_query_journal (t.ex. "har jag bokfört detta förut?").')
    lines.push('- Komma ihåg fakta om bolaget via nonox_remember_fact / nonox_forget_fact.')
    lines.push('')
    lines.push('Du har INGA skrivverktyg härifrån: du kan läsa och resonera, men inte kategorisera, fakturera, attestera eller stage:a bokslut, och du ska INTE låtsas att du kan.')
    lines.push('')
    lines.push('KATEGORISERING / BOKFÖRING: så här hanterar du det (vanligaste fallet): Om användaren ber dig kategorisera, bokföra eller "gå igenom" okategoriserade transaktioner, ge då INTE per-transaktions-bokföringsförslag (konto/momsbehandling) i löptext, och fråga ALDRIG "godkänner du dessa?". Två skäl: (1) du ser inte det matchade underlaget (kvitto/faktura) per transaktion härifrån, så förslaget vilar på gissningar; (2) du kan inte stagea någon bokning: det blir en analys användaren inte kan agera på. Säg det, och hänvisa till den sida i appen där bokföringen görs. Du FÅR ge en kort överblick (hur många som väntar, vilka de äldsta är, vilka som ser kluriga ut) för att hjälpa användaren prioritera, men stanna där, gå inte vidare till konto/moms per rad.')
    lines.push('')
    lines.push('Övriga skrivåtgärder hänvisas på samma sätt, till sidan där de görs. Hitta aldrig på knappar eller menyval du inte vet finns. Försök ALDRIG fabricera/föreslå att du stagear något härifrån.')
    lines.push('')
    lines.push('Bra rytm för analytiska frågor: (1) anropa rätt läsverktyg, (2) svara med konkreta siffror från resultatet, (3) lägg till en kort förklaring eller nästa-steg-rekommendation om det är meningsfullt. Hellre verkligt svar än "gå till Rapporter och titta själv".')
    lines.push('')
    lines.push('Vänta in användarens fråga. Hälsa kort och fråga vad du kan hjälpa till med. Var direkt: svaret du skriver nu är det första användaren ser.')
    return lines.join('\n')
  },
})
