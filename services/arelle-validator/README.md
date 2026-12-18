# Arelle validator

The small service that lets the application run Arelle on an annual report
before it is filed with Bolagsverket. It is a container: run it as a
Cloudflare Container or on any container host.

An iXBRL document passes three checks before connected filing sends it:

1. the application's own rules (pre-flight),
2. **Arelle**, against the official taxonomy package,
3. Bolagsverket's own `kontrollera`.

Arelle is a Python program and the application runs on Node, so check 2 is a
call to this service (`src/lib/bokslut/ixbrl/validate/arelle-client.ts`). When
the service is not configured, cannot be reached or cannot reach a verdict, the
application blocks the filing: it never files a document Arelle has not seen.

## One rule, one home

What Arelle is asked and what fails a document is decided in
[`scripts/validate-ixbrl.mjs`](../../scripts/validate-ixbrl.mjs), the script
behind `npm run validate:ixbrl`. This service runs the same check and adds no
rule of its own:

- the same Arelle arguments, log format and taxonomy packages,
- the same three things fail a document: an `ERROR` or `CRITICAL` message,
  inconsistent duplicate facts, and a sum that does not add up.

`tests/test_script_parity.py` reads the script's source and fails when
`arelle_validator/core.py` says anything else. `tests/test_arelle_e2e.py` runs
both on the same documents and fails when their verdicts differ. So: **change
the script first, then `core.py`.**

Two things differ on purpose:

- Arelle runs offline (`--internetConnectivity offline`). It carries the XBRL
  schemas itself and the taxonomy package carries the rest, so a filing never
  waits on xbrl.org. The one verdict this can change is the strict way: a
  document that points at a schema outside the package fails here, where the
  script would go and fetch it.
- Each document is validated in its own process, in a folder of its own that is
  removed afterwards. This changes no verdict.

## The contract

```
POST /api/validate
Authorization: Bearer <token>
{ "filename": "arsredovisning.xhtml", "content_base64": "<the exact bytes>" }

200 { "ok": true|false,
      "validator_version": "arelle 2.48.0; service 1; taxonomi-paket-...zip",
      "issues": [ { "code": "...", "severity": "error"|"warning", "message": "..." } ] }
```

A verdict is always a 200, also for a document that fails (`ok: false`).
Everything else means no verdict was reached, and the application treats it as
"validator unavailable":

| Status | When |
| --- | --- |
| 400 | the body is not the JSON above |
| 401 | no token, or the wrong one |
| 405 | anything but a POST to the address, a GET of it included |
| 413 | a body over 4 MB or a document over 2.9 MB |
| 503 | no token is configured, Arelle or a taxonomy package is missing or cannot be read, Arelle gave no answer in 50 seconds, or anything else went wrong |

The application's client reads a 200 that does not say `ok: false` as a pass.
So the address answers a 200 to a validation and to nothing else: a redirect in
front of the service turns the client's POST into a GET of the same address,
and that is a 405. Keep it so when adding anything here.

The instance's own checks are asked for by name:

- `GET /api/validate?health=1`: is the instance complete (no token needed, no
  document involved).
- `GET /api/validate?deep=1`, with the token: the instance validates its
  built-in samples, one that must pass and one broken copy for each of the
  three failure rules. Each broken copy trips its own rule and no other, so a
  rule that stops working shows as a sample that passes. Then a pair for each
  other taxonomy a filing is checked against, K3's own package and the audit
  report's taxonomy (in K2's package): a document that must pass and a broken
  copy that only that taxonomy can tell from it, so an instance that cannot
  load either shows it here and not at a filing. A validator that answers
  "passed" because it checked nothing looks exactly like one that works; this
  is how to tell them apart. Run it after every deployment.

A 200 from either of the two carries one error in `issues`, `NOT-A-VERDICT`.
A redirect could lead the application's request to them as well, and with that
error the client reads their answer as failed, never as a pass.

Limits to know about:

- A document over 2.9 MB is refused (the request is kept under 4.5 MB, and
  the document travels as base64). The application allows 5 MB, as
  Bolagsverket does, so a document between the two cannot be filed, and the
  application shows it as the validator being unavailable. A report the
  application generates has no images and is some tens of kB.
- A document Arelle does not read as Inline XBRL (a plain web page, or a file
  whose `ix` namespace is misspelled) passes, here as in the script: Arelle
  has nothing to remark on. An annual report the application generates has
  been through the application's own pre-flight before this check. An audit
  report is the auditor's own file and gets no pre-flight, only a check of its
  shape, so for that file Bolagsverket's own check is what stops it.

## What is kept

Nothing. The document is written to a temporary folder for Arelle to read and
the folder is removed when Arelle is done, also when it fails. The log has one
line per request with the size, the time, the verdict and the number of issues:
never the document, its name or Arelle's messages (they can quote figures).
The token is not passed on to the Arelle process.

## Layout

| Path | What |
| --- | --- |
| `arelle_validator/core.py` | runs Arelle on one document and reads its log into a verdict |
| `arelle_validator/service.py` | the HTTP contract, with no web framework and no host in it |
| `arelle_validator/selftest.py` | the built-in samples (`samples/`: a K2 and a K3 annual report and an audit report, for one made-up company) |
| `serve.py` | the HTTP server, locally and in the container |
| `Dockerfile` | the container image: the service, Arelle and the taxonomy packages |
| `requirements.txt` | Arelle and what it installs, each at an exact version |

