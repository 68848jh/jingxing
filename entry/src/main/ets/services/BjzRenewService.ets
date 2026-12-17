/** 六环外首办必须由用户逐车确认。续办只使用已确认的固定行程。 */
import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { BJZ_VERIFY_WAITS } from '../config/BjzConfig'
import { BjzPermitRecord, BjzPermitType, BjzStateResult, BjzVehicle, dayStartOffset,
  formatBjzDate, isActivePermit, isExpiredPermit, isRejectedPermit, parseBjzTime, todayStart } from '../models/BjzModels'
import { bjzPermitService, buildOuterPayload, BjzOuterApplicationInfo, validTrip } from './BjzPermitService'
import { bjzSessionService } from './BjzSessionService'
import { privacyConsentService } from './PrivacyConsentService'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('BjzRenew')

/**
 * 把 JSON.parse 得到的行程 info 归一化成字面量对象。
 * ArkTS 里嵌套对象点访问会返回 undefined，逐字段索引读取后重建，后续使用才安全。
 */
function normalizeTripInfo(rec: Record<string, Object>): BjzOuterApplicationInfo {
  const str = (key: string): string => typeof rec[key] === 'string' ? rec[key] as string : ''
  const num = (key: string): number => typeof rec[key] === 'number' ? rec[key] as number : NaN
  return {
    district: str('district'),
    districtCode: str('districtCode'),
    address: str('address'),
    longitude: num('longitude'),
    latitude: num('latitude'),
    mapLongitude: num('mapLongitude'),
    mapLatitude: num('mapLatitude'),
    reasonCode: str('reasonCode'),
    reasonLabel: str('reasonLabel'),
    roadCode: str('roadCode'),
    roadName: str('roadName'),
    applyDate: str('applyDate'),
    foreignPerson: str('foreignPerson'),
    inBeijing: rec['inBeijing'] === true,
    stayAddress: str('stayAddress')
  }
}

interface SavedTrip {
  vId: string
  plate: string
  hpzl: string
  info: BjzOuterApplicationInfo
}

interface PendingApply {
  vId: string
  plate: string
  effectiveDate: string
  startedAt: number
}

export enum BjzRenewOutcome {
  NOT_DUE = 0,
  SUCCESS = 1,
  PENDING_VERIFY = 2,
  FAILED = 3,
  NEED_LOGIN = 4
}

export interface BjzRenewResult {
  outcome: BjzRenewOutcome
  reason: string
  plate: string
  effectiveDate: string
  applyId: string
}

function result(outcome: BjzRenewOutcome, reason: string, plate: string = '',
  date: string = '', id: string = ''): BjzRenewResult {
  return { outcome: outcome, reason: reason, plate: plate, effectiveDate: date, applyId: id }
}

function sameCar(a: BjzVehicle, b: BjzVehicle): boolean {
  return a.vId === b.vId && a.hphm === b.hphm && a.hpzl === b.hpzl
}

/**
 * 按车辆检查所有历史记录。任何未决、冲突或不完整的记录都不能被旧证覆盖。
 *
 * target 为要申请的证件类型：
 *   - 六环外：首次申请 + 固定行程续办（first 区分）；
 *   - 六环内：每次独立申请（无固定行程续办），本车六环外证生效中可升级办理。
 * 【到期日口径】证件到期当天（end === today）视为可续办：
 *   六环内到期日可续办六环内或六环外；六环外到期日可续办六环外。
 */
