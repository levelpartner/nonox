# Running NoNox on Cloudflare

Everything runs on your Cloudflare account. This folder holds the gateway Worker, the Container definitions and the scripts that set up the database.

## Architecture

| Piece | Cloudflare product | Image / code |
| --- | --- | --- |
| Gateway, routing, CORS | Worker | `src/worker.ts` |
| NoNox app (Next.js) | Container `App` (standard-2) | built from `../docker/Dockerfile` |
| Auth (sign-in, MFA, sessions) | Container `Auth` (basic) | `supabase/gotrue` |
| Data API | Container `Rest` (basic) | `postgrest/postgrest` |
| Files API | Container `Storage` (basic) | `supabase/storage-api`, files in R2 |
| Documents and archive | R2 bucket | `nonox-storage` |
| Database | PlanetScale Postgres via Cloudflare (Hyperdrive dashboard) | `../supabase/migrations` |
| 71 scheduled jobs | Cron Trigger, every minute | `src/jobs.ts`, generated from `crontab` |

`app.<domain>` goes to the app. `api.<domain>/auth/v1`, `/rest/v1` and `/storage/v1` go to the three Supabase-compatible services, exactly as a Supabase project would serve them, so the application code does not change. Each Container sleeps after 30 minutes without traffic and starts again on the next request (a few seconds).

The database is not in a Container because Container disks are temporary. PlanetScale Postgres is created from the Cloudflare dashboard and billed on your Cloudflare invoice.

## Requirements

- Cloudflare account on **Workers Paid** (Containers need it) and a domain on Cloudflare.
- Node.js 22+ with npm 11+ (Node 24 ships it; on Node 22 run `npm install -g npm@11`), `psql` (PostgreSQL client 16+).
- Docker or a compatible engine to build the app image when you deploy from your machine, or Workers Builds (see below).

## First deployment

```bash
cd cloudflare
npm install
npx wrangler login
```

1. **Database.** Cloudflare dashboard → *Workers & Pages → Hyperdrive → Create PlanetScale database*. Engine Postgres, plan PS-5 (or the HA plan for production), region close to your users. Then in the PlanetScale dashboard: *Settings → Extensions*, enable **pg_cron** (needs a restart) and **pgvector**. Copy the connection string of the default `postgres` role, port 5432.
2. **R2 credentials.** Cloudflare dashboard → *R2 → Manage API tokens → Create API token*, permission *Object Read & Write*. Copy the Access Key ID and Secret Access Key.
3. **`.dev.vars`** in the repository root (never committed):
   ```bash
   DATABASE_URL=postgresql://postgres:<password>@<host>:5432/postgres?sslmode=require
   R2_ACCESS_KEY_ID=<access key id>
   R2_SECRET_ACCESS_KEY=<secret access key>
   # Optional: AI features in the app (receipt reading, suggestions, chat)
   # ANTHROPIC_API_KEY=<key>
   # Optional extra environment for the app container, as one JSON object:
   # APP_ENV_JSON={"BRANDING_SUPPORT_EMAIL":"support@example.se","BRANDING_LEGAL_ENTITY":"Example AB"}
   ```
4. **Domain.** In `wrangler.jsonc` replace `app.example.com` and `api.example.com` (in `vars` and `routes`) and put your account ID in `R2_ENDPOINT`.
5. **Run:**
   ```bash
   npm run setup    # generates keys, creates DB roles + schemas, R2 bucket, uploads secrets
   npm run deploy   # deploys the Worker and the four Containers (first deploy: several minutes)
   npm run migrate  # waits for Auth and Storage, then applies the app's migrations
   ```

`npm run setup` stores the generated JWT secret, API keys and database role passwords in `cloudflare/.secrets.local.json` (gitignored). Back that file up: losing the JWT secret signs every user out and invalidates API keys.

## Configuration

| Where | What |
| --- | --- |
| `wrangler.jsonc` → `vars` | `APP_HOST`, `API_HOST`, `BRAND_NAME`, `DISABLE_SIGNUP`, `AUTH_AUTOCONFIRM` (`"true"` skips email confirmation until an email provider is set), `LOCATION_HINT` (Durable Object region near your database, e.g. `weur`, `enam`; pages make many sequential queries, so distance adds up; also add `"constraints": { "regions": ["WEUR"] }` to each container so the containers run there too), `R2_BUCKET`, `R2_ENDPOINT` |
| Worker secret `APP_ENV_JSON` | Any extra app environment variable as JSON: branding addresses, email provider, AI, integrations. See `../.env.example` for every option. |