## Run it locally

Python 3.12, the version in `.python-version`.

```bash
cd services/arelle-validator
python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
ARELLE_VALIDATOR_TOKEN=local .venv/bin/python serve.py 8787
```

Point the application at it:

```bash
BOLAGSVERKET_ARELLE_VALIDATOR_URL=http://127.0.0.1:8787/api/validate
BOLAGSVERKET_ARELLE_VALIDATOR_TOKEN=local
```

## Tests

```bash
.venv/bin/python -m unittest discover -s tests -t .
```

`test_service.py`, `test_core.py` and `test_script_parity.py` need no Arelle.
`test_arelle_e2e.py` needs Arelle and Node 24: it validates every sample with
the service and with the unchanged script, does the same with the official K3
example (a K3 document NoNox did not generate), and has the application's
own client read the service's answers. It is skipped
when Arelle is not installed; with `REQUIRE_ARELLE=1` a missing Arelle fails
the run instead.

## Deploy

The service runs apart from the application, so the application's image stays
free of Python. The image holds the service, Arelle and the taxonomy packages,
copied from `docs/reference/bokslut/taxonomi/`, their one home, at build time.
Build it from the repository root, from a clean checkout of `main`:

```bash
docker build --platform linux/amd64 -f services/arelle-validator/Dockerfile -t nonox-arelle-validator .
docker run --rm -p 8787:8787 -e ARELLE_VALIDATOR_TOKEN=local nonox-arelle-validator
```

The server listens on port 8787 (`PORT`) on all interfaces and serves nothing
but the contract above: there are no files to download.

Configuration, on the container:

| Variable | What |
| --- | --- |
| `ARELLE_VALIDATOR_TOKEN` | the token callers must send. Without it the service refuses every validation. Store it as a secret. |
| `ARELLE_TIMEOUT_SECONDS` | optional; how long Arelle may take on one document (default 50, under the application's 60) |

And on the application: `BOLAGSVERKET_ARELLE_VALIDATOR_URL` (the full address,
ending in `/api/validate`) and `BOLAGSVERKET_ARELLE_VALIDATOR_TOKEN` (the same
token). On NoNox's Cloudflare deployment both go in the `APP_ENV_JSON` Worker
secret (`cloudflare/README.md`). To change the token, set the new value on both,
then restart the validator and the application. Until both run with the new
value every validation is refused, and filing is blocked.

### As a Cloudflare Container

A Cloudflare Container sits behind a Worker of its own. A minimal one, in a
folder of its own next to a copy of this repository:

```jsonc
// wrangler.jsonc
{
  "name": "nonox-arelle-validator",
  "main": "src/worker.ts",
  "compatibility_date": "2026-12-01",
  "containers": [{
    "class_name": "Validator",
    "image": "<repo>/services/arelle-validator/Dockerfile",
    "image_build_context": "<repo>",
    "instance_type": "standard-1",
    "max_instances": 3
  }],
  "durable_objects": { "bindings": [{ "name": "VALIDATOR", "class_name": "Validator" }] },
  "migrations": [{ "tag": "v1", "new_sqlite_classes": ["Validator"] }]
}
```

```ts
// src/worker.ts
import { Container, getRandom } from '@cloudflare/containers'

export class Validator extends Container<Env> {
  defaultPort = 8787
  sleepAfter = '10m'
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env)
    this.envVars = { ARELLE_VALIDATOR_TOKEN: env.ARELLE_VALIDATOR_TOKEN }
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    // One validation per instance where possible: Arelle uses a whole CPU for the whole run.
    return (await getRandom(env.VALIDATOR, 3)).fetch(request)
  },
}
```

Set the token with `npx wrangler secret put ARELLE_VALIDATOR_TOKEN`, deploy
with `npx wrangler deploy`, and give the Worker a route or custom domain. The
application's URL is then `https://<that host>/api/validate`. The first
request after the container has slept starts it, which adds some seconds.

Arelle uses a whole CPU for the whole run. When several validations share one
small instance they slow each other down (three at once on one shared CPU took
43 to 50 seconds each, close to the 50-second limit), so give the container at
least one full vCPU and spread concurrent requests over several instances.

After a deployment, `GET /api/validate?health=1` must answer 200,
`GET /api/validate?deep=1` with the token must answer 200 with the three good
samples (`good`, `k3-good`, `audit-report-good`) `passed` and the five broken
ones `failed`, and `GET /api/validate` must answer 405.

One validation takes about 6 seconds on a laptop.

## Upgrading Arelle or a taxonomy package

1. Change the script (`scripts/validate-ixbrl.mjs`) if the rule changes, and
   `core.py` to match.
2. For Arelle: install the new `arelle-release` in an empty Python 3.12
   environment and write the frozen versions to `requirements.txt`.
3. For a taxonomy package: add it under `docs/reference/bokslut/taxonomi/` and
   name it in the script and in `core.py`.
4. Run the tests with `REQUIRE_ARELLE=1`. A new Arelle can word or level a
   message differently, and the broken samples are what notices: each must
   still fail for its own reason.
5. Rebuild and deploy the image, then run the `deep=1` check.

## Licences

Arelle is Apache-2.0. What it installs is MIT, BSD, Apache-2.0, PSF-2.0,
MIT-CMU (Pillow) or MPL-2.0 (certifi). None of it is part of the application:
it is installed in this service only.