export function applicationBlock(records: BjzPermitRecord[], vehicle: BjzVehicle, first: boolean,
  target: BjzPermitType = BjzPermitType.OUTER): string {
  if (!vehicle.listsComplete || !vehicle.vId || !vehicle.hphm || !vehicle.hpzl) {
    return '车辆或证件列表不完整'
  }
  const today: number = todayStart()
  if (target === BjzPermitType.INNER) {
    if (vehicle.innerRemain === 0) {
      return '本车今年六环内办理次数已用完'
    }
    for (const p of records) {
      if (p.vId !== vehicle.vId) {
        continue
      }
      if (p.permitType === BjzPermitType.UNKNOWN || p.hphm !== vehicle.hphm || p.hpzl !== vehicle.hpzl) {
        return '证件类型或车辆信息需要核实'
      }
      if (isRejectedPermit(p)) {
        continue
      }
      const end: number = parseBjzTime(p.expireTime)
      const start: number = parseBjzTime(p.effectiveTime)
      if (end < 0 || start < 0 || start > end) {
        return '证件日期不完整或异常，请核实官方记录'
      }
      if (p.permitType !== BjzPermitType.INNER) {
        // 六环外证生效中可升级办六环内（六环内生效时六环外作废），不拦
        continue
      }
      if (end > today || start > today) {
        return isActivePermit(p) ? '本车六环内证生效中，到期当天可续办' : '已有待生效证件'
      }
      const activeToday: boolean = isActivePermit(p) && end === today
      if (!activeToday && !isExpiredPermit(p)) {
        return '已有审核中或状态待核实的记录'
      }
    }
    return crossVehicleBlock(records, vehicle)
  }
  let latest: BjzPermitRecord | undefined = undefined
  for (const p of records) {
    if (p.vId !== vehicle.vId) {
      continue
    }
    const end: number = parseBjzTime(p.expireTime)
    const start: number = parseBjzTime(p.effectiveTime)
    if (p.permitType === BjzPermitType.UNKNOWN || p.hphm !== vehicle.hphm || p.hpzl !== vehicle.hpzl) {
      return '证件类型或车辆信息需要核实'
    }
    if (isRejectedPermit(p)) {
      if (!p.canRenew) {
        return '官方记录暂不允许办理'
      }
      continue
    }
    if (end < 0 || start < 0 || start > end) {
      return '证件日期不完整或异常，请核实官方记录'
    }
    if (p.permitType === BjzPermitType.OUTER && first) {
      return '该车已有六环外记录，请使用续办'
    }
    // 到期日（end === today）放行：六环内到期日可续办六环外，六环外到期日可续办
    if (end > today || start > today) {
      if (isActivePermit(p) && p.permitType === BjzPermitType.INNER) {
        return '本车六环内证生效中，暂不能办理六环外'
      }
      if (isActivePermit(p) && p.permitType === BjzPermitType.OUTER) {
        return '本车六环外证生效中，到期当天可续办'
      }
      return '已有有效或待生效证件'
    }
    const activeToday: boolean = isActivePermit(p) && end === today
    if (!activeToday && !isExpiredPermit(p)) {
      return '已有审核中或状态待核实的记录'
    }
    if (p.permitType === BjzPermitType.OUTER && (latest === undefined || end > parseBjzTime(latest.expireTime)
      || (end === parseBjzTime(latest.expireTime) && !p.canRenew))) {
      latest = p
    }
  }
  // 跨车限制：同一账号同一时间只能有一张生效中的进京证。
  // 本车自己干净时，只要别的车有生效中或待生效的证（六环内/六环外都算），
  // 本车同样不能办——官方提交也会被拒，提前拦住免得白跑一次。
  const cross: string = crossVehicleBlock(records, vehicle)
  if (cross !== '') {
    return cross
  }
  if (!first && !latest) {
    return '请先确认首次申请'
  }
  return latest && !latest.canRenew ? '官方记录暂不允许续办' : ''
}

/**
 * 跨车限制：同一账号同一时间只能有一张生效中的进京证。
 *
 * 【规则】
 *   - 任一车辆有生效中（或待生效）的六环内/六环外证 → 其他车辆都不能再办；
 *   - 本车六环内生效中 → 不能办六环外（到期当天可续办）；
 *   - 本车六环外生效中 → 可以办六环内（六环内生效时六环外作废）。
 *
 * 单独导出是因为 applicationBlock 在 first=true 时会先返回"已有六环外记录"，
 * 界面需要在有历史记录的车辆卡片上单独展示跨车原因。
 */
export function crossVehicleBlock(records: BjzPermitRecord[], vehicle: BjzVehicle): string {
  const today: number = todayStart()
  for (const p of records) {
    if (p.vId === vehicle.vId || isRejectedPermit(p)) {
      continue
    }
    if (isActivePermit(p) || parseBjzTime(p.effectiveTime) > today) {
      const plate: string = p.hphm !== '' ? p.hphm : '其他车辆'
      return plate + ' 已有生效中或待生效的进京证，同一账号同一时间只能有一张'
    }
  }
  return ''
}

