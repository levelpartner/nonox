# Logging and Observability Pipeline

This document states what is logged in production, where each record goes,
and the non-negotiable redaction contract for anything that forwards log data
to a third party.

## What is logged and where

### Server log lines: container logs

- `src/lib/logger.ts` (`createLogger()`) writes one record per line to
  stdout/stderr. In production each record is a JSON object: `level`,
  `module`, `msg`, `ts`, the bound context (`requestId`, `userId`,
  `companyId`, `operation`, ...) and, for an error, `err` with its name,
  message and code. Stacks are stripped from these lines. Development prints
  pretty text; tests print error-level lines only.
- The message, the context and every argument are redacted (see below) before
  the line is written.
- On hosted (Cloudflare) these lines land in the App container's logs and
  stay there for the platform's retention window. No log drain is configured: nothing
  forwards these lines to another store.
### Errors: provider-agnostic sink, no adapter

- Every error-level logger record, and every record flagged `alert: true` at
  any level, goes to the provider-agnostic sink
  (`src/lib/observability/sink.ts`). No adapter ships with the app, so the
  sink is a no-op and nothing leaves the process. Cron handlers await
  `flushObservability()` before they return
  (`src/lib/api/with-cron-context.ts`).

### Accounting audit trail: Postgres

- Database triggers (`write_audit_log()`) write compliance-relevant mutations
  to the `audit_log` table. Rows cannot be updated or deleted
  (`audit_log_immutable()`). This is application data in the database, not
  part of the log pipeline above.

### Self-hosted

- Log lines go to the container's stdout/stderr (visible with `npx wrangler tail` and in
  Workers observability) and nowhere else.

### Alerting

- `alert: true` marks a record a human must act on and forwards it to the sink
  at any level. Whether an event notifies anyone depends on the adapter an
  operator registers and the alerts configured there.

## Redaction contract (GDPR, non-negotiable)

`src/lib/observability/redact.ts` is the single source of truth for what must
never leave the process in clear text: a key denylist (passwords, tokens,
IBAN, personnummer, ...), a personnummer regex applied to every string, and
substring patterns for emails, Swedish IBANs, and API keys (the `nonox_` prefixes).

Structural guarantees, verified in the code:

- Every public entry point of the sink module (`captureException`,
  `captureMessage`) runs `redact()` / `redactString()` on the error, the
  message, and the context BEFORE the registered adapter sees anything. There
  is no code path from application data to a vendor that skips redaction.
- Adapters receive errors already serialized and redacted as plain objects,
  never live `Error` instances, and must not re-fetch original values.
- `redact()` is idempotent, so double-redaction on records the logger already
  cleaned is safe and is intentionally not "optimised away".

Rules for anyone adding an adapter or a new emission path:

1. Never call a vendor SDK directly from application code. Route through
   `captureException` / `captureMessage` so redaction stays structural.
2. A browser-side adapter (one reading `NEXT_PUBLIC_OBSERVABILITY_DSN`) ships
   data straight from the user's browser to the vendor and bypasses every
   server-side control. It MUST apply the same redaction module before
   emitting: import from `src/lib/observability/redact.ts` and run all payloads
   through `redact()` / `redactString()` client-side. Do not register a
   browser adapter that forwards raw console or log payloads.
3. Do not add a log emission path (new logger, direct `console.*` forwarding,
   CI log shipping, a log drain) that reaches a third party without going
   through the redact module first.

The redaction behavior is pinned by unit tests under
`src/lib/observability/__tests__/`; extend them when the denylist or patterns
change.
