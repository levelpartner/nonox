<p align="center">
  <img src="public/nonox-icon.svg" alt="NoNox" width="72" height="72">
</p>

<h1 align="center">NoNox</h1>

<p align="center">
Open-source Swedish accounting that runs entirely on Cloudflare.<br>
Double-entry bookkeeping, invoicing, VAT, payroll and year-end for aktiebolag and enskild firma, without a per-seat licence.
</p>

<p align="center">
<a href="https://nonox.levelpartner.ai">Website</a> ·
<a href="#install-on-cloudflare">Install</a> ·
<a href="#what-it-exchanges-data-with">Integrations</a> ·
<a href="cloudflare/README.md">Cloudflare guide</a> ·
<a href="docs/README.md">Documentation</a>
</p>

License: [MIT](LICENSE)

---

## Why NoNox

Most Swedish companies pay a monthly fee per user, per module and per integration for their accounting system. NoNox is the whole system, open source, on your own Cloudflare account.

- **The complete application.** The ledger, invoicing, supplier invoices, bank reconciliation, VAT return (SKV 4700), payroll and AGI, tax reports (NE, INK2, SRU), year-end and annual report, document archive and SIE import/export.
- **Compliant by construction.** Bokföringslagen is enforced in the database: committed vouchers cannot change, voucher numbers are sequential, locked periods stay locked, and documents are kept for seven years. Corrections are made with reversing entries, never by editing history.
- **Built for AI agents.** 150+ bookkeeping tools over the Model Context Protocol (MCP), with scoped API keys. Agents propose entries, a person approves them.
- **Cloudflare only.** Workers, Containers, R2 and PlanetScale Postgres created and billed through your Cloudflare account. No other cloud account to manage.
- **No lock-in.** SIE 4 export of everything at any time, the full database is yours, and the code is MIT licensed.

## How it runs on Cloudflare

```text
                       ┌───────────────────────── Cloudflare ─────────────────────────┐
 Browser / AI agent ──▶│  Worker (gateway, cron)                                      │
                       │   ├─ app.<domain>   ──▶ Container: NoNox app (Next.js)       │
                       │   └─ api.<domain>                                            │
                       │        ├─ /auth/v1    ──▶ Container: Auth (GoTrue)           │
                       │        ├─ /rest/v1    ──▶ Container: REST (PostgREST)        │
                       │        └─ /storage/v1 ──▶ Container: Storage ──▶ R2 bucket   │
                       │  PlanetScale Postgres (created and billed via Cloudflare)    │
                       └──────────────────────────────────────────────────────────────┘
```

The application code is unchanged in behaviour. Instead of a Supabase project, a Cloudflare Worker routes traffic to Containers running the same services, documents are stored in R2, and a one-minute Cron Trigger runs the 71 scheduled jobs. Details in [cloudflare/README.md](cloudflare/README.md).

**Typical cost** for one company or a small accounting firm: PlanetScale Postgres PS-5 at $5/month, plus Workers Paid ($5/month) and Container usage. Containers sleep when idle.

## Install on Cloudflare

You need a Cloudflare account on the Workers Paid plan, a domain on Cloudflare, Node.js 22+ with npm 11+ (Node 24 ships it), `psql`, and Docker (or Cloudflare Workers Builds) to build the app image.

```bash
git clone https://github.com/levelpartner/nonox.git
cd nonox/cloudflare
npm install
npx wrangler login
```

1. **Create the database.** In the Cloudflare dashboard go to *Workers & Pages → Hyperdrive → Create PlanetScale database*, pick Postgres and the PS-5 plan. In the PlanetScale dashboard enable the `pg_cron` and `pgvector` extensions.
2. **Create an R2 API token** (*R2 → Manage API tokens*, Object Read & Write).
3. **Put the credentials in `.dev.vars`** at the repository root (gitignored):
   ```bash
   DATABASE_URL=postgresql://postgres:…@…:5432/postgres?sslmode=require
   R2_ACCESS_KEY_ID=…
   R2_SECRET_ACCESS_KEY=…
   ```