export function selectDate(records: BjzPermitRecord[], vehicle: BjzVehicle, available: string[],
  requested: string = ''): string {
  const today: number = todayStart()
  let earliest: number = today
  for (const p of records) {
    if (p.vId === vehicle.vId && !isRejectedPermit(p) && parseBjzTime(p.expireTime) === today) {
      earliest = dayStartOffset(today, 1)
    }
  }
  let best: number = -1
  for (const date of available) {
    const t: number = parseBjzTime(date)
    if (t < earliest || (requested !== '' && requested !== formatBjzDate(t))) {
      continue
    }
    if (best < 0 || t < best) {
      best = t
    }
  }
  return best < 0 ? '' : formatBjzDate(best)
}

const PREF_NAME: string = 'bjz_renew_store'
const AUTO_KEY: string = 'autoRenewV2'
const CONSENT_KEY: string = 'serviceConsent'
const TRIPS_KEY: string = 'confirmedTrips'
const PENDING_KEY: string = 'pendingApply'

export class BjzRenewService {
  private store: preferences.Preferences | undefined = undefined
  private consent: boolean = false
  private autoRenew: boolean = false
  private trips: SavedTrip[] = []
  private pending: PendingApply[] = []
  private running: boolean = false
  private revision: number = 0
  private lastRun: number = 0

  async init(context: common.Context): Promise<void> {
    if (this.store) {
      return
    }
    try {
      const store = await preferences.getPreferences(context, PREF_NAME)
      const raw = store.getSync(PENDING_KEY, '')
      if (typeof raw !== 'string') {
        throw new Error('待核实记录格式异常')
      }
      if (raw !== '') {
        // 【必须索引访问】ArkTS 里 JSON.parse 的嵌套对象点访问会返回 undefined，
        // 解析结果逐字段归一化成新字面量对象后再校验/使用（点访问才可靠）。
        const rawList: Object = JSON.parse(raw) as Object
        if (!Array.isArray(rawList)) {
          throw new Error('待核实记录不完整')
        }
        const arr: Array<Object> = rawList as Array<Object>
        const list: Array<PendingApply> = []
        for (let i = 0; i < arr.length; i++) {
          const item: Object | undefined = arr[i]
          if (item === undefined || item === null || typeof item !== 'object') {
            throw new Error('待核实记录不完整')
          }
          const rec: Record<string, Object> = item as Record<string, Object>
          const vId: Object | undefined = rec['vId']
          const plate: Object | undefined = rec['plate']
          const effectiveDate: Object | undefined = rec['effectiveDate']
          const startedAt: Object | undefined = rec['startedAt']
          if (typeof vId !== 'string' || vId === '' || typeof plate !== 'string' || plate === ''
            || typeof effectiveDate !== 'string' || parseBjzTime(effectiveDate) < 0
            || typeof startedAt !== 'number' || !Number.isFinite(startedAt)) {
            throw new Error('待核实记录不完整')
          }
          list.push({
            vId: vId, plate: plate, effectiveDate: effectiveDate, startedAt: startedAt as number
          })
        }
        this.pending = list
      }
      const rawTrips: Object = JSON.parse(String(store.getSync(TRIPS_KEY, '[]'))) as Object
      if (!Array.isArray(rawTrips)) {
        throw new Error('行程资料异常')
      }
      const tripArr: Array<Object> = rawTrips as Array<Object>
      const trips: Array<SavedTrip> = []
      for (let i = 0; i < tripArr.length; i++) {
        const item: Object | undefined = tripArr[i]
        if (item === undefined || item === null || typeof item !== 'object') {
          throw new Error('行程资料异常')
        }
        const rec: Record<string, Object> = item as Record<string, Object>
        const vId: Object | undefined = rec['vId']
        const plate: Object | undefined = rec['plate']
        const hpzl: Object | undefined = rec['hpzl']
        const infoRaw: Object | undefined = rec['info']
        if (typeof vId !== 'string' || typeof plate !== 'string' || typeof hpzl !== 'string'
          || infoRaw === undefined || infoRaw === null || typeof infoRaw !== 'object') {
          throw new Error('行程资料异常')
        }
        const info: BjzOuterApplicationInfo = normalizeTripInfo(infoRaw as Record<string, Object>)
        if (!validTrip(info)) {
          throw new Error('行程资料异常')
        }
        trips.push({ vId: vId, plate: plate, hpzl: hpzl, info: info })
      }
      this.trips = trips
      this.consent = store.getSync(CONSENT_KEY, false) === true
      this.autoRenew = this.consent && store.getSync(AUTO_KEY, false) === true
      this.store = store
      log.evt('renew_store_ready', 'trips=' + String(this.trips.length)
        + ' consent=' + String(this.consent))
    } catch (e) {
      log.evt('renew_store_failed', String(e))
      throw new Error('无法读取进京证设置或待核实记录')
    }
  }

