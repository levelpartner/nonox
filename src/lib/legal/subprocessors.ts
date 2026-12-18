/**
 * Every company outside levelpartner.ai that processes personal data for
 * the hosted service: the single list behind /subprocessors (the DPA's
 * sub-processor list) and the recipient table on /privacy.
 *
 * `scope` decides where a row shows:
 *   - 'customer': processes the customer's bookkeeping data on our behalf,
 *     i.e. a sub-processor under the DPA (art. 28.2 and 28.4).
 *   - 'own': processes data we are controller for (accounts, billing,
 *     security, product analytics), i.e. our processor under /privacy.
 *   - 'both'.
 *
 * Adding a 'customer' or 'both' row is a sub-processor change: the DPA
 * promises 30 days' notice before it takes effect, so bump
 * LEGAL_DOCUMENTS.subprocessors.updatedAt and send the notice first.
 *
 * Every claim here must be provable from code or from the vendor's own
 * published terms; tests in app/(public)/privacy/__tests__ pin the ones the
 * code decides (regions, which AI provider).
 */

export type RecipientScope = 'customer' | 'own' | 'both'

export interface Recipient {
  /** Legal entity, as the vendor contracts. */
  name: string
  /** What we use them for. */
  purpose: string
  /** Which personal data reaches them. */
  data: string
  /** Where the processing happens. */
  location: string
  /** Transfer mechanism, or why there is no third-country transfer. */
  safeguard: string
  scope: RecipientScope
  /** Set when the vendor is only involved once something is switched on. */
  activation?: string
}

