import { describe, expect, it } from 'vitest'
import type { Transaction } from '@/types'
import { debitNamesPayee, findOrderForDebit, type OrderDebit } from '../debit-match'
import { NONOX, nonoxDebit, nonoxOrder } from './fixtures'

function debitOf(row: Transaction): OrderDebit {
  return {
    amount: row.amount,
    currency: row.currency,
    date: row.date,
    value_date: row.value_date ?? null,
    cash_account_id: row.cash_account_id,
    description: row.description,
    reference: row.reference,
    counterparty_iban: row.counterparty_iban,
    counterparty_account: row.counterparty_account,
    end_to_end_id: row.end_to_end_id ?? null,
  }
}

/** Row 0d1d0000: Swedbank's debit of order 40e40000, no end-to-end id, bankgiro zero-padded in the text. */
const SWEDBANK = debitOf(nonoxDebit())
/** The same debit as a bank that writes nothing a matcher can read would report it. */
const BARE = { ...SWEDBANK, description: 'UTBETALNING', reference: null }

describe('findOrderForDebit', () => {
  it('matches the production Swedbank debit to its executed order: amount, account, date and the zero-padded bankgiro', () => {
    const match = findOrderForDebit(SWEDBANK, [nonoxOrder()])

    expect(match).toMatchObject({ confidence: 0.98, basis: 'payee' })
    expect(match?.order.id).toBe(NONOX.orderId)
  })

  it('matches by the end-to-end id whatever its case, before amount or date are even looked at', () => {
    const other = nonoxOrder({
      id: 'other',
      supplier_invoice_id: 'inv-other',
      amount: 9.5,
      requested_execution_date: '2026-01-01',
      cash_account_id: 'acct-x',
      end_to_end_id: `ACC${'b'.repeat(32)}`,
    })
    const debit = { ...BARE, amount: -9.5, end_to_end_id: `ACC${'B'.repeat(32)}` }

    const match = findOrderForDebit(debit, [nonoxOrder(), other])

    expect(match).toMatchObject({ confidence: 0.99, basis: 'end_to_end_id' })
    expect(match?.order.id).toBe('other')
  })

  it('settles a unique amount, account and date match without payee evidence at 0.95', () => {
    expect(findOrderForDebit(BARE, [nonoxOrder()])).toMatchObject({ confidence: 0.95, basis: 'amount_account_date' })
  })

  it('lets a debit the feed could not bind to an account match', () => {
    expect(findOrderForDebit({ ...SWEDBANK, cash_account_id: null }, [nonoxOrder()])).toMatchObject({ confidence: 0.98 })
  })

  it('never matches a debit from another account', () => {
    expect(findOrderForDebit({ ...SWEDBANK, cash_account_id: 'another-account' }, [nonoxOrder()])).toBeNull()
  })

  it('never matches another amount, a credit or another currency', () => {
    expect(findOrderForDebit({ ...SWEDBANK, amount: -10.01 }, [nonoxOrder()])).toBeNull()
    expect(findOrderForDebit({ ...SWEDBANK, amount: 10 }, [nonoxOrder()])).toBeNull()
    expect(findOrderForDebit({ ...SWEDBANK, currency: 'EUR' }, [nonoxOrder()])).toBeNull()
  })

  it('keeps to the execution window, the day before to three days after, by booking date or value date', () => {
    const orders = [nonoxOrder()]
    expect(findOrderForDebit({ ...SWEDBANK, date: '2026-10-12', value_date: null }, orders)).not.toBeNull()
    expect(findOrderForDebit({ ...SWEDBANK, date: '2026-10-16', value_date: null }, orders)).not.toBeNull()
    expect(findOrderForDebit({ ...SWEDBANK, date: '2026-10-11', value_date: null }, orders)).toBeNull()
    expect(findOrderForDebit({ ...SWEDBANK, date: '2026-10-17', value_date: null }, orders)).toBeNull()
    // Booked after a weekend, value-dated on the execution day.
    expect(findOrderForDebit({ ...SWEDBANK, date: '2026-10-20', value_date: '2026-10-14' }, orders)).not.toBeNull()
  })

  it('refuses two orders of the same amount on the same day without payee evidence, and picks the one the text names', () => {
    const mattsson = nonoxOrder()
    const derome = nonoxOrder({
      id: 'order-derome',
      supplier_invoice_id: 'inv-derome',
      end_to_end_id: `ACC${'1'.repeat(32)}`,
      payee_bankgiro: '50501055',
      payee_name: 'Derome Bygg AB',
    })

    expect(findOrderForDebit(BARE, [mattsson, derome])).toBeNull()
    expect(findOrderForDebit(SWEDBANK, [mattsson, derome])?.order.id).toBe(NONOX.orderId)
    expect(findOrderForDebit({ ...BARE, description: 'DEROME BYGG BG 5050-1055' }, [mattsson, derome])?.order.id).toBe('order-derome')
    expect(findOrderForDebit({ ...BARE, counterparty_account: '5050-1055' }, [mattsson, derome])?.order.id).toBe('order-derome')
  })

  it('ignores orders no debit may settle: unsigned, already matched, without an invoice or without a payment at the bank', () => {
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ status: 'approved' })])).toBeNull()
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ status: 'submitted' })])).toBeNull()
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ supplier_invoice_payment_id: 'sip-earlier' })])).toBeNull()
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ supplier_invoice_id: null })])).toBeNull()
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ provider_payment_id: null })])).toBeNull()
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ status: 'accepted' })])).toMatchObject({ confidence: 0.98 })
    expect(findOrderForDebit(SWEDBANK, [nonoxOrder({ status: 'awaiting_second_signer' })])).toMatchObject({ confidence: 0.98 })
  })

  it('never settles by amount a debit that carries another of our end-to-end ids, but a bank id of its own does not stand in the way', () => {
    expect(findOrderForDebit({ ...SWEDBANK, end_to_end_id: `ACC${'f'.repeat(32)}` }, [nonoxOrder()])).toBeNull()
    expect(findOrderForDebit({ ...SWEDBANK, end_to_end_id: 'NOTPROVIDED' }, [nonoxOrder()])).toMatchObject({ confidence: 0.98 })
  })

  it('answers null for no candidates', () => {
    expect(findOrderForDebit(SWEDBANK, [])).toBeNull()
  })
})