  isAutoRenewEnabled(): boolean {
    return this.autoRenew
  }

  isServiceConsentGranted(): boolean {
    return this.consent && privacyConsentService.isAgreed()
  }

  private authorized(): boolean {
    return this.store !== undefined && this.isServiceConsentGranted() && bjzSessionService.hasSession()
  }

  private current(revision: number): boolean {
    return revision === this.revision && this.authorized()
  }

  private async put(key: string, value: string | boolean): Promise<boolean> {
    const store = this.store
    if (!store) {
      return false
    }
    try {
      await store.put(key, value)
      await store.flush()
      return true
    } catch (e) {
      return false
    }
  }

  /** 新登录不继承上一账号的行程和自动续办授权。只保留防重复记录。 */
  async resetAuthorization(grant: boolean): Promise<boolean> {
    this.revision++
    this.autoRenew = false
    this.consent = false
    this.trips = []
    this.lastRun = 0
    const off = await this.put(CONSENT_KEY, false)
    const stopped = await this.put(AUTO_KEY, false)
    const cleared = await this.put(TRIPS_KEY, '[]')
    if (!off || !stopped || !cleared) {
      return false
    }
    if (grant && privacyConsentService.isAgreed()) {
      this.consent = await this.put(CONSENT_KEY, true)
    }
    return this.consent === grant
  }

  async setAutoRenew(enabled: boolean): Promise<boolean> {
    this.revision++
    this.autoRenew = false
    if (enabled && !this.authorized()) {
      return false
    }
    if (!await this.put(AUTO_KEY, enabled)) {
      return false
    }
    this.autoRenew = enabled
    return true
  }

  tripFor(vehicle: BjzVehicle): BjzOuterApplicationInfo | undefined {
    const saved = this.trips.find((x: SavedTrip): boolean => x.vId === vehicle.vId
      && x.plate === vehicle.hphm && x.hpzl === vehicle.hpzl)
    return saved?.info
  }

  async saveTrip(vehicle: BjzVehicle, info: BjzOuterApplicationInfo): Promise<boolean> {
    if (this.running || !this.authorized() || !validTrip(info) || !vehicle.listsComplete) {
      return false
    }
    this.revision++
    const next = this.trips.filter((x: SavedTrip): boolean => x.vId !== vehicle.vId)
    next.push({ vId: vehicle.vId, plate: vehicle.hphm, hpzl: vehicle.hpzl, info: info })
    if (!await this.put(TRIPS_KEY, JSON.stringify(next))) {
      return false
    }
    this.trips = next
    return true
  }

  private pendingFor(vehicle: BjzVehicle): PendingApply | undefined {
    // 重新绑定后车辆 ID 可能改变。优先匹配车牌，仅 ID 相同也要拦截，但不能自动解除。
    return this.pending.find((x: PendingApply): boolean => x.plate === vehicle.hphm)
      ?? this.pending.find((x: PendingApply): boolean => x.vId === vehicle.vId)
  }

  pendingDate(vehicle: BjzVehicle): string {
    const p = this.pendingFor(vehicle)
    return p ? p.effectiveDate : ''
  }

  private async replacePending(next: PendingApply[]): Promise<boolean> {
    if (!await this.put(PENDING_KEY, JSON.stringify(next))) {
      return false
    }
    this.pending = next
    return true
  }

  async clearAfterReview(vehicle: BjzVehicle, date: string): Promise<boolean> {
    const pending = this.pendingFor(vehicle)
    if (this.running || !this.authorized() || !pending || pending.plate !== vehicle.hphm || pending.effectiveDate !== date) {
      return false
    }
    this.running = true
    try {
      return await this.removePending(pending)
    } finally {
      this.running = false
    }
  }

  private async removePending(pending: PendingApply): Promise<boolean> {
    const next = this.pending.filter((x: PendingApply): boolean => x !== pending)
    return next.length < this.pending.length && await this.replacePending(next)
  }