export const RECIPIENTS: Recipient[] = [
  // Hosted runs on Cloudflare only (cloudflare/, private/hosted/wrangler.jsonc):
  // a Worker in front of Containers pinned to WEUR, and documents in the R2
  // bucket (location WEUR, default jurisdiction, read 2026-12-15).
  {
    name: 'Cloudflare, Inc.',
    purpose:
      'Drift av tjänsten: appen och inloggningen körs i Cloudflares containrar bakom Cloudflares nätverk, uppladdade underlag lagras i Cloudflare R2, schemalagda jobb körs hos Cloudflare, och e-post från tjänsten (bekräftelse- och återställningslänkar, notiser, inbjudningar, samt fakturor, påminnelser och lönebesked som du skickar) skickas via Cloudflare Email Sending. Även för den hostade versionen av NoNox, vår egen tjänst för bank-, Skatteverket- och Peppolkopplingar.',
    data: 'All trafik till och från tjänsten, uppladdade underlag, e-postmeddelanden med mottagarens adress samt tekniska loggar (bland annat IP-adress).',
    location: 'EU (Västeuropa) för appens containrar och lagrade underlag; trafiken och e-posten går via Cloudflares globala nätverk',
    safeguard:
      'Cloudflare är ett amerikanskt bolag; för överföring till tredje land gäller EU-kommissionens standardavtalsklausuler i Cloudflares biträdesavtal.',
    scope: 'both',
  },
  // PlanetScale Postgres, created and billed through Cloudflare, region
  // eu-central-1 (AWS Frankfurt).
  {
    name: 'PlanetScale, Inc.',
    purpose: 'Databasen för tjänsten och för den hostade versionen av NoNox.',
    data: 'All data i tjänsten utom uppladdade filer: konton, företag och bokföring.',
    location: 'Tyskland (AWS eu-central-1, Frankfurt)',
    safeguard:
      'Lagring inom EU. PlanetScale är ett amerikanskt bolag; för eventuell åtkomst från tredje land gäller EU-kommissionens standardavtalsklausuler.',
    scope: 'both',
  },
  // lib/ai/provider.ts: with ANTHROPIC_API_KEY set (and no AWS keys), hosted
  // calls Anthropic's API directly.
  {
    name: 'Anthropic PBC',
    purpose:
      'AI-funktionerna: kategorisering av transaktioner, tolkning av kvitton och fakturor, assistenten och tolkning av kvitton i kopplade brevlådor. AI-anropen skickas till Anthropics API och behandlas av Anthropics Claude-modeller. Ska ersättas med en AI-tjänst inom EU.',
    data: 'Bokföringsdata och uppladdade underlag som AI-funktionen behöver för uppgiften.',
    location: 'USA',
    safeguard:
      'EU-kommissionens standardavtalsklausuler i Anthropics biträdesavtal. Enligt Anthropics kommersiella villkor används data från API:et inte för att träna modeller.',
    scope: 'customer',
  },
  {
    name: 'Enable Banking Oy',
    purpose: 'Bankkoppling (PSD2): hämtning av saldon och transaktioner från din bank.',
    data: 'Kontouppgifter, saldon och transaktioner med motparter och meddelanden, samt din IP-adress och webbläsare under bankens inloggning.',
    location: 'Finland (EU)',
    safeguard: 'Ingen tredjelandsöverföring.',
    scope: 'customer',
    activation: 'När du kopplar en bank via Enable Banking.',
  },
  {
    name: 'Open Payments Europe AB',
    purpose:
      'Bankkoppling och betalningar (PSD2) via den hostade versionen av NoNox: hämtning av transaktioner och initiering av betalningar som du godkänner med BankID.',
    data: 'Kontouppgifter, transaktioner och betalningar, samt personnummer för den som loggar in i banken.',
    location: 'Sverige',
    safeguard: 'Ingen tredjelandsöverföring.',
    scope: 'customer',
    activation: 'När du kopplar en bank via Open Payments.',
  },
  {
    name: 'Qvalia AB',
    purpose: 'Peppol: skickar och tar emot e-fakturor via den hostade versionen av NoNox.',
    data: 'Fakturor med köparens och säljarens uppgifter.',
    location: 'Sverige',
    safeguard: 'Ingen tredjelandsöverföring.',
    scope: 'customer',
    activation: 'När ditt företag skickar eller tar emot e-faktura via Peppol.',
  },
  // Kivra and Billo: lib/digital-mailboxes (read the company's mailbox into
  // Inkorgen, send as the company). Gated per company by
  // DIGITAL_MAILBOX_COMPANY_IDS; opening them to customers who signed up
  // before these rows were listed needs the 30-day notice (DPA point 6).
  // Kivra's entity, location and safeguard are from its published privacy
  // notice (kivra.se, read 2026-11-02).
  {
    name: 'Kivra Sverige AB, org.nr 559990-0411',
    purpose:
      'Digital brevlåda: hämtar post från ditt företags Kivra-brevlåda till Inkorgen och skickar dokument som du väljer att skicka, till exempel fakturor och lönebesked, till mottagarens brevlåda.',
    data: 'Mottagarens namn och personnummer eller organisationsnummer, samt innehållet i dokumenten.',
    location: 'Sverige eller EU/EES; vissa av Kivras underleverantörer finns i USA',
    safeguard:
      'För Kivras underleverantörer i USA: EU-U.S. Data Privacy Framework eller standardavtalsklausuler.',
    scope: 'customer',
    activation: 'När du kopplar ditt företags Kivra-brevlåda eller skickar via Kivra.',
  },
  // Billo's org.nr is from its own payment terms and Bolagsverket's register;
  // its hosting (Binero Cloud, data managed only in Sweden) is from Binero's
  // published Billo case study (read 2026-11-03).
  {
    name: 'Billo AB, org.nr 559990-0460',
    purpose:
      'Digital brevlåda: hämtar post från ditt företags Billo-brevlåda till Inkorgen och skickar dokument som du väljer att skicka, till exempel fakturor och lönebesked, till mottagarens brevlåda.',
    data: 'Mottagarens namn och personnummer eller organisationsnummer, samt innehållet i dokumenten.',
    location: 'Sverige',
    safeguard: 'Ingen tredjelandsöverföring.',
    scope: 'customer',
    activation: 'När du kopplar ditt företags Billo-brevlåda eller skickar via Billo.',
  },
  {
    name: 'Meta Platforms Ireland Ltd (WhatsApp Business Platform)',
    purpose: 'Kvitton som du skickar till NoNox WhatsApp-nummer, och den korta dialogen om dem.',
    data: 'Ditt telefonnummer, chattmeddelanden och kvittobilder.',
    location: 'Irland; meddelandeinnehåll lagras i vila i EU (Tyskland)',
    safeguard:
      'Standardavtalsklausuler (modul 2) i WhatsApps villkor för vidareöverföring till Meta Platforms Inc. i USA.',
    scope: 'both',
    activation: 'När du kopplar ditt telefonnummer till WhatsApp-inlämning.',
  },
  // lib/stripe/client.ts: the hosted subscription (STRIPE_SECRET_KEY, a
  // restricted key on the JSMN EQT LLC account, 2026-12-16). Checkout and the
  // customer portal are Stripe's own pages.
  {
    name: 'Stripe, Inc.',
    purpose: 'Betalning av abonnemanget på tjänsten: kortbetalning, kvitton och hantering av abonnemanget.',
    data: 'Namn, e-postadress, faktureringsadress, momsregistreringsnummer och kortuppgifter (kortuppgifterna lämnas direkt till Stripe och når aldrig oss).',
    location: 'USA',
    safeguard: 'EU-kommissionens standardavtalsklausuler i Stripes dataskyddsavtal.',
    scope: 'own',
  },
  // Not listed because hosted configures none of them (2026-12-16): Amazon
  // Bedrock (AWS keys), Resend (RESEND_API_KEY), Upstash
  // (UPSTASH_REDIS_REST_URL), and TIC
  // (TIC_API_PROXY_URL). Configuring one adds a recipient: add
  // its row here in the same change. Cloudflare Turnstile is wired
  // (lib/auth/turnstile.ts) but off on hosted; Cloudflare is already listed.
]

export function recipientsFor(view: 'dpa' | 'privacy'): Recipient[] {
  return RECIPIENTS.filter((r) =>
    view === 'dpa' ? r.scope !== 'own' : r.scope !== 'customer',
  )
}
