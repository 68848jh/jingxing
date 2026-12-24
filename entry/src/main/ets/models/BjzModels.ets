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
  OUTER = 'outer',
  /** 官方返回未知或缺失的类型。自动办理必须跳过。 */
  UNKNOWN = 'unknown'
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
  /** 缺失的列表不能作为首次申请依据。 */
  listsComplete: boolean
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
  /** 审核不通过原因（官方 shsbyyms 文案 / shsbyy 代码），空串表示未提供 */
  rejectReason?: string
}

/** 驾驶人信息 */
export interface BjzDriver {
  /** 姓名 */
  name: string
  /** 驾驶证号 */
  licenseNo: string
  /** 档案编号 */
  fileNo: string
  /** 用户选择是否为港澳台及外籍人士；未选择按否提交 */
  foreignPerson?: string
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
  if (jjzzl === '01') {
    return BjzPermitType.INNER
  }
  if (jjzzl === '02') {
    return BjzPermitType.OUTER
  }
  return BjzPermitType.UNKNOWN
}

/** 枚举 → 类型码 */
export function permitTypeCode(type: BjzPermitType): string {
  if (type === BjzPermitType.INNER) {
    return '01'
  }
  return type === BjzPermitType.OUTER ? '02' : ''
}

/** 枚举 → 展示名 */
export function permitTypeLabel(type: BjzPermitType): string {
  if (type === BjzPermitType.INNER) {
    return '六环内'
  }
  return type === BjzPermitType.OUTER ? '六环外' : '类型未知'
}

/** 只接受明确状态，避免把“即将过期”等文案当成已过期。 */
function matchesStatus(record: BjzPermitRecord, value: string): boolean {
  const status = record.status.trim()
  return status === value || status === '审核通过(' + value + ')' || status === '审核通过（' + value + '）'
}

export function isActivePermit(record: BjzPermitRecord): boolean {
  return matchesStatus(record, '生效中')
}

/** 审核通过但尚未到生效日（官方文案「审核通过(待生效)」） */
export function isPendingEffectPermit(record: BjzPermitRecord): boolean {
  return matchesStatus(record, '待生效') || record.status.trim().indexOf('待生效') >= 0
}

/** 状态里是否已失效/过期 */
export function isExpiredPermit(record: BjzPermitRecord): boolean {
  return matchesStatus(record, '已失效') || matchesStatus(record, '已过期') || matchesStatus(record, '过期')
}

export function isRejectedPermit(record: BjzPermitRecord): boolean {
  // 官方状态文案带前后缀（实测「失败(审核不通过)」），按关键词包含匹配
  const status = record.status.trim()
  return status.indexOf('驳回') >= 0 || status.indexOf('审核不通过') >= 0
    || status.indexOf('审核未通过') >= 0
}

/**
 * 把官方时间串解析成毫秒时间戳。
 * 兼容 `yyyy-MM-dd HH:mm:ss`、`yyyy-MM-dd`、`yyyy/MM/dd`，解析不了返回 -1。
 */
export function parseBjzTime(text: string): number {
  if (typeof text !== 'string') {
    return -1
  }
  const value: string = text.trim()
  if (!/^[0-9]{4}[-/][0-9]{2}[-/][0-9]{2}( (0[0-9]|1[0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9])?$/.test(value)
    || value[4] !== value[7]) {
    return -1
  }
  const year: number = Number(value.substring(0, 4))
  const month: number = Number(value.substring(5, 7))
  const day: number = Number(value.substring(8, 10))
  const time: number = Date.UTC(year, month - 1, day)
  const parsed: Date = new Date(time)
  if (time < 0 || parsed.getUTCFullYear() !== year || parsed.getUTCMonth() !== month - 1
    || parsed.getUTCDate() !== day) {
    return -1
  }
  return time - BEIJING_OFFSET
}

const BEIJING_OFFSET: number = 8 * 3600000
const DAY_MS: number = 86400000

/** 北京时间零点，不受手机所在时区与夏令时影响。 */
export function todayStart(): number {
  return Math.floor((Date.now() + BEIJING_OFFSET) / DAY_MS) * DAY_MS - BEIJING_OFFSET
}

export function daysUntilExpire(record: BjzPermitRecord): number {
  const expire: number = parseBjzTime(record.expireTime)
  return expire < 0 ? Number.NaN : (expire - todayStart()) / DAY_MS
}

export function formatBjzDate(timeMs: number): string {
  return new Date(timeMs + BEIJING_OFFSET).toISOString().substring(0, 10)
}

export function dayStartOffset(baseMs: number, offsetDays: number): number {
  return baseMs + offsetDays * DAY_MS
}

/** 仅展示本次查询返回的记录，不持久化车牌和申请信息。 */
export function permitHistory(records: Array<BjzPermitRecord>, vehicle: BjzVehicle,
  type?: BjzPermitType): Array<BjzPermitRecord> {
  const result: Array<BjzPermitRecord> = []
  const seen = new Set<string>()
  for (let i = 0; i < records.length; i++) {
    const r = records[i]
    if (r.vId !== vehicle.vId || r.hphm !== vehicle.hphm || (type !== undefined && r.permitType !== type)) {
      continue
    }
    const key = JSON.stringify([r.applyId, r.permitType, r.jjzzl, r.effectiveTime, r.expireTime, r.status, r.rejectReason ?? ''])
    if (!seen.has(key)) {
      seen.add(key)
      result.push(r)
    }
  }
  return result.sort((a: BjzPermitRecord, b: BjzPermitRecord): number =>
    parseBjzTime(b.effectiveTime) - parseBjzTime(a.effectiveTime))
}