  private async reconcile(state: BjzStateResult, car: BjzVehicle, date: string): Promise<BjzRenewResult> {
    const pending = this.pendingFor(car)
    const start = parseBjzTime(date)
    // 待生效记录（审核通过(待生效)）同样算"已查到对应证件"——官方审核通过后
    // 到生效日之前状态是「审核通过(待生效)」，按关键词匹配不能只认全等「审核通过」
    const record = state.permits.find((p: BjzPermitRecord): boolean => p.vId === car.vId && p.hphm === car.hphm
      && p.hpzl === car.hpzl && p.permitType === BjzPermitType.OUTER && parseBjzTime(p.effectiveTime) === start
      && parseBjzTime(p.expireTime) >= start
      && (isActivePermit(p) || isExpiredPermit(p) || p.status.indexOf('审核通过') >= 0))
    if (state.ok && state.vehicles.some((v: BjzVehicle): boolean => sameCar(v, car) && v.listsComplete)
      && pending && pending.plate === car.hphm && pending.vId === car.vId && pending.effectiveDate === date
      && record && await this.removePending(pending)) {
      return result(BjzRenewOutcome.SUCCESS, '已查到对应证件，以官方状态为准', car.hphm, date, record.applyId)
    }
    return result(BjzRenewOutcome.PENDING_VERIFY, '申请待核实，已暂停重复提交', car.hphm, date)
  }

  async autoRenewIfDue(manual: boolean = false): Promise<BjzRenewResult> {
    return await this.run(manual)
  }

  async submitFirstApplication(vehicle: BjzVehicle, info: BjzOuterApplicationInfo,
    userConfirmed: boolean, type: BjzPermitType = BjzPermitType.OUTER): Promise<BjzRenewResult> {
    if (!userConfirmed || !validTrip(info)) {
      return result(BjzRenewOutcome.FAILED, '请核实并确认首次申请资料')
    }
    const applyTime: number = parseBjzTime(info.applyDate)
    if (applyTime < todayStart() || formatBjzDate(applyTime) !== info.applyDate) {
      return result(BjzRenewOutcome.FAILED, '进京日期无效，请重新选择')
    }
    return await this.run(true, vehicle, info, type)
  }

  private async run(manual: boolean, selected?: BjzVehicle, first?: BjzOuterApplicationInfo,
    target: BjzPermitType = BjzPermitType.OUTER): Promise<BjzRenewResult> {
    if (this.running) {
      return result(BjzRenewOutcome.NOT_DUE, '正在检查申请，请稍后刷新')
    }
    if (!this.authorized()) {
      return result(BjzRenewOutcome.NEED_LOGIN, '请先授权进京证服务')
    }
    const now = Date.now()
    if (!manual && ((!this.autoRenew && !this.pending.length) || (now >= this.lastRun && now - this.lastRun < 60000
      && this.lastRun >= todayStart()))) {
      return result(BjzRenewOutcome.NOT_DUE, '无需重复检查')
    }
    this.running = true
    this.lastRun = now
    const revision = this.revision
    try {
      const state = await bjzPermitService.fetchState()
      if (!state.ok) {
        return result(state.needLogin ? BjzRenewOutcome.NEED_LOGIN : BjzRenewOutcome.FAILED, state.reason)
      }
      const outcomes: BjzRenewResult[] = []
      for (const car of state.vehicles) {
        if (selected && !sameCar(car, selected)) {
          continue
        }
        if (!this.current(revision)) {
          return result(BjzRenewOutcome.FAILED, '授权或设置已变化，检查已停止')
        }
        const waiting = this.pendingDate(car)
        if (waiting) {
          const verified = await this.reconcile(state, car, waiting)
          if (verified.outcome !== BjzRenewOutcome.SUCCESS || first || !this.autoRenew || !this.current(revision)
            || !this.tripFor(car) || applicationBlock(state.permits, car, false, target) !== '') {
            outcomes.push(verified)
            continue
          }
        }
        if (!first && !this.autoRenew) {
          continue
        }
        const block = applicationBlock(state.permits, car, first !== undefined, target)
        if (block) {
          outcomes.push(result(BjzRenewOutcome.NOT_DUE, block, car.hphm))
          continue
        }
        const info = first ?? this.tripFor(car)
        if (!info) {
          outcomes.push(result(BjzRenewOutcome.NOT_DUE, '请先确认续办行程', car.hphm))
          continue
        }
        outcomes.push(await this.apply(car, state, info, first !== undefined, revision, target))
      }
      if (!outcomes.length) {
        return result(BjzRenewOutcome.NOT_DUE, selected ? '车辆信息已变化，请刷新' : '已刷新，没有待核实申请')
      }
      if (outcomes.length === 1) {
        return outcomes[0]
      }
      const messages: string[] = []
      let outcome = BjzRenewOutcome.NOT_DUE
      for (const item of outcomes) {
        messages.push(item.plate + ' · ' + item.reason)
        if (item.outcome > outcome) {
          outcome = item.outcome
        }
      }
      return result(outcome, messages.join('\n'))
    } catch (err) {
      return result(BjzRenewOutcome.FAILED, '办理检查中断，请刷新并核实官方记录')
    } finally {
      this.running = false
      AppStorage.setOrCreate('bjzCheckTime', Date.now())
    }
  }

