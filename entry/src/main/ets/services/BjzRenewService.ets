/**
 * 京行 - 六环外进京证自动续办
 *
 * 【为什么只做六环外】六环内每年 12 次、提交即占用不可撤销，代提交一旦选错
 * 就是不可挽回的损失；六环外不限次数、办错可重来，风险量级完全不同。
 *
 * 【续办窗口只有一天】官方口径是"当前车辆已有生效中的进京证就不能再申请"，
 * 所以能提交的时点只有：现证到期当天（选次日生效，无缝衔接）、或已过期（选当天生效）。
 * 没有"提前几天办"的余地，这也是必须做自动化的理由——错过一天就是无证行驶。
 *
 * 【成功判定不看文案】只有拿到 applyId 才算成功；官方只回"信息已提交"时必须
 * 回查 stateList 找记录，找不到就是假成功。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { makeLogger } from '../utils/AppLog'
import {
  bjzPermitService,
  buildOuterPayload,
  BjzApplyPayload
} from './BjzPermitService'
import { bjzSessionService } from './BjzSessionService'
import {
  BJZ_VERIFY_MAX_RETRY,
  BJZ_VERIFY_WAITS
} from '../config/BjzConfig'
import {
  BjzApplyResult,
  BjzDriver,
  BjzPermitRecord,
  BjzPermitType,
  BjzStateResult,
  BjzVehicle,
  dayStartOffset,
  daysUntilExpire,
  formatBjzDate,
  isActivePermit,
  parseBjzTime,
  todayStart
} from '../models/BjzModels'

const log = makeLogger('BjzRenew')

/** 自动续办开关存储 */
const RENEW_PREF_NAME: string = 'bjz_renew_store'
const KEY_AUTO_RENEW: string = 'autoRenew'

/** 续办结果 */
export enum BjzRenewOutcome {
  /** 不需要续办（无到期证） */
  NOT_DUE = 0,
  /** 已提交成功 */
  SUCCESS = 1,
  /** 已提交但没核实到记录 */
  PENDING_VERIFY = 2,
  /** 失败 */
  FAILED = 3,
  /** 需要重新登录 */
  NEED_LOGIN = 4
}

export interface BjzRenewResult {
  outcome: BjzRenewOutcome
  /** 可直接展示的一句话 */
  reason: string
  /** 车牌 */
  plate: string
  /** 提交的生效日期（yyyy-MM-dd） */
  effectiveDate: string
  /** applyId，可能为空 */
  applyId: string
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout((): void => {
      resolve()
    }, ms)
  })
}

export class BjzRenewService {
  /** 自动续办开关（默认开） */
  private autoRenew: boolean = true
  private store: preferences.Preferences | undefined = undefined

  /** 读开关配置。应用入口调用一次。 */
  init(context: common.Context): void {
    preferences.getPreferences(context, RENEW_PREF_NAME)
      .then((store: preferences.Preferences): void => {
        this.store = store
        const saved: preferences.ValueType = store.getSync(KEY_AUTO_RENEW, true)
        this.autoRenew = typeof saved === 'boolean' ? saved : true
        log.i('autoRenew=' + String(this.autoRenew))
      })
      .catch((): void => {
        this.autoRenew = true
      })
  }

  /** 自动续办是否开启 */
  isAutoRenewEnabled(): boolean {
    return this.autoRenew
  }

