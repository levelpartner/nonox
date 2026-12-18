// Minimal 5-field cron matcher (minute hour day-of-month month day-of-week).
// Supports *, numbers, a-b ranges, lists and /step, which covers every
// schedule in cloudflare/crontab. Times are UTC.

function field(expr: string, value: number, min: number, max: number): boolean {
  return expr.split(',').some((part) => {
    const [range, stepStr] = part.split('/')
    const step = stepStr ? Number(stepStr) : 1
    let lo = min
    let hi = max
    if (range !== '*') {
      const [a, b] = range.split('-').map(Number)
      lo = a
      hi = b ?? (stepStr ? max : a)
    }
    return value >= lo && value <= hi && (value - lo) % step === 0
  })
}

export function cronMatches(expr: string, d: Date): boolean {
  const [mi, h, dom, mon, dow] = expr.trim().split(/\s+/)
  const dowValue = d.getUTCDay()
  const domOk = field(dom, d.getUTCDate(), 1, 31)
  const dowOk = field(dow, dowValue, 0, 7) || (dowValue === 0 && field(dow, 7, 0, 7))
  // Standard cron: when both day fields are restricted, either may match.
  const dayOk = dom !== '*' && dow !== '*' ? domOk || dowOk : domOk && dowOk
  return field(mi, d.getUTCMinutes(), 0, 59) && field(h, d.getUTCHours(), 0, 23) && field(mon, d.getUTCMonth() + 1, 1, 12) && dayOk
}
