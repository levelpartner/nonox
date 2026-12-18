/**
 * The list table's cell classes, in a module without 'use client', so a
 * server component can read them as plain strings. Imported from the client
 * module dry-table.tsx a server component would get a reference, not the
 * string, and cn() around it drops the class. dry-table.tsx re-exports them.
 */
export const LIST_BLEED_CLASS = ''
export const TH_CLASS =
  'h-9.5 px-4 text-left align-middle text-[12px] font-semibold leading-4 text-label bg-head border-b-hairline whitespace-nowrap'
export const TD_CLASS = 'h-10 px-4 py-2.5 border-b-hairline align-top text-[13px] font-semibold text-foreground'
