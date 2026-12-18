#!/usr/bin/env node
/**
 * nonox-mcp: Connect an MCP client to your NoNox bookkeeping account.
 *
 * Usage in claude_desktop_config.json:
 * {
 *   "mcpServers": {
 *     "nonox": {
 *       "command": "npx",
 *       "args": ["-y", "nonox-mcp"],
 *       "env": {
 *         "NONOX_API_KEY": "nonox_sk_..."
 *       }
 *     }
 *   }
 * }
 */

import { readFileSync } from 'node:fs'

const API_KEY = process.env.NONOX_API_KEY
const DEFAULT_MCP_URL =
  'https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp'

function resolveMcpUrl(rawUrl) {
  try {
    const url = new URL(rawUrl)
    if (url.protocol !== 'http:' && url.protocol !== 'https:') {
      throw new Error('unsupported protocol')
    }
    return url.toString()
  } catch {
    process.stderr.write('nonox-mcp: NONOX_URL must be a valid HTTP(S) URL\n')
    process.exit(1)
  }
}

// Optional company pin: NONOX_COMPANY=<company id> pins the whole
// connection to one company (the server hides the company switch and refuses
// calls for any other company). A value that is not a UUID is a hard error:
// a pin exists to narrow the connection, so a typo must never fall open to
// the key's unrestricted default scope.
const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const rawCompany = process.env.NONOX_COMPANY
const COMPANY = rawCompany ? rawCompany.trim().toLowerCase() : undefined
if (COMPANY !== undefined && !UUID_RE.test(COMPANY)) {
  process.stderr.write(
    'Error: NONOX_COMPANY must be a company id (UUID, from nonox_list_companies).\n' +
      'Refusing to start: an invalid pin would connect with the key\'s full company scope.\n'
  )
  process.exit(1)
}

function withCompanyPin(rawUrl) {
  if (!COMPANY) return rawUrl
  const url = new URL(rawUrl)
  url.searchParams.set('company', COMPANY)
  return url.toString()
}

const MCP_URL = withCompanyPin(resolveMcpUrl(process.env.NONOX_URL || DEFAULT_MCP_URL))

// Optional distribution-channel marker (for example, "claude-desktop").
// Forwarded for telemetry only and never used for authentication or behavior.
const rawClient = process.env.NONOX_CLIENT
const CLIENT =
  rawClient && /^[A-Za-z0-9._-]{1,64}$/.test(rawClient) ? rawClient : undefined
if (rawClient && !CLIENT) {
  process.stderr.write(
    'nonox-mcp: ignoring NONOX_CLIENT: must match [A-Za-z0-9._-]{1,64}\n'
  )
}

// A value reduced to [A-Za-z0-9._-], at most 64 characters: a valid
// User-Agent product token. Undefined when nothing is left.
function toUserAgentToken(value) {
  if (typeof value !== 'string') return undefined
  const token = value
    .replace(/[^A-Za-z0-9._-]+/g, '-')
    .replace(/^-+/, '')
    .slice(0, 64)
    .replace(/-+$/, '')
  return token || undefined
}

function readPackageVersion() {
  try {
    const pkg = JSON.parse(
      readFileSync(new URL('./package.json', import.meta.url), 'utf8')
    )
    return toUserAgentToken(pkg.version) ?? 'unknown'
  } catch {
    return 'unknown'
  }
}

// User-Agent: `nonox-mcp/<version>`, and from the MCP client's initialize
// request on `nonox-mcp/<version> (<name>/<version>)` from its
// clientInfo. Telemetry only, like NONOX_CLIENT; when that marker is set,
// clientInfo is not read.
const BASE_USER_AGENT = `nonox-mcp/${readPackageVersion()}`
let userAgent = BASE_USER_AGENT

function noteClientInfo(message) {
  if (CLIENT || !message || typeof message !== 'object') return
  if (message.method !== 'initialize') return
  const info = message.params && message.params.clientInfo
  if (!info || typeof info !== 'object') return
  const name = toUserAgentToken(info.name)
  if (!name) return
  const version = toUserAgentToken(info.version)
  userAgent = `${BASE_USER_AGENT} (${version ? `${name}/${version}` : name})`
}

if (!API_KEY) {
  process.stderr.write(
    'Error: NONOX_API_KEY is required.\n' +
      'Get your API key at: https://app.nonox.levelpartner.ai/settings/api\n' +
      '\n' +
      'No API key (or no account yet)? Connect over OAuth instead; the sign-in\n' +
      'screen lets you create the account, and setup continues in the chat:\n' +
      '  claude mcp add --transport http nonox \\\n' +
      '    "https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp"\n' +
      '  codex mcp add nonox --url \\\n' +
      '    "https://app.nonox.levelpartner.ai/api/extensions/ext/mcp-server/mcp"\n' +
      '  Claude.ai / Desktop: Settings > Connectors > Add custom connector with that URL.\n' +
      '\n' +
      'Add it to your Claude Desktop config:\n' +
      '{\n' +
      '  "mcpServers": {\n' +
      '    "nonox": {\n' +
      '      "command": "npx",\n' +
      '      "args": ["-y", "nonox-mcp"],\n' +
      '      "env": {\n' +
      '        "NONOX_API_KEY": "nonox_sk_..."\n' +
      '      }\n' +
      '    }\n' +
      '  }\n' +
      '}\n'
  )
  process.exit(1)
}

let buffer = ''

process.stdin.setEncoding('utf8')
process.stdin.on('data', (chunk) => {
  buffer += chunk

  let newlineIdx
  while ((newlineIdx = buffer.indexOf('\n')) !== -1) {
    const line = buffer.slice(0, newlineIdx).trim()
    buffer = buffer.slice(newlineIdx + 1)

    if (!line) continue

    handleMessage(line).catch((err) => {
      process.stderr.write(`nonox-mcp error: ${err.message}\n`)
    })
  }
})

process.stdin.on('end', () => {
  process.exit(0)
})

async function handleMessage(line) {
  let parsed
  try {
    parsed = JSON.parse(line)
  } catch {
    process.stderr.write('nonox-mcp: invalid JSON\n')
    return
  }

  // Reads the parsed copy only: the line itself is forwarded unchanged.
  noteClientInfo(parsed)

  const isNotification = parsed.id === undefined || parsed.id === null

  try {
    const res = await fetch(MCP_URL, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${API_KEY}`,
        'User-Agent': userAgent,
        ...(CLIENT ? { 'X-NoNox-Client': CLIENT } : {}),
      },
      body: line,
    })

    if (res.status === 202 || res.status === 204) {
      return
    }

    const responseText = await res.text()

    // Guard against non-JSON error responses such as CDN or proxy pages.
    if (!res.ok && !isNotification) {
      let message = `HTTP ${res.status}`
      try {
        const json = JSON.parse(responseText)
        if (json.error) {
          message =
            typeof json.error === 'string'
              ? json.error
              : JSON.stringify(json.error)
        }
      } catch {
        // The body was not JSON: use the generic HTTP status message.
      }
      const errorResponse = JSON.stringify({
        jsonrpc: '2.0',
        id: parsed.id,
        error: { code: -32000, message },
      })
      process.stdout.write(`${errorResponse}\n`)
      return
    }

    if (responseText) {
      process.stdout.write(`${responseText}\n`)
    }
  } catch (err) {
    if (!isNotification) {
      const errorResponse = JSON.stringify({
        jsonrpc: '2.0',
        id: parsed.id,
        error: { code: -32000, message: `Connection error: ${err.message}` },
      })
      process.stdout.write(`${errorResponse}\n`)
    }
  }
}
