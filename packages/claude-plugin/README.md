# NoNox plugin for Claude Code, Codex and Cursor

The official plugin for [NoNox](https://app.nonox.levelpartner.ai), the open-source Swedish bookkeeping platform. Installing it gives your agent two things at once:

1. **The connection**: the NoNox MCP server (150+ bookkeeping tools, resources, and loadable skills) via OAuth. No API key needed.
2. **The flows**: eight short workflow skills that follow the Swedish bookkeeping rhythm. Each one grounds itself in your company's live data, loads the product's Swedish accounting knowledge when it needs it, and stages every write for your approval. Nothing is ever booked without you saying yes.

## Install

### Claude Code

```text
/plugin marketplace add levelpartner/nonox
/plugin install nonox@nonox
```

Then run `/nonox:setup`. It connects the NoNox connector (`/mcp` → authenticate; no account yet? create it on that sign-in screen, with BankID or e-mail), and for a brand-new account it sets up the company right here in the conversation (company form, organisationsnummer, VAT, fiscal year), then hands you the bank and Skatteverket connect links. After that, `/nonox:start` orients you in the books.

### Codex

```bash
codex plugin marketplace add levelpartner/nonox
```

Then install **nonox** from the plugin list (`/plugins` in the Codex CLI, Plugins in the app) and sign in when it asks. Begin with the `start` skill: it checks the connection and, for a brand-new account, sets up the company in the conversation.

### Cursor

Import this repository as a team marketplace (Dashboard › Plugins & MCPs › Team Marketplaces › Add Marketplace › Import from Repo), or copy this folder to `~/.cursor/plugins/local/nonox` and reload the window. The plugin then shows under Customize: install it there and sign in to the `nonox` MCP server.

### Any other MCP client

The connection works without the plugin: add the server URL from [CONNECTORS.md](./CONNECTORS.md) to the client, or use the [`nonox-mcp`](https://www.npmjs.com/package/nonox-mcp) stdio bridge. The flows on the server (`nonox_list_skills`, `nonox_load_skill`) are the same ones these skills load.

## Skills

| Command | What it does |
|---|---|
| `/nonox:setup` | First run: connect (create the account if needed) and set up the company from the conversation |
| `/nonox:start` | Connect, orient, and surface what needs attention |
| `/nonox:start-company` | Start a new aktiebolag: interview, documents, verksamt.se, setup after registration |
| `/nonox:bookkeep` | Clear unbooked bank transactions and receipts (daily) |
| `/nonox:check` | Read-only health check with a prioritized fix list |
| `/nonox:month-close` | Close the month against the product's checklist |
| `/nonox:vat` | Prepare and reconcile the momsdeklaration |
| `/nonox:payroll` | Monthly salary run and AGI underlag |
| `/nonox:year-end` | Bokslut, readiness-gated |
| `/nonox:clients` | Every company on the connection in one table, urgency first; run one task for all of them |
| `/nonox:use` | Pin the current folder to one company (writes `.nonox.json`) |

The `/nonox:` prefix is how Claude Code spells them. In Codex and Cursor the same skills are named `start`, `start-company`, `bookkeep`, `check`, `month-close`, `vat`, `payroll`, `year-end` and `clients`. `setup` and `use` are commands, which Claude Code and Cursor load from `commands/`; in Codex, `start` covers the first run, and a `.nonox.json` file with `{ "company_id": "...", "name": "..." }` in a folder pins it the same way `/nonox:use` does.

The skills are deliberately thin: the deep procedural and regulatory content (month-end checklist, VAT rutor, payroll rules, bokslut law) lives server-side in NoNox and is loaded at need via `nonox_load_skill`, so it is always in sync with the product and tailored to your company. `nonox_list_skills` shows everything available.

## How writes work

Every write that touches the books stages a **pending operation** with a preview instead of booking directly. A few writes outside the ledger (uploading a document, saving a memory, creating the company after your confirm) run at once. Claude shows you the preview; nothing is booked until you approve it, under Att göra › Rutin in NoNox or, on a connection where you ticked Approve, in chat through `nonox_approve_pending_operation`. Period locks and Swedish accounting law (immutable vouchers, balanced entries, sequential voucher numbers) are enforced by the product itself.

## Several companies, one connection

The connection belongs to you, not to a company: one sign-in reaches every company you are a member of, and every tool result starts with `company: { company_id, name, is_default }` so you always see whose books an answer came from. When you have more than one company, the flows ask once which company the task concerns (or whether it spans all of them) before writing anything.

Skip that question by pinning a folder:

```text
/nonox:use Nordic Kaffe AB
```

It writes `.nonox.json` in the current folder (`{ "company_id": "...", "name": "Nordic Kaffe AB" }`), and every flow started from that folder, or any folder below it, targets that company. Run it again to re-pin, delete the file to unpin.

For a byrå the pattern is one folder per client: `klienter/nordic-kaffe/`, `klienter/bergs-bygg/`, each pinned with `/nonox:use`. Open the client's folder and `/nonox:bookkeep` or `/nonox:vat` already knows whose books it is in. From any folder, `/nonox:clients` gives the whole portfolio in one table (unbooked, inbox, next deadline, last booked), most urgent first, and "kör momskollen för alla" runs one read tool per client or stages one write per client as a batch that you approve per company or all at once. High-risk operations are always approved one by one.

## Self-hosted

Point the MCP connection at your own instance instead: remove the bundled server and add your own with `claude mcp add --transport http nonox "https://your-host/api/extensions/ext/mcp-server/mcp"` (Codex: `codex mcp add nonox --url "https://your-host/api/extensions/ext/mcp-server/mcp"`), or use the [`nonox-mcp`](https://www.npmjs.com/package/nonox-mcp) stdio bridge with your existing NoNox API key.

## What each client reads

| File | Read by |
|---|---|
| `.claude-plugin/plugin.json`, `.mcp.json` | Claude Code |
| `plugin.json`, `mcp.json` (Agent Plugins format) | Codex, Cursor |
| `.cursor-plugin/plugin.json` | Cursor |
| `skills/` | all three |
| `commands/` | Claude Code, Cursor |

The three manifests carry the same name and version, and both MCP files point at the same server.

## Disclaimer

This plugin is not legal, tax, or audit advice. Output is underlag for you and your accountant. Nothing is filed or sent anywhere automatically.

## License

The plugin in this directory is MIT licensed; see [LICENSE](./LICENSE). The NoNox platform it connects to is a separate work, also MIT licensed under the [LICENSE](../../LICENSE) at the repository root.
