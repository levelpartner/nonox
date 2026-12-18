import { NextResponse } from 'next/server'
import { withCronContext } from '@/lib/api/with-cron-context'
import { createServiceClient } from '@/lib/supabase/server'
import { getConnectorConfig } from '@/lib/connect/instance/config'
import { syncConnectorEntitlements } from '@/lib/connect/instance/sync'
import { errorResponse } from '@/lib/errors/get-structured-error'

/**
 * GET /api/connector/sync/cron: hourly, for self-hosted instances
 * (cloudflare/crontab via EXTRA_JOBS in scripts/generate-crontabs.ts;
 * deliberately not in cron.json: the hosted version has no API key of its own).
 *
 * Validates NONOX_HOSTED_KEY against the hosted version of NoNox,
 * reports the active company count, and refreshes the source='connector'
 * capability grants for every company on this instance. Grant expiry
 * (min(now + 72h, period_end + 3d)) is the offline grace: a hosted outage
 * shorter than that changes nothing here. An instance without a key answers
 * 200 with outcome not_configured, so the schedule costs one cheap request.
 */
export const maxDuration = 60

export const GET = withCronContext('cron.connector_sync', async (_request, ctx) => {
  if (!getConnectorConfig()) {
    return NextResponse.json({ data: { outcome: 'not_configured' } })
  }
  try {
    const result = await syncConnectorEntitlements(createServiceClient(), {
      instanceUrl: process.env.NEXT_PUBLIC_APP_URL?.trim() || null,
      appVersion: process.env.npm_package_version ?? null,
    })
    ctx.log.info('hosted sync run', { ...result })
    return NextResponse.json({ data: result })
  } catch (err) {
    ctx.log.error('hosted sync failed', err)
    return errorResponse(err, ctx.log, { requestId: ctx.requestId })
  }
})
