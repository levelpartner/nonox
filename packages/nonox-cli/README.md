# nonox

Command-line client for [NoNox](https://nonox.levelpartner.ai), Swedish double-entry bookkeeping. It runs every NoNox tool from a terminal, a script, or a coding agent's shell (Claude Code, Codex, Cursor).

It is a thin client over the same hosted endpoint as the NoNox MCP connector: the same tools, the same permissions, and the same approval step. Writes are staged; nothing is booked until the user approves.

## Install

```sh
npm install -g @levelpartner/nonox
```

Needs Node.js 20 or later. `npx @levelpartner/nonox ...` also works, but starts slower on every call.

## Sign in

```sh
nonox login
```

The browser opens the NoNox consent page, the same one the Claude and ChatGPT connectors use. Every permission your role allows is ticked except Approve (Godkänn); untick what you do not want, choose read only, or tick Approve to let the CLI approve what it stages. With several companies you choose the access per company.

If the browser cannot reach this machine (SSH, a container, an agent's sandbox), or with `--no-browser`, the browser ends on a page that cannot load: copy that page's whole address and paste it into the terminal.

Run `nonox login` yourself, in your own terminal. In Claude Code: `! nonox login`.

The sign-in is saved in `~/.config/nonox/credentials.json` (`$XDG_CONFIG_HOME`, or `%APPDATA%\nonox` on Windows), readable only by you. `nonox logout` removes it from this computer; the key keeps working until you disconnect it under Agents › Connect an agent (`/settings/api`), and logout prints which key to look for.

For CI and servers, set `NONOX_API_KEY` to an API key from Agents › Connect an agent (the Developers group) instead of logging in.

## Use

```sh
nonox status                              # server, sign-in, companies
nonox guide                               # how to work with NoNox
nonox tools faktura                       # search every tool
nonox describe list_invoices              # one tool's input schema
nonox call list_invoices '{"limit": 5}'   # run a tool
```

Tool names work with or without the `nonox_` prefix, with `-` or `_`.

Arguments are one JSON object: inline, from a file with `'@args.json'`, or from standard input with `-`:

```sh
nonox call create_customer - <<'EOF'
{"name": "Åkeri AB", "customer_type": "swedish_business", "org_number": "5560000000"}
EOF
```

There are no `--flag` arguments for tool inputs on purpose: account numbers such as `"1930"` are strings, and guessing types would break them.

The result is JSON on stdout (indented in a terminal, one line in a pipe). Notes go to stderr.

### Writes and approval

A write stages a pending operation and shows a preview. The CLI then prints the link to approve it in the browser (`/pending`) and, when the sign-in has the Approve permission, the exact command that approves it. Approve only when the user says so. For a high-risk operation (a voucher, a correction, a year-end close) show the user the preview, get an explicit yes, and only then add `"confirmed": true` to the approve arguments. A posting is corrected afterwards with rättelse or storno; only a send, filing, close or delete cannot be taken back.

### Companies

`--company <id>` or `NONOX_COMPANY=<id>` pins every call to one company. Find the ids with `nonox call list_companies`. A value that is not a company id is refused.

### Long calls

A long call (the audit package) runs as a task on the server. The CLI prints the task id and waits; if it is interrupted, `nonox task <id>` picks it up again. Tasks are kept for an hour.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | OK, including a staged write |
| 1 | The tool answered with an error (`{"error": ...}` on stderr) |
| 2 | Usage: bad command, arguments, tool name or company id |
| 3 | Not signed in, or the sign-in has ended: run `nonox login` |
| 4 | Server or network problem, or the rate limit (by default 100 calls a minute per key) |

## Other servers

`--url` or `NONOX_URL` takes the app address (`https://app.example.se`) or the full MCP URL, the same variable the `nonox-mcp` bridge uses. Self-hosted installations work the same way.

## Limits in 0.1

- No proxy support (`HTTPS_PROXY` is ignored).
- Windows PowerShell 5.1 can strip the quotes inside an argument and turns å, ä and ö into `?` when piping. Put the JSON in a UTF-8 file and pass `'@args.json'` (quoted, or PowerShell reads `@` as splatting).

## Releasing

Published to npm by the `Publish packages to npm` workflow (`.github/workflows/npm-publish.yml`), never by hand. Bump the version in both `package.json` and `lib/version.mjs` (a test checks that they match; the server logs the version as part of the client name), then merge to `main`: the workflow publishes any version that is not on npm yet, with provenance. The `NPM_TOKEN` secret needs write access to `nonox` (see Releasing in `packages/nonox-mcp/README.md`).

## License

MIT
