import { test } from 'node:test'
import assert from 'node:assert/strict'
import { cronMatches } from '../src/cron.ts'
import { JOBS } from '../src/jobs.ts'

const at = (iso: string) => new Date(iso + 'Z')

test('every-minute and step schedules', () => {
  assert.ok(cronMatches('* * * * *', at('2026-12-13T10:07:00')))
  assert.ok(cronMatches('*/5 * * * *', at('2026-12-13T10:05:00')))
  assert.ok(!cronMatches('*/5 * * * *', at('2026-12-13T10:07:00')))
  assert.ok(cronMatches('8-59/15 * * * *', at('2026-12-13T10:23:00')))
  assert.ok(!cronMatches('8-59/15 * * * *', at('2026-12-13T10:15:00')))
  assert.ok(cronMatches('3-59/10 * * * *', at('2026-12-13T10:53:00')))
})

test('lists, hours, day of week and month', () => {
  assert.ok(cronMatches('5,20,35,50 * * * *', at('2026-12-13T10:35:00')))
  assert.ok(cronMatches('0 2,4 * * *', at('2026-12-13T04:00:00')))
  assert.ok(!cronMatches('0 2,4 * * *', at('2026-12-13T03:00:00')))
  assert.ok(cronMatches('15 4 * * 1', at('2026-12-14T04:15:00'))) // Monday
  assert.ok(!cronMatches('15 4 * * 1', at('2026-12-13T04:15:00'))) // Sunday
  assert.ok(cronMatches('0 6 1 * *', at('2026-12-01T06:00:00')))
  assert.ok(cronMatches('30 */2 * * *', at('2026-12-13T14:30:00')))
  assert.ok(!cronMatches('30 */2 * * *', at('2026-12-13T15:30:00')))
})

test('all crontab jobs parse and fire at least once a month', () => {
  for (const j of JOBS) {
    let hit = false
    for (let m = 0; m < 31 * 24 * 60 && !hit; m++) hit = cronMatches(j.schedule, new Date(Date.UTC(2026, 11, 1) + m * 60000))
    assert.ok(hit, j.schedule + ' ' + j.path)
  }
})
