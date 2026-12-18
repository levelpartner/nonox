---
description: Connect NoNox (create the account if needed) and set up the company from this conversation. Run once after installing the plugin.
---

The user just installed the NoNox plugin, or asked to get set up. Take them from "not connected" to "books are running" without sending them to the website first. Everything below happens in this conversation except the steps that legally need a human with BankID in a browser: creating the account, approving a bank consent, authorising Skatteverket.

## Step 1: connect

Call `nonox_get_agent_briefing`.

- If it succeeds, the user is connected and has a company: say so, summarise the company in one line (name, form, method, VAT period), and stop here. Point at `/nonox:start` for orientation.
- If it fails with an authentication error, the connector is not connected yet. Tell the user: run `/mcp`, pick **nonox**, and authenticate (in a client without `/mcp`, use that client's sign-in for the `nonox` MCP server). The browser opens NoNox's sign-in. **No account yet? Create it right there** ("Skapa konto"): BankID is fastest (about a minute, no e-mail confirmation); e-mail + password also works and asks for a 2FA app before consent. On the consent screen, every permission except **Agentförslag: godkänn** is pre-ticked; leave **Företag: skriv** ticked so the company can be created from here. Then continue with Step 2.
- If it fails with `NO_COMPANY_YET`, the account exists but has no company yet: continue with Step 2.

## Step 2: set up the company

Call `nonox_load_skill("onboarding")` and follow it. In short: ask for the **organisationsnummer** first and call `nonox_lookup_company`; the public registry answers most of the form (name, address, F-skatt, VAT status, legal form, fiscal year), so present those as facts to confirm and ask only what `still_to_ask` lists (typically only the moms period; the accounting method defaults by company form and is confirmed in the preview). Then call `nonox_create_company` **without** `confirm` to get a preview, read the preview back in plain Swedish, and only after an explicit "ja" call it again with `confirm: true`.

Rules the tool enforces, so do not argue with them: a VAT-registered company needs both an organisationsnummer and a moms period; F-skatt must be stated, never assumed; an enskild firma always runs on the calendar year.

## Step 3: connections

Call `nonox_connect_bank` and `nonox_connect_skatteverket`. Each returns a status and a link. The user opens the link in a browser where they are logged in to NoNox, approves with BankID, and comes back. Neither is mandatory to start: bank statements can also be imported as files, and declarations can always be downloaded and filed manually.

## Step 4: hand over

Call `nonox_get_agent_briefing` again to confirm the company is live, then point at the flows: `/nonox:bookkeep` once transactions arrive, `/nonox:check` for a health check, `/nonox:start` any time for orientation.

## Rules

- Never create a company "to try things out" for a real organisation: bookkeeping duty starts the moment it exists. Use the sandbox in the web app for demos.
- Never guess company facts. Every value in the preview came from the user or from the organisationsnummer lookup.
- Every bookkeeping write in NoNox stages for the user's approval; nothing is booked on its own.
- Flow names: `/nonox:<name>` is how Claude Code spells this plugin's flows. In another client, use the skill or command named `<name>`, and give the user the name that client shows.
- Company context: if the working directory (or a parent, nearest wins) contains `.nonox.json` with `{ "company_id": "<uuid>", "name": "<name>" }`, pass that `company_id` on every company-scoped call and say the company name once at the start. Otherwise, if `nonox_list_companies` is among your tools, the account reaches several companies: call it and ask once which company the task concerns (or whether it spans all of them) before any write, never write to a company the user did not name, and read back the `company: { company_id, name, is_default }` block that opens every result whenever it is not the company they named. If `nonox_list_companies` is not among your tools, the account has one company: results carry no company block and none of this applies.
