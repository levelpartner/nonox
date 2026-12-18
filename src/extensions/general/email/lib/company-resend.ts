import { scryptSync } from 'node:crypto'
import { Resend } from 'resend'
import type { SupabaseClient } from '@supabase/supabase-js'
import { openAesGcm, sealAesGcm } from '@/lib/crypto/aes-gcm'
import { createLogger } from '@/lib/logger'

const log = createLogger('email-company-resend')

/**
 * A company's own Resend account, for its custom sending domain. The
 * platform's own mail may go through any provider (Cloudflare, SMTP, GHL),
 * so the domain is registered, verified and sent through the company's
 * Resend API key. The key is sealed at rest (AAD = company id) and only the
 * service role reads the table (migration 20261217120000).
 *
 * Without a company key, an installation that itself runs on Resend
 * (RESEND_API_KEY) keeps the original behaviour: the platform account.
 */

const TABLE = 'company_resend_credentials'
const SEALED_PREFIX = 'crk1:'

let cached: { secret: string; key: Buffer } | undefined
function key(): Buffer {
  const secret = process.env.PERSONNUMMER_ENCRYPTION_KEY
  if (!secret) throw new Error('PERSONNUMMER_ENCRYPTION_NOT_CONFIGURED')
  if (cached?.secret !== secret) cached = { secret, key: scryptSync(secret, 'nonox-company-resend-key-v1', 32) }
  return cached.key
}

export function sealCompanyResendKey(companyId: string, apiKey: string): string {
  return SEALED_PREFIX + sealAesGcm(key(), apiKey, companyId).toString('base64url')
}

export function openCompanyResendKey(companyId: string, sealed: string): string {
  if (!sealed.startsWith(SEALED_PREFIX)) throw new Error('Unknown sealed key format')
  return openAesGcm(key(), Buffer.from(sealed.slice(SEALED_PREFIX.length), 'base64url'), companyId)
}

/** Resend keys look like `re_` followed by letters, digits and underscores. */
const KEY_SHAPE = /^re_[A-Za-z0-9_]{8,200}$/

export type CompanyResendResult<T> = { ok: true; data: T } | { ok: false; status: number; error: string }

export interface CompanyResendKeyInfo {
  key_hint: string
  updated_at: string
}

/** What the settings page may see: the last four characters, never the key. */
export async function getCompanyResendKeyInfo(
  writer: SupabaseClient,
  companyId: string,
): Promise<CompanyResendKeyInfo | null> {
  const { data, error } = await writer
    .from(TABLE)
    .select('key_hint, updated_at')
    .eq('company_id', companyId)
    .maybeSingle()
  if (error) throw new Error(`Failed to load the Resend key: ${error.message}`)
  return (data as CompanyResendKeyInfo | null) ?? null
}

/**
 * Checks the key against Resend (listing domains needs a full-access key,
 * which domain registration needs too) and stores it sealed.
 */
export async function saveCompanyResendKey(
  writer: SupabaseClient,
  companyId: string,
  rawKey: string,
): Promise<CompanyResendResult<CompanyResendKeyInfo>> {
  const apiKey = rawKey.trim()
  if (!KEY_SHAPE.test(apiKey)) {
    return { ok: false, status: 400, error: 'Ogiltig API-nyckel. En Resend API-nyckel börjar med re_.' }
  }

  try {
    const listed = await new Resend(apiKey).domains.list()
    if (listed.error) {
      const restricted = listed.error.name === 'restricted_api_key'
      return {
        ok: false,
        status: 400,
        error: restricted
          ? 'API-nyckeln har bara behörighet att skicka. Skapa en nyckel med Full access i Resend.'
          : 'Resend godkände inte API-nyckeln. Kontrollera att du kopierat hela nyckeln.',
      }
    }
  } catch (err) {
    log.warn('could not reach Resend to check a company key', { companyId, error: err instanceof Error ? err.message : String(err) })
    return { ok: false, status: 502, error: 'Kunde inte nå Resend för att kontrollera nyckeln. Försök igen om en stund.' }
  }

  const { data, error } = await writer
    .from(TABLE)
    .upsert(
      { company_id: companyId, api_key_sealed: sealCompanyResendKey(companyId, apiKey), key_hint: apiKey.slice(-4) },
      { onConflict: 'company_id' },
    )
    .select('key_hint, updated_at')
    .single()
  if (error || !data) {
    log.error('could not store a company Resend key', { companyId, dbError: error?.message ?? null })
    return { ok: false, status: 500, error: 'Kunde inte spara API-nyckeln. Försök igen om en stund.' }
  }
  return { ok: true, data: data as CompanyResendKeyInfo }
}

/** Removing the key while a domain uses it would stop the domain from being managed or used. */
export async function removeCompanyResendKey(
  writer: SupabaseClient,
  companyId: string,
): Promise<CompanyResendResult<{ removed: true }>> {
  const { count, error: countError } = await writer
    .from('company_sending_domains')
    .select('id', { count: 'exact', head: true })
    .eq('company_id', companyId)
  if (countError) return { ok: false, status: 500, error: 'Kunde inte ta bort API-nyckeln. Försök igen om en stund.' }
  if ((count ?? 0) > 0) {
    return { ok: false, status: 409, error: 'Ta bort avsändardomänen innan du tar bort API-nyckeln.' }
  }
  const { error } = await writer.from(TABLE).delete().eq('company_id', companyId)
  if (error) return { ok: false, status: 500, error: 'Kunde inte ta bort API-nyckeln. Försök igen om en stund.' }
  return { ok: true, data: { removed: true } }
}

/** The company's own key, or null. Throws only on a read or decryption failure. */
export async function loadCompanyResendKey(writer: SupabaseClient, companyId: string): Promise<string | null> {
  const { data, error } = await writer.from(TABLE).select('api_key_sealed').eq('company_id', companyId).maybeSingle()
  if (error) throw new Error(`Failed to load the Resend key: ${error.message}`)
  const sealed = (data as { api_key_sealed?: string } | null)?.api_key_sealed
  return sealed ? openCompanyResendKey(companyId, sealed) : null
}

/**
 * The Resend client a company's sending domain is managed with: its own key,
 * else the installation's RESEND_API_KEY, else null (the company must add a key).
 */
export async function getCompanyResendClient(writer: SupabaseClient, companyId: string): Promise<Resend | null> {
  const own = await loadCompanyResendKey(writer, companyId)
  if (own) return new Resend(own)
  const platform = process.env.RESEND_API_KEY
  return platform ? new Resend(platform) : null
}

export const NO_RESEND_KEY_ERROR = 'Lägg till bolagets Resend API-nyckel först.'
