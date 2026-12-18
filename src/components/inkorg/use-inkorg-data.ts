'use client'

import { useCallback, useEffect, useState } from 'react'
import type { InboxMailProvider, InkorgItem } from '@/lib/inkorg/items'
import type { IntakeSourceId } from '@/lib/intake/sources'
import type { MissingPurchase } from '@/lib/inkorg/missing'

export type { MissingPurchase }

// scope=inbox: only the rows the Inkorg shows, with the doors and the mailbox
// provider read off the rest on the server (lib/inkorg/items.ts inboxScope).
const ITEMS_URL = '/api/extensions/ext/invoice-inbox/items?scope=inbox'
const PURCHASES_URL = '/api/extensions/ext/invoice-inbox/purchases'

export type LoadState = 'loading' | 'ready' | 'failed'

export interface InkorgData {
  items: InkorgItem[]
  /** Every door the company's items came through, handled ones included. */
  doorsUsed: IntakeSourceId[]
  /** The connected mailbox's provider as its items say, or null. */
  mailProvider: InboxMailProvider | null
  itemsState: LoadState
  purchases: MissingPurchase[]
  purchasesState: LoadState
  /** Read the list (and the purchases) again; resolves when both answered. */
  refresh: () => Promise<void>
}

/**
 * The inbox items and the purchases without underlag, over the extension's
 * HTTP API, the same reads the Underlag workspace makes.
 */
export function useInkorgData(): InkorgData {
  const [items, setItems] = useState<InkorgItem[]>([])
  const [doorsUsed, setDoorsUsed] = useState<IntakeSourceId[]>([])
  const [mailProvider, setMailProvider] = useState<InboxMailProvider | null>(null)
  const [itemsState, setItemsState] = useState<LoadState>('loading')
  const [purchases, setPurchases] = useState<MissingPurchase[]>([])
  const [purchasesState, setPurchasesState] = useState<LoadState>('loading')

  const fetchItems = useCallback(async () => {
    try {
      const res = await fetch(ITEMS_URL)
      if (!res.ok) throw new Error(`items ${res.status}`)
      const json = (await res.json()) as {
        data?: { items?: InkorgItem[]; doors?: IntakeSourceId[]; mail_provider?: InboxMailProvider | null }
      }
      setItems(json.data?.items ?? [])
      setDoorsUsed(json.data?.doors ?? [])
      setMailProvider(json.data?.mail_provider ?? null)
      setItemsState('ready')
    } catch {
      // Keep what is on screen: a failed refetch is not an empty inbox.
      setItemsState((prev) => (prev === 'ready' ? 'ready' : 'failed'))
    }
  }, [])

  const fetchPurchases = useCallback(async () => {
    try {
      const res = await fetch(PURCHASES_URL)
      if (!res.ok) throw new Error(`purchases ${res.status}`)
      const json = (await res.json()) as { data?: { purchases?: MissingPurchase[] } }
      setPurchases(json.data?.purchases ?? [])
      setPurchasesState('ready')
    } catch {
      setPurchasesState((prev) => (prev === 'ready' ? 'ready' : 'failed'))
    }
  }, [])

  const refresh = useCallback(async () => {
    await Promise.all([fetchItems(), fetchPurchases()])
  }, [fetchItems, fetchPurchases])

  useEffect(() => {
    void refresh()
  }, [refresh])

  // Underlag reaches a purchase from elsewhere too (the customer's AI fetching it in another tab,
  // an approval in Granskning): the purchases are read again when the page comes back into view.
  useEffect(() => {
    const onVisible = () => {
      if (document.visibilityState === 'visible') void fetchPurchases()
    }
    document.addEventListener('visibilitychange', onVisible)
    return () => document.removeEventListener('visibilitychange', onVisible)
  }, [fetchPurchases])

  return { items, doorsUsed, mailProvider, itemsState, purchases, purchasesState, refresh }
}