### Email

Auth emails (confirm sign-up, reset password, magic link) are sent by the app through the Auth "send email" hook, so set an email provider. Cloudflare Email Sending (recommended, same platform): onboard the sending domain under Email, Email Sending, create a token with "Email Sending Write", put `CLOUDFLARE_EMAIL_API_TOKEN`, `CLOUDFLARE_EMAIL_ACCOUNT_ID` and `CLOUDFLARE_EMAIL_FROM` in `.dev.vars` and rerun `npm run setup`. Or, in `APP_ENV_JSON`: `EMAIL_PROVIDER=smtp` with `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASS`, `SMTP_FROM_EMAIL`, or Resend (`RESEND_API_KEY`, `RESEND_FROM_EMAIL`).

To show the app inside another web app's iframe, put `NONOX_FRAME_ANCESTORS` in `.dev.vars` (one or more https origins, separated by spaces or commas, for example `https://app.example.com`) and rerun `npm run setup`. The app then allows those origins in its Content-Security-Policy `frame-ancestors` and hides its own icon rail when framed. Without it, the app refuses every frame.

### AI on Cloudflare

Document reading and the assistant run on any OpenAI-compatible endpoint, including Workers AI:

```json
{
  "AI_BASE_URL": "https://api.cloudflare.com/client/v4/accounts/<ACCOUNT_ID>/ai/v1",
  "AI_API_KEY": "<API token with Workers AI permission>",
  "AI_MODEL": "@cf/meta/llama-4-scout-17b-16e-instruct"
}
```

The MCP server needs no AI provider at all.

## Deploying released images without Docker

Wrangler deploys registry images without Docker. To use that, set the repository variable `CLOUDFLARE_REGISTRY_PUSH=true` and give the `cloudflare-registry` environment the secrets `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`. Each `v*` release then also pushes `nonox-app:<version>` and `nonox-rest:<version>` to your Cloudflare registry (job "Copy to Cloudflare registry" in `docker-publish.yml`). Point the App and Rest containers in your `wrangler.jsonc` at `registry.cloudflare.com/<account id>/nonox-app:<version>` and `.../nonox-rest:<version>` and run `npx wrangler deploy` from any machine.

## Building with Workers Builds

Connect the repository to the `nonox` Worker in the dashboard (*Settings → Builds*) with root directory `cloudflare`, build command `npm install --no-fund --no-audit`, and deploy command `npx wrangler deploy`. The app image build needs a lot of memory. If it hits the 8 GB / 20 minute Workers Builds limits, build the image elsewhere (GitHub Actions or locally with Docker), push it with `npx wrangler containers push nonox-app:<tag>`, and set the `App` container `image` to `registry.cloudflare.com/<ACCOUNT_ID>/nonox-app:<tag>`.

## Upgrades

```bash
git pull
cd cloudflare && npm run deploy && npm run migrate
```

`npm run migrate` records every applied file in `nonox_meta.applied_migrations` and applies only new ones.

## Scheduled jobs

The schedule lives in `../cron.json`. `npm run crontabs:generate` (repository root) writes `crontab` from it, and `node cloudflare/scripts/gen-jobs.mjs` turns that into `src/jobs.ts`, the list the Worker's one-minute Cron Trigger checks. Each due job is an authenticated request to the app (`CRON_SECRET`). Both generated files are committed, so a normal deploy needs neither command.

## Backups

PlanetScale takes automatic daily backups of the database. Documents live in R2. For the seven-year BFL archive, also follow the yearly export in `../docs/SOVEREIGN.md` (section 5) and keep a copy in an R2 bucket with a retention lock (bucket lock rules).

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `503 Service is starting` | A container is cold-starting. First deploy: wait a few minutes. `npx wrangler tail` shows the logs. |
| Sign-in fails with "Database error" | `npm run setup` was not run, or `AUTH_DB_URL` is wrong. Auth logs: `npx wrangler tail`. |
| `permission denied` (42501) everywhere | Migrations ran without `supabase/bootstrap.sql`. Start again on an empty database. |
| pg_cron migration fails | Enable pg_cron in the PlanetScale dashboard before `npm run migrate`. |