  private async apply(car: BjzVehicle, state: BjzStateResult, info: BjzOuterApplicationInfo,
    first: boolean, revision: number, target: BjzPermitType = BjzPermitType.OUTER): Promise<BjzRenewResult> {
    const driver = await bjzPermitService.fetchDriver()
    if (!this.current(revision)) {
      return result(BjzRenewOutcome.FAILED, '授权或设置已变化，检查已停止')
    }
    if (!driver) {
      return result(BjzRenewOutcome.FAILED, '驾驶人资料不完整', car.hphm)
    }
    // 是否港澳台及外籍人士随行程保存（info），传给资格校验与提交载荷的 rylx
    driver.foreignPerson = info.foreignPerson === 'yes' ? 'yes' : 'no'
    const check = await bjzPermitService.checkNum(driver)
    if (!this.current(revision)) {
      return result(BjzRenewOutcome.FAILED, '授权或设置已变化，检查已停止')
    }
    if (!check.ok) {
      return result(BjzRenewOutcome.FAILED, check.reason, car.hphm)
    }
    const dates = await bjzPermitService.checkHandle(car.vId, car.hphm, target)
    const date = selectDate(state.permits, car, dates, first ? info.applyDate : '')
    if (!date) {
      return result(BjzRenewOutcome.FAILED, first ? '未查到可选进京日期，已停止申请' : '官方可选日期中没有符合条件的日期', car.hphm)
    }
    const payload = buildOuterPayload(car, driver, info, date, target)
    if (!payload || !this.current(revision) || this.pendingDate(car)) {
      return result(BjzRenewOutcome.FAILED, '申请资料或授权异常，已停止提交', car.hphm)
    }
    const pending: PendingApply = { vId: car.vId, plate: car.hphm, effectiveDate: date, startedAt: Date.now() }
    if (!await this.replacePending(this.pending.concat(pending))) {
      return result(BjzRenewOutcome.FAILED, '无法保存防重记录，已停止提交', car.hphm)
    }
    const canSubmit = (): boolean => this.current(revision) && (first ? date === info.applyDate
      : this.autoRenew && parseBjzTime(date) >= todayStart())
    const submitted = await bjzPermitService.insertApply(payload, canSubmit)
    if (submitted.success && submitted.applyId) {
      // 即使已经拿到编号，也要等官方列表可见后再解锁。
      return result(BjzRenewOutcome.SUCCESS, '已提交，申请日期 ' + date + '，请等待审核', car.hphm, date, submitted.applyId)
    }
    if (!submitted.pending) {
      await this.removePending(pending)
      return result(BjzRenewOutcome.FAILED, submitted.reason, car.hphm, date)
    }
    for (const wait of BJZ_VERIFY_WAITS) {
      if (wait > 0) {
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, wait) })
      }
      if (!this.current(revision)) {
        break
      }
      const updated = await bjzPermitService.fetchState()
      if (!this.current(revision)) {
        break
      }
      const verified = await this.reconcile(updated, car, date)
      if (verified.outcome === BjzRenewOutcome.SUCCESS || updated.needLogin) {
        return verified
      }
    }
    return result(BjzRenewOutcome.PENDING_VERIFY, '申请结果待核实，已暂停重复提交', car.hphm, date)
  }
}

export const bjzRenewService: BjzRenewService = new BjzRenewService()
