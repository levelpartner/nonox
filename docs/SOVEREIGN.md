# Kör NoNox nära Sverige: data residency and sovereignty

This guide is for operators who want to control where NoNox keeps and processes their books: the ledger in a database they choose, documents in a bucket on their own Cloudflare account, AI on an endpoint in Sweden, and source code they can audit. It builds on [SELF-HOSTING.md](SELF-HOSTING.md) and [cloudflare/README.md](../cloudflare/README.md); read those first, this guide only adds what a residency-minded deployment changes.

**What you get is control, not a legal verdict.** NoNox runs on Cloudflare (a Worker and Containers, documents in R2), for the hosted version of NoNox and for every self-hosted instance. Cloudflare is a US company, and so is PlanetScale, the default database; each operates under its own GDPR transfer mechanisms and contract terms (Data Privacy Framework participation and/or standard contractual clauses, documented in their DPAs). Whether that satisfies your policy is your assessment to make, not a conclusion this guide draws. What a self-hosted instance gives you is your own account, your own keys, a database you pick, an AI endpoint you pick, and placement close to Sweden. It does not remove a US provider from the chain. Sweden's national cloud policy of May 2026 is principles for the public sector, not a mandate.

Everything here is free to run under the MIT License. Services that only NoNox can operate (bank sync through our PSD2 licence, Skatteverket API submission, Peppol through our contracted access point, company lookup, provider migration) need an API key for the hosted version, issued on request (see "What is and is not covered" below). Manual filing of VAT and AGI declarations (file generation, you upload at Skatteverket) is always free and works on a self-hosted instance.

## 1. What the deployment looks like

```mermaid
flowchart LR
    user((User / byrå))
    agent((Your own AI agent<br/>Claude, ChatGPT, Codex, local model))
    subgraph cf["Your Cloudflare account"]
        worker["Gateway Worker<br/>routing, scheduled jobs"]
        app["App container<br/>(NoNox, Next.js)"]
        svc["Auth, Rest, Storage containers<br/>GoTrue, PostgREST, storage-api"]
        r2[("R2 bucket<br/>documents")]
    end
    db[("Postgres<br/>PlanetScale or your own")]
    ai["AI endpoint you choose<br/>(OpenAI-compatible)"]
    user -- HTTPS --> worker --> app
    worker --> svc
    agent -- MCP (API key) --> worker
    app --> svc --> db
    svc --> r2
    app -- receipts, invoices --> ai
```

Three things carry the residency claim, in order of how much they matter:

1. **Database and documents**: the räkenskapsinformation lives in Postgres (the ledger) and R2 (the underlag). You choose the database region, and you place the containers near it (section 3).
2. **The agent surface needs no AI provider at all.** Most automation against NoNox runs through the built-in MCP server (150+ tools, scoped API keys, staged approvals) driven by *your* agent: Claude, ChatGPT, Grok, Gemini, Copilot, Claude Code, Cursor or any MCP client, connected from Inställningar, API. The MCP server makes zero model calls itself. A deployment with no AI credentials configured is fully usable that way.
3. **In-app AI** (reading receipts and invoices, the assistant) is optional and bring-your-own: point `AI_BASE_URL` at a Swedish OpenAI-compatible endpoint. Document extraction, the assistant's question-and-answer (`/chat` and the docked assistant sheet, via `/api/agent/ask`) and one-tap transaction categorization run on any OpenAI-compatible backend; only the specialized Anthropic-only conversational flows (VAT review, KPI explanation, settings help, the bokslut step-through, the operation-staging inbox flows) answer `503` there, see [SELF-HOSTING.md, What runs on any model](SELF-HOSTING.md#what-runs-on-any-model).

## 2. What is and is not covered

