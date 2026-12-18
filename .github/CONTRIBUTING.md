# Contributing to NoNox

Thank you for your interest in contributing to NoNox. This guide covers the development workflow, coding standards, and submission process.

Everyone interacting in the project is expected to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## Getting Started

1. Fork the repository and clone your fork
2. Install dependencies: `npm install`
3. Run the tests: `npm test`

Most changes need nothing more: the unit tests mock the database (`tests/helpers.ts`), so `npm test`, `npm run lint`, `npm run check:types` and `npm run check:guards` run without a backend.

## Database Tests

Triggers, RPCs and RLS policies are tested against real Postgres in `*.pg.test.ts` files (`npm run test:pg`). The suite runs only when `DATABASE_URL` is set. Run it the way CI does (`.github/workflows/ci.yml`, job `pg-real`):

```bash
docker run -d --name nonox-pg -p 5432:5432 -e POSTGRES_PASSWORD=postgres supabase/postgres:15.8.1.060
export DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -f tests/pg/bootstrap.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -f supabase/bootstrap.sql
scripts/ci/replay-migrations.sh supabase/migrations/*.sql
npm run test:pg
```

If you would rather not run Postgres yourself, open the pull request: CI runs the same suite.

## Running the App

NoNox runs only on Cloudflare. To click through a change, deploy your own stack from [cloudflare/README.md](../cloudflare/README.md) (Workers Paid plan and a domain on Cloudflare), then point the dev server at it:

1. Copy `.env.example` to `.env.local`
2. Set `NEXT_PUBLIC_SUPABASE_URL` to `https://api.<your domain>`, and `NEXT_PUBLIC_SUPABASE_ANON_KEY` and `SUPABASE_SERVICE_ROLE_KEY` to `ANON_KEY` and `SERVICE_ROLE_KEY` from `cloudflare/.secrets.local.json`
3. Set `PERSONNUMMER_ENCRYPTION_KEY` and `CRON_SECRET` to the values in the same file
4. Start the dev server: `npm run dev`

Use a deployment with test data only: the dev server works on the real database.

## Development Workflow

1. Create a branch from `main` with a descriptive name
2. Make your changes following the code style below
3. Run the full check suite before submitting:

```bash
npm run lint
npm run check:types    # npm test does not type-check
npm run check:guards   # ratchet guards; each failure prints its fix
npm test
npm run build
```

   CI also checks that generated files are current (`skills:check`, `taxonomy:check`, `apiskill:check`, `notice:check`) and validates `packs/` and `registry/`; each prints the command that regenerates it.

4. Commit using Conventional Commits:
   - `feat:` new feature
   - `fix:` bug fix
   - `refactor:` code restructuring
   - `test:` adding or updating tests
   - `docs:` documentation changes

## Contributor License Agreement

Before we can merge your first pull request, you sign the [NoNox Contributor License Agreement](../CLA.md) once. The CLA Assistant bot posts a link in the pull request, and you accept the agreement there with your GitHub account.

The agreement is a licence, not a transfer: you keep the copyright in your work. It lets levelpartner.ai offer the project under other licences too, and NoNox promises that every contribution stays available under an open-source licence. If you contribute for a company, write to support@nonox.levelpartner.ai first.

Contributions merged before the agreement was introduced were made under the [Developer Certificate of Origin](DCO), which still applies to them. Signing off commits with `git commit -s` is still welcome.

## Pull Requests

- Keep PRs focused on a single change
- Include a clear description of what and why
- Ensure CI passes (the core build resets extensions to empty, so core code must compile standalone)
- Link related issues if applicable

## AI-Assisted Contributions

You may use AI tools (coding agents, chat assistants, completion) to prepare a contribution. These rules apply to every pull request made with their help:

- **Disclose it.** Say in the pull request which tools you used and for what; the pull request template has a checkbox for it.
- **A human author is accountable.** You have read every line you submit, understand it, can explain it in review, and answer for it as your own work.
- **Small, focused pull requests with tests.** One change per pull request, with tests for new or changed logic (the Definition of Done in [CLAUDE.md](../CLAUDE.md) lists them).
- **No bulk or autonomous agent pull requests from outside contributors.** A person drives every pull request; an agent does not open pull requests on its own, and one issue does not become a batch of generated pull requests.
- **At most 3 open pull requests per outside contributor.** Open the next one when an earlier one is merged or closed.
- **The CLA applies** to AI-assisted work like any other; section 6 of the [CLA](../CLA.md) covers material produced with an AI tool.

Pull requests that do not follow these rules may be closed without review. Agents working in this repository read [CLAUDE.md](../CLAUDE.md) or [AGENTS.md](../AGENTS.md).

## Extension Development

See the [architecture guide](../docs/architecture.md) and [extension guide](../docs/EXTENSIONS.md) for the full extension architecture. Quick start:

```bash
npx tsx scripts/create-extension.ts --name my-ext --sector general --category operations --description "..."
```

Then add `"my-ext"` to `extensions.config.json` and run `npm run setup:extensions`.

Constraints:
- Extensions cannot use dynamic imports (Next.js bundling requirement)
- Core must build and run with zero extensions enabled
- Never import from `@/extensions/` in core code

## Community Registry

The registry at [nonox.levelpartner.ai/community/registry](https://app.nonox.levelpartner.ai/community/registry) (skills, MCP servers, workflows and apps built on NoNox) is sourced from the [`registry/`](../registry/) directory in this repo. To list something you built, add an MDX entry there by PR; see [registry/README.md](../registry/README.md) for the format and run `npm run validate:registry` for the local check. No code changes needed.

## What Not to Do

- **Don't modify enforcement triggers** in migration 017 (legally required for Swedish accounting law)
- **Don't insert directly into journal tables**: use the engine functions in `src/lib/bookkeeping/engine.ts`
- **Don't break the core/extension boundary**: core must compile standalone without extensions
- **Don't edit or delete posted journal entries**: correct them by storno (`reverseEntry()`, `correctEntry()`) or the inline rättelse RPCs

## Code Style

- TypeScript strict mode, no `any` unless unavoidable
- English for all code, comments, and commit messages
- `roundOre()` from `src/lib/money.ts` for monetary rounding, never `toFixed()` or a hand-rolled `Math.round(x * 100) / 100`
- Account numbers are strings (`'1930'`, not `1930`)
- All shared types go in `src/types/index.ts`

## Questions?

Open an issue on GitHub. For security vulnerabilities, see [SECURITY.md](SECURITY.md).
