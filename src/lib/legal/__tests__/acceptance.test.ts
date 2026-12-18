import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createQueuedMockSupabase } from '@/tests/helpers'
import { ACCEPTED_DOCUMENTS, LEGAL_DOCUMENTS } from '../documents'
import {
  currentAcceptanceVersions,
  readAcceptanceState,
  recordAcceptances,
  recordSignupAcceptances,
} from '../acceptance'

const { supabase, enqueue, reset, findCalls } = createQueuedMockSupabase()

beforeEach(() => reset())

const current = () => ACCEPTED_DOCUMENTS.map((key) => ({ document_key: key, version: LEGAL_DOCUMENTS[key].acceptanceVersion }))

describe('readAcceptanceState', () => {
  it('lists every document for a person who accepted nothing', async () => {
    enqueue({ data: [] })
    expect(await readAcceptanceState(supabase as never, 'user-1')).toEqual({ pending: ACCEPTED_DOCUMENTS })
  })

  it('lists nothing once every current version is accepted', async () => {
    enqueue({ data: current() })
    expect(await readAcceptanceState(supabase as never, 'user-1')).toEqual({ pending: [] })
  })

  it('asks again for a document accepted only at an older version', async () => {
    const rows = current().map((r) => (r.document_key === 'dpa' ? { ...r, version: '2020-01-01' } : r))
    enqueue({ data: rows })
    expect(await readAcceptanceState(supabase as never, 'user-1')).toEqual({ pending: ['dpa'] })
  })

  it('never puts the prompt up on a failed read', async () => {
    enqueue({ error: { message: 'down' } })
    expect(await readAcceptanceState(supabase as never, 'user-1')).toEqual({ pending: [] })
  })
})

describe('writes', () => {
  it('records each document once, idempotently', async () => {
    await recordAcceptances(supabase as never, {
      userId: 'user-1',
      companyId: null,
      method: 'accept_all',
      documents: currentAcceptanceVersions(),
    })
    const calls = findCalls('legal_acceptances', 'upsert') as Array<[Record<string, unknown>, Record<string, unknown>]>
    expect(calls.map(([row]) => row.document_key)).toEqual(ACCEPTED_DOCUMENTS)
    expect(calls[0][0]).toMatchObject({ user_id: 'user-1', company_id: null, method: 'accept_all' })
    expect(calls[0][1]).toEqual({ onConflict: 'user_id,document_key,version', ignoreDuplicates: true })
  })

  it('throws when the acceptance cannot be stored', async () => {
    enqueue({ error: { message: 'denied' } })
    await expect(
      recordAcceptances(supabase as never, { userId: 'user-1', companyId: null, method: 'accept_documents', documents: currentAcceptanceVersions() }),
    ).rejects.toThrow(/denied/)
  })
})

describe('recordSignupAcceptances', () => {
  afterEach(() => vi.unstubAllEnvs())

  it('records every document at its current version with method signup and no company', async () => {
    expect(await recordSignupAcceptances(supabase as never, 'new-user')).toBe(true)
    const calls = findCalls('legal_acceptances', 'upsert') as Array<[Record<string, unknown>]>
    expect(calls.map(([row]) => row)).toEqual(
      ACCEPTED_DOCUMENTS.map((key) => ({
        user_id: 'new-user',
        company_id: null,
        document_key: key,
        version: LEGAL_DOCUMENTS[key].acceptanceVersion,
        method: 'signup',
      })),
    )
  })

  it('never throws: a failed write answers false and the signup goes on', async () => {
    enqueue({ error: { message: 'denied' } })
    await expect(recordSignupAcceptances(supabase as never, 'new-user')).resolves.toBe(false)
  })

  it('writes nothing on a self-hosted deployment', async () => {
    vi.stubEnv('NEXT_PUBLIC_SELF_HOSTED', 'true')
    expect(await recordSignupAcceptances(supabase as never, 'new-user')).toBe(false)
    expect(findCalls('legal_acceptances', 'upsert')).toEqual([])
  })
})
