import { describe, it, expect, beforeAll } from 'vitest'
import { getPool, withUserContext } from '@/tests/pg/setup'
import { insertAuthUser, insertCompany, insertCompanyMember } from '@/tests/pg/fixtures'

// A company's sealed Resend key is server-only: not even the company's owner
// reads or writes it through PostgREST (migration 20261217120000).
describe('company_resend_credentials', () => {
  let ownerId: string
  let companyId: string

  beforeAll(async () => {
    ownerId = await insertAuthUser()
    companyId = await insertCompany({ createdBy: ownerId })
    await insertCompanyMember({ companyId, userId: ownerId, role: 'owner' })
    await getPool().query(
      `INSERT INTO public.company_resend_credentials (company_id, api_key_sealed, key_hint) VALUES ($1, 'crk1:x', 'abcd')`,
      [companyId],
    )
  })

  it('the owner cannot read the sealed key', async () => {
    const read = await withUserContext(ownerId, (c) =>
      c.query(`SELECT api_key_sealed FROM public.company_resend_credentials WHERE company_id = $1`, [companyId]),
    ).catch((err: Error) => err)
    if (read instanceof Error) expect(read.message).toMatch(/permission denied/)
    else expect(read.rows).toHaveLength(0)
  })

  it('the owner cannot write a key', async () => {
    const write = await withUserContext(ownerId, (c) =>
      c.query(`UPDATE public.company_resend_credentials SET key_hint = 'zzzz' WHERE company_id = $1`, [companyId]),
    ).catch((err: Error) => err)
    if (write instanceof Error) expect(write.message).toMatch(/permission denied/)
    else expect(write.rowCount).toBe(0)
  })

})
