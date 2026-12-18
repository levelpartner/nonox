import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

/**
 * The browser client never holds a session: supabase-js's `accessToken`
 * option supplies the server-issued token to PostgREST, and `auth` is
 * unusable. These tests pin that requests carry the token.
 */

const tokenState = vi.hoisted(() => ({
  token: 'token-1' as string | null,
}))

vi.mock('@/lib/supabase/browser-session-token', () => ({
  // The store's answer for a request: null here stands for "the server said
  // there is no session" (a failed token request throws instead, see
  // client-token-blip.test.ts).
  getBrowserAccessTokenForRequest: vi.fn(async () => tokenState.token),
}))

let fetchMock: ReturnType<typeof vi.fn>

beforeEach(() => {
  vi.resetModules()
  tokenState.token = 'token-1'
  vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', 'https://project.supabase.test')
  vi.stubEnv('NEXT_PUBLIC_SUPABASE_ANON_KEY', 'anon-key')
  vi.stubGlobal('window', {})
  // supabase-js builds its Realtime client eagerly, and that needs a
  // WebSocket constructor. Browsers always have one; CI's Node 20 does not.
  // No test here opens a socket, so an empty class is enough.
  vi.stubGlobal('WebSocket', class FakeWebSocket {})
  fetchMock = vi.fn(async () => new Response('[]', { status: 200, headers: { 'content-type': 'application/json' } }))
  vi.stubGlobal('fetch', fetchMock)
})

afterEach(() => {
  vi.unstubAllGlobals()
  vi.unstubAllEnvs()
})

describe('browser Supabase client', () => {
  it('is a per-page singleton', async () => {
    const { createClient } = await import('../client')
    expect(createClient()).toBe(createClient())
  })

  it('has no usable auth client', async () => {
    const { createClient } = await import('../client')
    const client = createClient() as unknown as { auth: { getUser: () => unknown } }
    expect(() => client.auth.getUser()).toThrow(/accessToken option/)
  })

  it('sends the server-issued access token on PostgREST requests', async () => {
    const { createClient } = await import('../client')
    await createClient().from('companies').select('id')

    const [, init] = fetchMock.mock.calls.at(-1) as [string, RequestInit]
    expect(new Headers(init.headers).get('authorization')).toBe('Bearer token-1')
  })

  it('falls back to the anon key when there is no session', async () => {
    tokenState.token = null
    const { createClient } = await import('../client')
    await createClient().from('companies').select('id')

    const [, init] = fetchMock.mock.calls.at(-1) as [string, RequestInit]
    expect(new Headers(init.headers).get('authorization')).toBe('Bearer anon-key')
  })
})