4. **Set your domain** in `cloudflare/wrangler.jsonc`: `APP_HOST`, `API_HOST`, the two `routes` and `R2_ENDPOINT`.
5. **Run the three steps:**
   ```bash
   npm run setup     # keys, database roles, R2 bucket, Worker secrets
   npm run deploy    # Worker + Containers
   npm run migrate   # database schema (1,900+ migrations, takes a few minutes)
   ```
6. Open `https://app.<your-domain>` and create your account. To stop anyone else signing up, set `DISABLE_SIGNUP` to `"true"` and deploy again.

Full guide, upgrades, backups and troubleshooting: [cloudflare/README.md](cloudflare/README.md).

### More help

- **Step-by-step guide (Swedish):** [nonox.levelpartner.ai/guide](https://nonox.levelpartner.ai/guide/).
- **What runs where, and the app settings:** [docs/SELF-HOSTING.md](docs/SELF-HOSTING.md).
- **Development:** `npm install && npm test` runs the test suite; [.github/CONTRIBUTING.md](.github/CONTRIBUTING.md) covers the rest.
- **Hosted version:** [app.nonox.levelpartner.ai](https://app.nonox.levelpartner.ai), if you would rather not run it yourself.

## Using NoNox

1. **Create your company.** Enter the organisation number. The BAS 2026 chart of accounts and the fiscal year are set up for you.
2. **Move your history in.** Export a SIE 4 file from your current system and import it under *Import*. Accounts, opening balances and every voucher come across.
3. **Connect money in and out.** Import bank statements (SEB, Swedbank, Handelsbanken, Nordea, Länsförsäkringar, ICA Banken, Skandia, Avanza, Wise, PayPal, Pleo and more), or connect a PSD2 bank feed.
4. **Do the daily work.** Send invoices, register supplier invoices, drop receipts in the inbox, and match bank transactions. Every booking becomes a voucher you can trace.
5. **Report.** VAT return, AGI, NE or INK2 and the annual report are generated from the books. File them at Skatteverket and Bolagsverket.
6. **Let an agent help.** Connect Claude, ChatGPT, Grok, Gemini, Copilot, Claude Code, Cursor or any MCP client. Changes from the agent wait for your approval under *Att godkänna*.

### Connecting AI agents (MCP)

The MCP endpoint is `https://<your app host>/api/extensions/ext/mcp-server/mcp?tool_namespace=nonox` (streamable HTTP, OAuth 2.1 with dynamic client registration, or a `nonox_sk_` API key as a Bearer token). *Inställningar → API och MCP* in the app has a connect button for each client: Claude, ChatGPT, Grok, Gemini, Copilot, Claude Code, Cursor and any other MCP client.

- **Claude.ai / Claude Desktop:** Settings → Connectors → Add custom connector, paste the URL with `&auth=required` appended, sign in.
- **Claude Code:** `claude mcp add --transport http nonox "<url>&client=claude-code"`, then `/mcp` to sign in.
- **ChatGPT:** turn on Developer mode, add an app with the URL, sign in.
- **API key clients** (Cursor, OpenAI Responses API, scripts): send `Authorization: Bearer nonox_sk_...`.

The npm bridge `nonox-mcp` and the `nonox` CLI connect to your own installation: set `NONOX_URL` to your MCP URL (`nonox login --url https://<your app host>` for the CLI).

AI features inside the app (receipt reading, suggestions, chat) need `ANTHROPIC_API_KEY` in `.dev.vars`; `npm run setup` passes it to the app. The MCP server works without it.

## What it exchanges data with

So you can leave an expensive system without losing anything, and keep working with your bank, customers and authorities:

| Area | Systems and formats | Notes |
| --- | --- | --- |
| **Move from another accounting system** | Fortnox, Visma eEkonomi / Spiris, Bokio, Björn Lundén, Briox, Wint, PE Accounting and anything else that exports SIE | SIE 4 import works with every system. Direct API migration from Fortnox, Visma, Björn Lundén, Bokio and Briox needs your own developer credentials with that provider. |
| **Export, any time** | SIE 4, full archive ZIP, CSV | Take your books to an accountant or another system whenever you want. |
| **Banks** | SEB, Swedbank, Handelsbanken, Nordea, Länsförsäkringar, ICA Banken, Skandia, Avanza, Lunar, Northmill, Mynt, Wise, PayPal, Pleo, camt.053, generic CSV | File import works out of the box. PSD2 bank feeds through Enable Banking need your own Enable Banking credentials. |
| **Payments** | ISO 20022 pain.001 supplier payment files, Bankgiro (BgMax) | Upload the file to your bank. |
| **Skatteverket** | Momsdeklaration (SKV 4700), AGI, NE, INK2, SRU files, skattekonto statements | File generation is built in. Direct API filing needs your own Skatteverket API registration. |
| **Bolagsverket** | Annual report (iXBRL) | Generated from the books. |
| **E-invoicing** | Peppol BIS Billing 3 | UBL generation built in. Sending and receiving through the network needs an access point account (for example Qvalia). |
| **Sales channels** | Stripe, Shopify, WooCommerce, Zettle | Payouts and orders become vouchers. |
| **Documents and mail** | Email inbox, Google Mail, Kivra, Billo, calendar | Receipts and invoices arrive in one inbox. |
| **AI and agents** | Claude, ChatGPT, Grok, Gemini, Copilot, Claude Code, Cursor (MCP), Workers AI or any OpenAI-compatible model | The MCP server needs no AI provider. In-app document reading works with Cloudflare Workers AI. |

## Agent skills

NoNox's workflows and its Swedish accounting knowledge ship as Agent Skills: folders with a `SKILL.md` that Claude Code, Codex, Cursor, OpenClaw and other agents load when the task calls for them. There are three sets.

### Bookkeeping flows

The [NoNox plugin](packages/claude-plugin/README.md) bundles the MCP connection with these flows. Each one works from the company's live data and stages every write for your approval. They need a NoNox account, hosted or self-hosted; the sign-in screen creates one.

| Skill | What it does |
| --- | --- |
| `start` | Connect, orient, and surface what needs attention |
| `start-company` | Start a new aktiebolag: interview, documents, verksamt.se, setup after registration |
| `bookkeep` | Clear unbooked bank transactions and receipts |
| `check` | Read-only health check with a prioritized fix list |
| `month-close` | Close the month against the product's checklist |
| `vat` | Prepare and reconcile the momsdeklaration |
| `payroll` | Monthly salary run and AGI underlag |
| `year-end` | Bokslut, readiness-gated |
| `clients` | Every company on the connection in one table; run one task for all of them |

```text
# Claude Code
/plugin marketplace add levelpartner/nonox
/plugin install nonox@nonox

# Codex, then install "nonox" from the plugin list
codex plugin marketplace add levelpartner/nonox
```

Cursor and every other MCP client: see the [plugin README](packages/claude-plugin/README.md#install).

### Integration skills

For building against NoNox, or driving it from a shell. They live in [`skills/`](skills/).

| Skill | What it does |
| --- | --- |
| `nonox-api` | Build against the REST API: auth, conventions and every endpoint |
| `nonox-cli` | Work in the books from a shell with the `nonox` command |
| `nonox-gather` | Find and upload the documents the archive says are missing |
| `nonox-start-company` | Start a Swedish aktiebolag: the verksamt.se steps, the board and naming rules, and what to file after registration |
| `openapi-to-skill` | Turn any OpenAPI spec into an agent skill |

```bash
npx skills add levelpartner/nonox --skill nonox-api
```

Add `-a codex`, `-a cursor`, `-a openclaw` or another agent name to choose where the skill is installed.

### Swedish accounting knowledge

Reference skills on Swedish bookkeeping law, tax and reporting. They are MIT licensed, work without an account, and are published in [levelpartner/nonox-skills](https://github.com/levelpartner/nonox-skills). An agent connected to NoNox loads the current versions with `nonox_load_skill`.

| Skill | Covers |
| --- | --- |
| `swedish-accounting-compliance` | BFL, BFNAR, BAS kontoplan, K2/K3, verifikationer, bokföringsskyldighet |
| `swedish-asset-accounting` | Anläggningsredovisning, planenlig avskrivning and överavskrivning, BAS 10xx-12xx/78xx |
| `swedish-cash-register` | Kassaregister, personalliggare, dagskassor, kassadifferens, dricks, presentkort |
| `swedish-daily-bookkeeping` | Kontering of everyday transactions: payment providers, foreign purchases, skattekonto, owner transactions, receipts |
| `swedish-e-invoicing` | Peppol BIS Billing 3, EN 16931, the B2G mandate, Swedish CIUS rules, ViDA |
| `swedish-ef-skatteplanering` | Enskild firma: räntefördelning, expansionsfond, egenavgifter, NE-bilaga, EF vs AB |
| `swedish-financial-reporting` | Årsredovisning, Bolagsverket filing, INK2/INK2R/INK2S, noter |
| `swedish-inventory` | Varulager: lägsta värdets princip, FIFU, inkurans, inventering |
| `swedish-invoice-compliance` | Mandatory invoice fields (ML 17 kap), kreditfaktura, ROT/RUT, reverse charge |
| `swedish-k3-k4-judgment` | K3 (BFNAR 2012:1) in depth, K4 at a high level, switching from K2 to K3 |
| `swedish-payroll` | AGI, arbetsgivaravgifter, skatteavdrag, förmånsbeskattning, semesterlöneskuld, BAS 7xxx |
| `swedish-project-accounting` | Projektredovisning, pågående arbeten, revenue recognition under K2 and K3, SIE dimensions |
| `swedish-sie-import-export` | SIE4 parsing, validation, generation, encoding |
| `swedish-sru-filing` | SRU files for Skatteverket (INFO.SRU and BLANKETTER.SRU), INK2 field codes |
| `swedish-tax-planning` | Aktiebolag: periodiseringsfond, överavskrivningar, koncernbidrag, 3:12-reglerna |
| `swedish-travel-expenses` | Tjänsteresor: traktamente, milersättning, logi, tremånadersregeln |
| `swedish-vat` | Momsdeklaration rutor, EU VAT, reverse charge, BAS 26xx, ML 2023:200 |
| `swedish-year-end-closing` | Bokslut for AB and enskild firma, closing entries, tax provisions, filing |

```bash
npx skills add levelpartner/nonox-skills                      # choose from the list
npx skills add levelpartner/nonox-skills --skill swedish-vat  # one skill
```

## Repository layout

| Path | What |
| --- | --- |
| `cloudflare/` | Worker gateway, Container definitions, cron dispatcher, setup and migration scripts |
| `src/` | The application (Next.js App Router) |
| `supabase/migrations/` | Database schema, RLS policies and the bookkeeping triggers |
| `packs/`, `skills/` | Booking templates and agent skills |
| `docs/` | Architecture, self-hosting and reference docs |

## Contributing

Issues and pull requests are welcome. Accepted changes are merged into the development repository and arrive here with the next release, credited to you. Please read [.github/CONTRIBUTING.md](.github/CONTRIBUTING.md).

## License

MIT License, see [LICENSE](LICENSE). Third-party notices are in [NOTICE](NOTICE). The names NoNox and nonox are trademarks of levelpartner.ai and are not licensed to this project (see [TRADEMARK.md](TRADEMARK.md)).