describe('debitNamesPayee', () => {
  it('finds the bankgiro zero-padded, hyphenated, or as the counterparty account, never inside a longer number', () => {
    const order = nonoxOrder()
    expect(debitNamesPayee({ ...BARE, description: 'EXEMPEL BG 0000055778815' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, description: 'BG 5577-8815' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, reference: '55778815' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, counterparty_account: '5577-8815' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, description: 'REF 155778815' }, order)).toBe(false)
    expect(debitNamesPayee({ ...BARE, description: 'REF 557788151' }, order)).toBe(false)
  })

  it('finds the plusgiro the same way, and never a run of four digits or fewer', () => {
    const order = nonoxOrder({ payee_bankgiro: null, payee_plusgiro: '12345-6', payee_name: 'Okänd' })
    expect(debitNamesPayee({ ...BARE, description: 'PG 123456' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, description: 'PG 1234' }, nonoxOrder({ payee_bankgiro: null, payee_plusgiro: '1234', payee_name: 'Okänd' }))).toBe(false)
  })

  it('matches the payee IBAN against the counterparty IBAN, spaces and case aside', () => {
    const order = nonoxOrder({ payee_bankgiro: null, payee_iban: 'SE4550000000058398257466', payee_name: 'Okänd' })
    expect(debitNamesPayee({ ...BARE, counterparty_iban: 'se45 5000 0000 0583 9825 7466' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, counterparty_iban: 'SE4550000000058398257467' }, order)).toBe(false)
  })

  it('finds the payee name by its significant words, legal forms and short words aside, half of them enough', () => {
    const order = nonoxOrder({ payee_bankgiro: null })
    expect(debitNamesPayee({ ...BARE, description: 'EXEMPEL SYSTEMS' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, description: 'Exempel System AB' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, description: 'SYSTEMS AB' }, order)).toBe(true)
    expect(debitNamesPayee({ ...BARE, description: 'AB' }, order)).toBe(false)
    expect(debitNamesPayee({ ...BARE, description: 'VATTENFALL' }, order)).toBe(false)
    expect(debitNamesPayee({ ...BARE, description: 'ICA' }, nonoxOrder({ payee_bankgiro: null, payee_name: 'ICA AB' }))).toBe(false)
    expect(debitNamesPayee({ ...BARE, description: 'AKERI SVENSSON' }, nonoxOrder({ payee_bankgiro: null, payee_name: 'Åkeri Svensson AB' }))).toBe(true)
  })
})
