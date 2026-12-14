/**
 * 京行 - 进京证业务模型
 *
 * 只做三件事：把官方返回的字段收敛成稳定类型、给出类型判定、给出展示文案。
 * 不在这里发请求，也不在这里做存储。
 *
 * 【字段名为什么用候选键兜底】官方接口在不同版本里改过字段名
 * （getJsrxx 的姓名/证号/档案编号就出现过两套写法），解析层逐个取
 * 第一个非空值，比"赌一个字段名"稳。
 */

/** 进京证类型 */
export enum BjzPermitType {
  /** 六环内（每年 12 次，提交即占用） */
  INNER = 'inner',
  /** 六环外（不限次数） */
  OUTER = 'outer'
}

/** 车辆 */
export interface BjzVehicle {
  /** 办证用的车辆 ID */
  vId: string
  /** 号牌号码 */
  hphm: string
  /** 号牌种类代码（02 = 小型汽车） */
  hpzl: string
  /** 六环内剩余次数（官方未给时为 -1） */
  innerRemain: number
  /** 六环外剩余次数（不限次，官方一般给 -1） */
  outerRemain: number
}

/** 一条证件记录 */
export interface BjzPermitRecord {
  vId: string
  hphm: string
  hpzl: string
  /** 01 = 六环内，02 = 六环外 */
  jjzzl: string
  /** 类型枚举 */
  permitType: BjzPermitType
  /** 官方类型名（如「进京证(六环外)」） */
  permitTypeName: string
  /** 申请记录 ID，空串表示没拿到 */
  applyId: string
  /** 生效时间（yyyy-MM-dd HH:mm:ss 或 yyyy-MM-dd） */
  effectiveTime: string
  /** 失效时间 */
  expireTime: string
  /** 状态文案，如「生效中」「审核通过(已失效)」 */
  status: string
  /** 是否可续办（官方给不能办原因时 false） */
  canRenew: boolean
  /** 不能办原因 */
  blockReason: string
}

/** 驾驶人信息 */
export interface BjzDriver {
  /** 姓名 */
  name: string
  /** 驾驶证号 */
  licenseNo: string
  /** 档案编号 */
  fileNo: string
}

/**
 * 一次 stateList 的结果。
 *
 * 【为什么区分 ok 与空列表】"用户确实没证"和"请求失败"都表现为空列表，
 * 上层若不分，会把失败当无证而提交新证——六环内每年只有 12 次，
 * 误提交等于白白烧掉用户次数。ok=false 时**禁止**任何提交动作。
 */
export interface BjzStateResult {
  ok: boolean
  vehicles: Array<BjzVehicle>
  permits: Array<BjzPermitRecord>
  /** ok=false 时的原因（可直接展示） */
  reason: string
  /** 登录已失效，需要重新授权 */
  needLogin: boolean
}

/** 提交申请的结果 */
export interface BjzApplyResult {
  /** 提交成功（拿到 applyId 或验证到记录存在） */
  success: boolean
  /** applyId，可能为空 */
  applyId: string
  /** 提交是否还在审核（官方异步审核） */
  pending: boolean
  /** 失败原因（可直接展示） */
  reason: string
}

/** 类型码 → 枚举 */
export function permitTypeOf(jjzzl: string): BjzPermitType {
  return jjzzl === '01' ? BjzPermitType.INNER : BjzPermitType.OUTER
}

/** 枚举 → 类型码 */
export function permitTypeCode(type: BjzPermitType): string {
  return type === BjzPermitType.INNER ? '01' : '02'
}

/** 枚举 → 展示名 */
export function permitTypeLabel(type: BjzPermitType): string {
  return type === BjzPermitType.INNER ? '六环内' : '六环外'
}

/** 状态里是否含"生效中" */
export function isActivePermit(record: BjzPermitRecord): boolean {
  return record.status.indexOf('生效中') >= 0
}

/** 状态里是否已失效/过期 */
export function isExpiredPermit(record: BjzPermitRecord): boolean {
  if (record.status.indexOf('已失效') >= 0 || record.status.indexOf('过期') >= 0) {
    return true
  }
  return false
}

/**
 * 把官方时间串解析成毫秒时间戳。
 * 兼容 `yyyy-MM-dd HH:mm:ss`、`yyyy-MM-dd`、`yyyy/MM/dd`，解析不了返回 -1。
 */
export function parseBjzTime(text: string): number {
  if (text === '') {
    return -1
  }
  const normalized: string = text.replace(/\//g, '-').trim()
  const datePart: string = normalized.length > 10 ? normalized.substring(0, 10) : normalized
  const parts: Array<string> = datePart.split('-')
  if (parts.length !== 3) {
    return -1
  }
  const year: number = Number(parts[0])
  const month: number = Number(parts[1])
  const day: number = Number(parts[2])
  if (Number.isNaN(year) || Number.isNaN(month) || Number.isNaN(day)) {
    return -1
  }
  // 只取日期粒度：续办判定按"天"比较，时分秒带进来会让"今天到期"判不准
  return new Date(year, month - 1, day).getTime()
}

/** 今天 0 点的时间戳 */
export function todayStart(): number {
  const now: Date = new Date()
  return new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime()
}

/** 距失效还有几天（负数表示已过期，-999 表示解析不了） */
export function daysUntilExpire(record: BjzPermitRecord): number {
  const expire: number = parseBjzTime(record.expireTime)
  if (expire < 0) {
    return -999
  }
  return Math.round((expire - todayStart()) / 86400000)
}

/** 把日期格式化成 yyyy-MM-dd */
export function formatBjzDate(timeMs: number): string {
  const d: Date = new Date(timeMs)
  const y: string = String(d.getFullYear())
  const m: string = d.getMonth() + 1 < 10 ? '0' + String(d.getMonth() + 1) : String(d.getMonth() + 1)
  const day: string = d.getDate() < 10 ? '0' + String(d.getDate()) : String(d.getDate())
  return `${y}-${m}-${day}`
}

/** 某天 0 点 + n 天 */
export function dayStartOffset(baseMs: number, offsetDays: number): number {
  const d: Date = new Date(baseMs)
  d.setDate(d.getDate() + offsetDays)
  return new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()
}