| Free on a self-hosted instance (MIT) | Needs the hosted version, or backend-restricted |
|---|---|
| Double-entry bookkeeping, invoicing, supplier invoices, reports, SIE import/export | Bank sync via NoNox's PSD2/AISP registration (own Enable Banking credentials also work, see SELF-HOSTING.md) |
| VAT and AGI file generation for manual filing at Skatteverket | Skatteverket API submission and skattekonto sync (NoNox's API client registration, or your own) |
| Peppol BIS Billing 3 invoice generation (UBL download) | Peppol sending and receiving through the network (NoNox's contracted access point; an own Qvalia account also works) |
| Document archive with SHA-256 integrity and WORM bucket | Company lookup (TIC), migration from Fortnox/Visma/Bokio/Björn Lundén via the NoNox gateway |
| MCP server, API keys, staged approvals | Receipt hunt in a connected mailbox (NoNox's Google OAuth app), WhatsApp intake (NoNox's Meta credentials), Stripe billing |
| AI document extraction, assistant Q&A and one-tap categorization on a BYO endpoint; HTML mail invoices | Specialized conversational flows (VAT review, KPI explanation, settings help, bokslut helpers): Anthropic-family backend only (Bedrock or the direct API), not a BYO OpenAI-compatible endpoint ([#1800](https://github.com/levelpartner/nonox/issues/1800)) |
| Invoice email via your own SMTP relay (`EMAIL_PROVIDER=smtp`), Cloudflare Email Sending or Resend (section 6) | |

The right column, except the AI row (a backend restriction an API key does not change), is what an API key for the hosted version unlocks. With `NONOX_HOSTED_KEY` set (see SELF-HOSTING.md), the hourly sync validates the key and writes the capability grants, and bank sync and Skatteverket carry traffic through the hosted version. Keys are issued on request (support@nonox.levelpartner.ai). Without a key (or the instance's own upstream credentials) the settings screens show a note about the API key.

## 3. Placing the deployment near Sweden

Facts about third parties below were checked on their own pages in August 2026; verify before you sign, these change.

### Database

- **PlanetScale Postgres through Cloudflare** (the default in cloudflare/README.md): pick a European region close to your users when you create it. PlanetScale is a US company.
- **Any other Postgres**: `DATABASE_URL` in `.dev.vars` can point at any Postgres the containers can reach over TLS, for example a managed PostgreSQL at a Swedish provider. The migrations need the `pg_cron` and `pgvector` extensions and a role that can create the auth, rest and storage roles in `cloudflare/db/roles.sql`; confirm both with the provider before you choose it. Backups and point-in-time recovery are then that provider's, not PlanetScale's.

### Containers and the Worker

Set `LOCATION_HINT` in `wrangler.jsonc` (for example `weur`) so the Durable Objects that run the containers are created near the database, and add `"constraints": { "regions": ["WEUR"] }` to each container so the containers run there too (cloudflare/README.md, Configuration). Pages make many sequential queries, so distance to the database adds up.

### Documents

Documents are stored in the R2 bucket named by `R2_BUCKET` on your Cloudflare account. Check Cloudflare's R2 documentation for the location and jurisdiction options available when you create the bucket; this repository does not set one.

### EU AI inference (for in-app extraction)

Any OpenAI-compatible provider works. Pick one that runs inference in the EU or EEA, ask for the data-processing agreement and its sub-processor list, and check whether the SLA covers serverless inference. Choose a vision-capable model so receipts and PDFs can be read; a text-only model works for the assistant's question-and-answer only.

Configure it through the standard variables, as keys of `APP_ENV_JSON` (details in [SELF-HOSTING.md, AI Features, Option 3](SELF-HOSTING.md#ai-features)):

```bash
AI_BASE_URL=https://ai.example/v1
AI_API_KEY=...
AI_MODEL=...                            # vision-capable: reads receipts and PDFs
# AI_EXTRACTION_MODEL=...               # if you want a different model for documents
# AI_VISION=false                        # only if you chose a text-only model
# AI_PDF_MODE=rasterize                  # default on these endpoints; the image ships pdftoppm
```

Then prove it end to end before telling users: `npx tsx scripts/smoke-ai-provider.ts ./some-receipt.pdf` from a checkout with the same AI variables in `.env.local`.

## 4. Keys and secrets

`npm run setup` generates the JWT secret, the API keys, the database role passwords, `CRON_SECRET` and `PERSONNUMMER_ENCRYPTION_KEY`, uploads them as Worker secrets, and keeps a copy in `cloudflare/.secrets.local.json` (gitignored). They are yours: neither the hosted version of NoNox nor anyone else holds a copy. Back the file up outside git. Losing the JWT secret signs every user out and invalidates API keys; losing `PERSONNUMMER_ENCRYPTION_KEY` makes every stored personnummer unreadable.

## 5. Yearly archive export

Swedish bookkeeping law requires the ledger and its underlag to be kept for seven years after the end of the fiscal year. PlanetScale's daily backups cover mistakes and outages, not a seven-year archive, so after each bokslut also write one archive set you control:

1. **Database**: a logical dump with a client matching the server major version:
   ```bash
   pg_dump "$DATABASE_URL" --format=custom --no-owner --file="nonox-$(date +%Y).dump"
   ```
2. **Documents**: a copy of the R2 bucket. R2 speaks the S3 API, so any S3 client works against `R2_ENDPOINT` with an R2 API token, for example `aws s3 sync s3://nonox-storage ./documents --endpoint-url "$R2_ENDPOINT"`.
3. **A portable copy of the books**: an SIE4 file per fiscal period through the API (SELF-HOSTING.md, Backups and retention). Any Swedish bookkeeping system can re-import it, so it outlives this software.
4. **Store the set** in a separate R2 bucket with a bucket lock rule that retains objects for at least seven years plus margin, so nobody, including you, can delete it before the date. Write down SHA-256 checksums next to it.

Take the dump and the bucket copy in a quiet window (nobody uploading), so database and documents form one consistent set.

**Restoring a dump.** Restore into an empty database that has had `cloudflare/db/roles.sql` applied (`npm run setup` does that), with `pg_restore --no-owner`. `pg_dump` writes ACLs as a difference from PostgreSQL's built-in defaults, so check the result before you trust it: `select has_function_privilege('anon', 'public.get_dashboard_nav_flags(uuid)', 'EXECUTE')` must be `false`. Then point a scratch deployment at it, log in, open a verifikat and its underlag, and run the document-archive verification job once (`/api/documents/verify/cron`): it recomputes SHA-256 over the archive and reports mismatches. Do this drill once before you need it, and write down how long it took. That number is your recovery time.

## 6. Honest dependency list (what still touches a non-Swedish party)

List these for your own risk register rather than pretending they are gone.

- **Cloudflare**: runs the Worker, the containers and R2, and so processes every request and stores the documents. US company.
- **PlanetScale**, if you use the default database: stores the ledger. US company. Section 3 names the alternative.
- **Image distribution**: the app image is built from `docker/Dockerfile` by Wrangler or Workers Builds, or copied from the released image `ghcr.io/levelpartner/nonox` into your Cloudflare registry (cloudflare/README.md). The Auth and Storage containers are pulled from Docker Hub (`supabase/gotrue`, `supabase/storage-api`).
- **Fonts**: `next/font/google` downloads Inter, Geist Mono and Hedvig Letters Serif **at build time** and self-hosts them; browsers never call Google.
- **Email**: auth mail and invoice mail go through the provider you configure: your own SMTP relay (`EMAIL_PROVIDER=smtp`, for example a Swedish mail provider or an M365/Workspace relay), Cloudflare Email Sending (the same platform as the stack) or Resend (US). Pick SMTP for the shortest chain. Without a provider, invoices still download as PDF.
- **Telemetry**: none. There is no product analytics; no error-tracking integration (SELF-HOSTING.md, Error Tracking); there is no call-home licence check, by design.
- **Upstream services you opt into**: Enable Banking, Skatteverket, TIC, the migration gateway, Google OAuth for receipt hunt, Meta for WhatsApp (section 2). Unconfigured, they stay off.

## 7. Checklist

- [ ] Database chosen (PlanetScale in a European region, or your own Postgres with `pg_cron` and `pgvector`) and a DPA on file.
- [ ] `LOCATION_HINT` and the container region constraints set near the database.
- [ ] `npm run setup`, `npm run deploy` and `npm run migrate` done (cloudflare/README.md); `/api/health` green.
- [ ] `cloudflare/.secrets.local.json` backed up outside git.
- [ ] Yearly archive bucket created with a bucket lock rule; one export and one restore drill completed and timed (section 5).
- [ ] AI: either none (MCP-only deployment) or `AI_BASE_URL`/`AI_API_KEY`/`AI_MODEL` set and `npx tsx scripts/smoke-ai-provider.ts receipt.pdf` green.
- [ ] Email provider decided (your own SMTP relay, Cloudflare Email Sending, Resend, or none) and recorded in your register.
- [ ] Read the national cloud policy yourself: it is principles, not mandates. https://www.regeringen.se/informationsmaterial/2026/05/en-molnpolicy-for-sverige--for-okad-sakerhet-effektivitet-och-innovation-i-den-offentliga-forvaltningen/
