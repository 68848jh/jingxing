/** 新增口径：首次收录日，北京时间今天及前六天；不表示新安装或开始执法。 */
export const RECENT_ADDED_DAYS: number = 7
export const BEIJING_DAY_MS: number = 86400000
const BEIJING_OFFSET_MS: number = 8 * 3600000

export function beijingDay(ts: number): number {
  return Math.floor((ts + BEIJING_OFFSET_MS) / BEIJING_DAY_MS)
}

/** 无时区的后台日期按北京时间解释；拒绝溢出日期及无法验证的历史基线。 */
export function parseFirstSeenAt(value: string, source: string | undefined = undefined): number {
  // 旧脚本曾整库回填日期。仅有日期不能证明新增，须由生产端明确记录来源。
  if (source !== 'observed' && source !== 'manual') {
    return 0
  }
  if (!/^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})?)?$/.test(value)) {
    return 0
  }
  const normalized: string = value.length === 10 ? value + 'T00:00:00+08:00'
    : (/Z$|[+-]\d{2}:\d{2}$/.test(value) ? value : value + '+08:00')
  const ts: number = Date.parse(normalized)
  // Date.parse 会把 2 月 30 日等滚入下个月，单独检查日期。
  const dayTs: number = Date.parse(value.substring(0, 10) + 'T00:00:00Z')
  if (!Number.isFinite(ts) || !Number.isFinite(dayTs)
    || new Date(dayTs).toISOString().substring(0, 10) !== value.substring(0, 10)) {
    return 0
  }
  return ts > 0 ? ts : 0
}

export function isRecentlyAdded(firstSeenAt: number | undefined, now: number): boolean {
  if (firstSeenAt === undefined || !Number.isFinite(firstSeenAt) || !Number.isFinite(now)
    || firstSeenAt <= 0 || firstSeenAt > now) {
    return false
  }
  const age: number = beijingDay(now) - beijingDay(firstSeenAt)
  return age >= 0 && age < RECENT_ADDED_DAYS
}

export function formatFirstSeenDate(ts: number): string {
  return new Date(ts + BEIJING_OFFSET_MS).toISOString().substring(0, 10)
}