  /** 切换自动续办 */
  setAutoRenew(enabled: boolean): void {
    this.autoRenew = enabled
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      return
    }
    store.put(KEY_AUTO_RENEW, enabled)
      .then((): Promise<void> => {
        return store.flush()
      })
      .catch((): void => {
        log.w('persist autoRenew failed')
      })
  }

  /**
   * 找"现在该续"的六环外证。
   *
   * 条件（全部满足）：
   *   1) 类型是六环外；
   *   2) 官方没给不能办原因；
   *   3) 今天到期，或已过期；
   *   4) 该车当前没有生效中的证（有就不允许再申请）。
   */
  findDuePermit(permits: Array<BjzPermitRecord>, vehicle: BjzVehicle): BjzPermitRecord | undefined {
    // 该车已有生效中的证 → 官方不允许再申请，直接跳过
    for (let i = 0; i < permits.length; i++) {
      const p: BjzPermitRecord = permits[i]
      if (p.vId === vehicle.vId && isActivePermit(p)) {
        return undefined
      }
    }
    for (let i = 0; i < permits.length; i++) {
      const p: BjzPermitRecord = permits[i]
      if (p.vId !== vehicle.vId) {
        continue
      }
      if (p.permitType !== BjzPermitType.OUTER) {
        continue
      }
      if (!p.canRenew) {
        continue
      }
      const days: number = daysUntilExpire(p)
      // days === 0：今天到期；days < 0：已过期
      if (days <= 0) {
        return p
      }
    }
    return undefined
  }

  /**
   * 选生效日期。
   *
   * - 今天到期：优先次日（衔接上一张，不断档）；
   * - 已过期：优先当天（尽快恢复合法）；
   * - 官方可选日期里没有理想值时，退到最早可用日期。
   */
  selectEffectiveDate(permit: BjzPermitRecord, availableDates: Array<string>): string {
    if (availableDates.length === 0) {
      return ''
    }
    const today: number = todayStart()
    const expire: number = parseBjzTime(permit.expireTime)
    const isExpireToday: boolean = expire === today
    const isExpired: boolean = expire >= 0 && expire < today
    if (isExpireToday) {
      const nextDay: string = formatBjzDate(dayStartOffset(today, 1))
      for (let i = 0; i < availableDates.length; i++) {
        if (availableDates[i] >= nextDay) {
          return availableDates[i]
        }
      }
    }
    if (isExpired) {
      const todayStr: string = formatBjzDate(today)
      for (let i = 0; i < availableDates.length; i++) {
        if (availableDates[i] >= todayStr) {
          return availableDates[i]
        }
      }
    }
    return availableDates[0]
  }

  /**
   * 检查并执行一次续办。应用启动、回前台时调用。
   *
   * 不做任何用户交互：需要登录就返回 NEED_LOGIN，由 UI 决定怎么提示。
   */
  async autoRenewIfDue(): Promise<BjzRenewResult> {
    if (!this.autoRenew) {
      return { outcome: BjzRenewOutcome.NOT_DUE, reason: '自动续办已关闭', plate: '', effectiveDate: '', applyId: '' }
    }
    if (!bjzSessionService.hasSession()) {
      return { outcome: BjzRenewOutcome.NEED_LOGIN, reason: '尚未授权进京证账号', plate: '', effectiveDate: '', applyId: '' }
    }
    const state: BjzStateResult = await bjzPermitService.fetchState()
    if (!state.ok) {
      return {
        outcome: state.needLogin ? BjzRenewOutcome.NEED_LOGIN : BjzRenewOutcome.FAILED,
        reason: state.reason, plate: '', effectiveDate: '', applyId: ''
      }
    }
    for (let i = 0; i < state.vehicles.length; i++) {
      const vehicle: BjzVehicle = state.vehicles[i]
      const due: BjzPermitRecord | undefined = this.findDuePermit(state.permits, vehicle)
      if (due === undefined) {
        continue
      }
      log.i('due permit found: ' + vehicle.hphm + ' expire=' + due.expireTime)
      return await this.renewOne(vehicle, due)
    }
    return { outcome: BjzRenewOutcome.NOT_DUE, reason: '暂无到期证件', plate: '', effectiveDate: '', applyId: '' }
  }

  /** 对一辆车执行一次六环外续办 */
  async renewOne(vehicle: BjzVehicle, permit: BjzPermitRecord): Promise<BjzRenewResult> {
    const driver: BjzDriver | undefined = await bjzPermitService.fetchDriver()
    if (driver === undefined) {
      return {
        outcome: BjzRenewOutcome.FAILED, reason: '未获取到驾驶人信息',
        plate: vehicle.hphm, effectiveDate: '', applyId: ''
      }
    }
    // 资格校验失败不阻断（官方对部分正常用户也返回非 200）
    await bjzPermitService.checkNum(driver)

    const dates: Array<string> = await bjzPermitService.checkHandle(vehicle.vId, vehicle.hphm, BjzPermitType.OUTER)
    if (dates.length === 0) {
      return {
        outcome: BjzRenewOutcome.FAILED, reason: '当前没有可办日期（可能已有生效中证件）',
        plate: vehicle.hphm, effectiveDate: '', applyId: ''
      }
    }
    const effectiveDate: string = this.selectEffectiveDate(permit, dates)
    if (effectiveDate === '') {
      return {
        outcome: BjzRenewOutcome.FAILED, reason: '未选出可用日期',
        plate: vehicle.hphm, effectiveDate: '', applyId: ''
      }
    }
    const payload: BjzApplyPayload = buildOuterPayload(vehicle, driver, effectiveDate)
    const submitted: BjzApplyResult = await bjzPermitService.insertApply(payload)

    if (submitted.success && submitted.applyId !== '') {
      log.i('renew submitted: ' + vehicle.hphm + ' applyId=' + submitted.applyId)
      return {
        outcome: BjzRenewOutcome.SUCCESS, reason: '已提交，等待审核',
        plate: vehicle.hphm, effectiveDate: effectiveDate, applyId: submitted.applyId
      }
    }
    if (!submitted.pending) {
      return {
        outcome: BjzRenewOutcome.FAILED, reason: submitted.reason,
        plate: vehicle.hphm, effectiveDate: effectiveDate, applyId: ''
      }
    }
    // 只回了"信息已提交"：必须回查，否则就是假成功
    const verified: string = await this.verifyApplied(vehicle, effectiveDate)
    if (verified !== '') {
      return {
        outcome: BjzRenewOutcome.SUCCESS, reason: '已提交，等待审核',
        plate: vehicle.hphm, effectiveDate: effectiveDate, applyId: verified
      }
    }
    return {
      outcome: BjzRenewOutcome.PENDING_VERIFY, reason: '提交回执已收到，暂未查到记录，稍后自动复查',
      plate: vehicle.hphm, effectiveDate: effectiveDate, applyId: ''
    }
  }

  /**
   * 回查 stateList 确认申请记录真实存在。
   *
   * 【轮询次数刻意比服务端少】服务端能等 91 秒，客户端在用户眼前等 91 秒不可接受。
   * 这里只等约 15 秒，剩下的交给"下次启动复查"。
   */
  private async verifyApplied(vehicle: BjzVehicle, effectiveDate: string): Promise<string> {
    for (let i = 0; i <= BJZ_VERIFY_MAX_RETRY; i++) {
      if (i > 0) {
        const waitIndex: number = i < BJZ_VERIFY_WAITS.length ? i : BJZ_VERIFY_WAITS.length - 1
        await delay(BJZ_VERIFY_WAITS[waitIndex])
        if (waitIndex >= 3) {
          // 只轮询前几档，别把界面拖太久
          break
        }
      }
      const state: BjzStateResult = await bjzPermitService.fetchState()
      if (!state.ok) {
        continue
      }
      for (let j = 0; j < state.permits.length; j++) {
        const p: BjzPermitRecord = state.permits[j]
        if (p.vId !== vehicle.vId || p.permitType !== BjzPermitType.OUTER) {
          continue
        }
        const applied: number = parseBjzTime(p.effectiveTime)
        const target: number = parseBjzTime(effectiveDate)
        if (applied < 0 || target < 0) {
          continue
        }
        if (Math.abs(applied - target) <= 2 * 86400000) {
          return p.applyId !== '' ? p.applyId : 'verified'
        }
      }
    }
    return ''
  }
}

/** 全局单例 */
export const bjzRenewService: BjzRenewService = new BjzRenewService()
