import { UsageError } from '../errors.mjs'
import { canonicalToolName, classifyToolResult } from '../mcp.mjs'

/**
 * nonox describe <tool>: the full definition (input schema included) of
 * one tool, matched by exact name, so the arguments for `nonox call` can
 * be written without guessing.
 *
 * @param {import('./context.mjs').Context} ctx
 * @param {string[]} args
 */
export async function describe(ctx, args) {
  if (args.length !== 1) throw new UsageError('Name one tool: nonox describe <tool>')
  const name = canonicalToolName(args[0])
  const bare = name.slice('nonox_'.length)
  const names = new Set([name, `nonox_${bare}`])

  // Search reaches the specialised tools tools/list leaves out.
  const outcome = classifyToolResult(
    await ctx.session.callTool('nonox_search_tools', { query: bare.replace(/_/g, ' '), detail: 'full', limit: 50 })
  )
  const hits = outcome.kind === 'ok' ? /** @type {any} */ (outcome.data)?.tools : undefined
  let tool = Array.isArray(hits) ? hits.find((t) => names.has(t?.name)) : undefined

  if (!tool) {
    const listed = await ctx.session.rpc('tools/list', {})
    tool = Array.isArray(listed.tools) ? listed.tools.find((t) => names.has(t?.name)) : undefined
  }
  if (!tool) {
    throw new UsageError(
      `No tool named ${name}, or it is outside what this sign-in may use. Search with: nonox tools <words>`
    )
  }
  ctx.out(tool)
}
