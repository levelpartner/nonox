---
description: Pin this folder to one NoNox company. Writes .nonox.json in the working directory so every NoNox flow started here targets that company.
argument-hint: [company name or organisationsnummer]
---

Pin the current working directory to one NoNox company. Argument: `$ARGUMENTS`.

## Steps

1. Call `nonox_list_companies`.
2. Match the argument against `name` and `org_number`: case-insensitive substring, ignoring spaces and hyphens in the organisationsnummer. No argument: list the companies (name, organisationsnummer, role, default marker) and ask which one. Several matches: list them and ask. No match: say so and list what exists; never guess.
3. Write `.nonox.json` in the current working directory with exactly this shape, values taken from the list:

   ```json
   { "company_id": "<company_id>", "name": "<name>" }
   ```

   If the file already exists, say which company it pointed at and replace it.
4. If the folder is a git repository and `.nonox.json` is not already ignored, ask whether to add it to `.gitignore` (it is a local pointer, not project source). Add it only if the user agrees.
5. Confirm in one line: company name, organisationsnummer, the path written, and that every NoNox flow started from this folder now targets that company. `/nonox:use` again re-pins; deleting the file unpins.

## Rules

- The company comes from the list, never from memory or from the argument text alone.
- This command writes one local file and nothing in NoNox.
- Flow names: `/nonox:<name>` is how Claude Code spells this plugin's flows. In another client, use the skill or command named `<name>`, and give the user the name that client shows.
