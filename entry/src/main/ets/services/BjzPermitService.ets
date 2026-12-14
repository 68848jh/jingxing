/**
 * 京行 - 进京证业务接口
 *
 * 只做"发请求 + 把响应折成模型"，不做续办决策、不做调度。
 *
 * 【401 的正确处理顺序】先清 jjzToken 用 SSO 重换，重换成功就重试一次；
 * 只有 SSO 也失效才要求用户重新登录。这一步是"仅首次授权"能成立的关键：
 * jjzToken 短命是常态，用户不该因为业务令牌过期就被要求重登。
 */

import { makeLogger } from '../utils/AppLog'
import { bjzPostJson, BjzHttpResult } from '../utils/BjzHttp'
import { bjzSessionService, BjzTokenResult } from './BjzSessionService'
import {
  BJZ_CODE_OK,
  BJZ_JJZ_BASE,
  BJZ_PATH_CHECK_HANDLE,
  BJZ_PATH_CHECK_NUM,
  BJZ_PATH_INSERT_APPLY,
  BJZ_PATH_JSRXX,
  BJZ_PATH_STATE_LIST,
  BJZ_OUTER_AREA,
  BJZ_OUTER_JDQ,
  BJZ_OUTER_SQDZBDJD,
  BJZ_OUTER_SQDZBDWD,
  BJZ_OUTER_SQDZGDJD,
  BJZ_OUTER_SQDZGDWD,
  BJZ_OUTER_XXZ,
  BJZ_HPZL_DEFAULT,
  BJZ_JJMD,
  BJZ_JJMDMC,
  BJZ_TYPE_OUTER
} from '../config/BjzConfig'
import {
  BjzApplyResult,
  BjzDriver,
  BjzPermitRecord,
  BjzPermitType,
  BjzStateResult,
  BjzVehicle,
  permitTypeCode,
  permitTypeLabel,
  permitTypeOf
} from '../models/BjzModels'

const log = makeLogger('BjzPermit')

// ============================================================
// 官方响应结构（字段名以实测为准，全部可选）
// ============================================================

interface PermitRaw {
  jjzzl?: string
  jjzzlmc?: string
  blztmc?: string
  sqsj?: string
  yxqs?: string
  yxqz?: string
  applyId?: string
  bnbzyy?: string
}

interface VehicleRaw {
  vId?: string
  hphm?: string
  hpzl?: string
  /** 六环内剩余次数 */
  ylzqyms?: number
  /** 六环外剩余次数 */
  elzqyms?: number
  bzxx?: Array<PermitRaw>
  ecbzxx?: Array<PermitRaw>
}

interface StateListData {
  bzclxx?: Array<VehicleRaw>
}

interface StateListBody {
  code?: number
  msg?: string
  data?: StateListData
}

interface DriverRaw {
  jsrxm?: string
  xm?: string
  jszh?: string
  sfzmhm?: string
  dabh?: string
  dabhbh?: string
}

interface DriverBody {
  code?: number
  msg?: string
  data?: DriverRaw
}

interface CheckHandleData {
  jjrqs?: Array<string>
}

interface CheckHandleBody {
  code?: number
  msg?: string
  data?: CheckHandleData
}

interface ApplyData {
  applyId?: string
  id?: string
  apply_id?: string
  sqid?: string
}

interface ApplyBody {
  code?: number
  msg?: string
  data?: ApplyData
}

/** 驾驶人资格校验请求体 */
interface CheckNumRequest {
  jsrxm: string
  jszh: string
  dabh: string
  txrxx: Array<string>
  txrkg: string
  wtxr: string
}

/** 可选日期查询请求体 */
interface CheckHandleRequest {
  vId: string
  jjzzl: string
  hphm: string
}

// ============================================================
// 申请载荷（字段一个不能多、一个不能少）
// ============================================================

export interface BjzApplyPayload {
  sqdzgdjd: string
  sqdzgdwd: string
  sqdzbdjd: string
  sqdzbdwd: string
  xxdz: string
  sfzj: string
  zjxxdz: string
  hpzl: string
  vId: string
  jsrxm: string
  jszh: string
  hphm: string
  txrxx: Array<string>
  jjdq: string
  jjmd: string
  jjmdmc: string
  jjlk: string
  jjlkmc: string
  area: string
  jjdzgdwd: string
  jjdzgdjd: string
  jingState: string
  zjxxdzgdjd: string
  zjxxdzgdwd: string
  jjlkgdjd: string
  jjlkgdwd: string
  jjrq: string
  jjzzl: string
}

/**
 * 构造六环外申请载荷。
 *
 * 【六环外专用】地址用昌平区白浮泉公园那套占位值，官方不校验；
 * 六环内是朝阳区奥林匹克森林公园，两套不能混——混用的表现是提交成功但类型不对。
 */
export function buildOuterPayload(vehicle: BjzVehicle, driver: BjzDriver, applyDate: string): BjzApplyPayload {
  return {
    sqdzgdjd: BJZ_OUTER_SQDZGDJD,
    sqdzgdwd: BJZ_OUTER_SQDZGDWD,
    sqdzbdjd: BJZ_OUTER_SQDZBDJD,
    sqdzbdwd: BJZ_OUTER_SQDZBDWD,
    xxdz: BJZ_OUTER_XXZ,
    sfzj: '1',
    zjxxdz: BJZ_OUTER_XXZ,
    hpzl: vehicle.hpzl !== '' ? vehicle.hpzl : BJZ_HPZL_DEFAULT,
    vId: vehicle.vId,
    jsrxm: driver.name,
    jszh: driver.licenseNo,
    hphm: vehicle.hphm,
    txrxx: [],
    jjdq: BJZ_OUTER_JDQ,
    jjmd: BJZ_JJMD,
    jjmdmc: BJZ_JJMDMC,
    jjlk: '',
    jjlkmc: '',
    area: BJZ_OUTER_AREA,
    jjdzgdwd: '',
    jjdzgdjd: '',
    jingState: '',
    zjxxdzgdjd: BJZ_OUTER_SQDZGDJD,
    zjxxdzgdwd: BJZ_OUTER_SQDZGDWD,
    jjlkgdjd: '',
    jjlkgdwd: '',
    jjrq: applyDate,
    jjzzl: BJZ_TYPE_OUTER
  }
}

export class BjzPermitService {
  /**
   * 业务请求统一入口。
   *
   * @param path 接口路径（含前导斜杠）
   * @param jsonBody 已序列化 body
   * @param allowLogin 401 时是否允许用 SSO 重换令牌并重试一次
   */
  private async postBusiness(path: string, jsonBody: string,
    allowLogin: boolean): Promise<BjzHttpResult> {
    const tokenResult: BjzTokenResult = await bjzSessionService.ensureJjzToken()
    if (!tokenResult.ok) {
      return {
        ok: false,
        status: tokenResult.needLogin ? 401 : 0,
        body: '',
        unauthorized: tokenResult.needLogin,
        error: tokenResult.reason
      }
    }
    const url: string = BJZ_JJZ_BASE + path
    const first: BjzHttpResult = await bjzPostJson(url, jsonBody, tokenResult.token)
    if (!first.unauthorized || !allowLogin) {
      return first
    }
    // 401：业务令牌过期，用 SSO 重换一次再打
    log.i('business 401, retry with fresh jjz token')
    bjzSessionService.invalidateJjz()
    const retryToken: BjzTokenResult = await bjzSessionService.ensureJjzToken()
    if (!retryToken.ok) {
      return {
        ok: false,
        status: retryToken.needLogin ? 401 : 0,
        body: '',
        unauthorized: retryToken.needLogin,
        error: retryToken.reason
      }
    }
    return await bjzPostJson(url, jsonBody, retryToken.token)
  }

  /**
   * 拉车辆与证件列表。
   *
   * ok=false 表示"没拿到"，不是"没有证"。调用方不得据此提交申请。
   */
  async fetchState(): Promise<BjzStateResult> {
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_STATE_LIST, '{}', true)
    if (resp.unauthorized) {
      return {
        ok: false, vehicles: [], permits: [], needLogin: true,
        reason: '登录已过期，请重新授权'
      }
    }
    if (!resp.ok) {
      return {
        ok: false, vehicles: [], permits: [], needLogin: false,
        reason: resp.error !== '' ? resp.error : '获取证件信息失败'
      }
    }
    let body: StateListBody | undefined = undefined
    try {
      body = JSON.parse(resp.body) as StateListBody
    } catch (e) {
      return { ok: false, vehicles: [], permits: [], needLogin: false, reason: '返回内容异常' }
    }
    const code: number = body.code === undefined ? -1 : body.code
    if (code === 401) {
      bjzSessionService.invalidateAll()
      return { ok: false, vehicles: [], permits: [], needLogin: true, reason: '登录已过期，请重新授权' }
    }
    if (code !== BJZ_CODE_OK) {
      const msg: string = body.msg === undefined ? '' : body.msg
      return { ok: false, vehicles: [], permits: [], needLogin: false, reason: msg !== '' ? msg : '获取证件信息失败' }
    }
    const data: StateListData | undefined = body.data
    const rawVehicles: Array<VehicleRaw> = data === undefined || data.bzclxx === undefined ? [] : data.bzclxx
    const vehicles: Array<BjzVehicle> = []
    const permits: Array<BjzPermitRecord> = []
    for (let i = 0; i < rawVehicles.length; i++) {
      const raw: VehicleRaw = rawVehicles[i]
      const vehicle: BjzVehicle = {
        vId: raw.vId === undefined ? '' : raw.vId,
        hphm: raw.hphm === undefined ? '' : raw.hphm,
        hpzl: raw.hpzl === undefined ? BJZ_HPZL_DEFAULT : raw.hpzl,
        innerRemain: raw.ylzqyms === undefined ? -1 : raw.ylzqyms,
        outerRemain: raw.elzqyms === undefined ? -1 : raw.elzqyms
      }
      vehicles.push(vehicle)
      // 官方把六环内、六环外拆成两个数组，必须合并读
      const innerList: Array<PermitRaw> = raw.bzxx === undefined ? [] : raw.bzxx
      const outerList: Array<PermitRaw> = raw.ecbzxx === undefined ? [] : raw.ecbzxx
      for (let j = 0; j < innerList.length; j++) {
        permits.push(this.toPermit(vehicle, innerList[j]))
      }
      for (let k = 0; k < outerList.length; k++) {
        permits.push(this.toPermit(vehicle, outerList[k]))
      }
    }
    return { ok: true, vehicles: vehicles, permits: permits, needLogin: false, reason: '' }
  }

  private toPermit(vehicle: BjzVehicle, raw: PermitRaw): BjzPermitRecord {
    const jjzzl: string = raw.jjzzl === undefined ? '' : raw.jjzzl
    const type: BjzPermitType = permitTypeOf(jjzzl)
    const typeName: string = raw.jjzzlmc !== undefined ? raw.jjzzlmc : ('进京证(' + permitTypeLabel(type) + ')')
    const blockReason: string = raw.bnbzyy === undefined ? '' : raw.bnbzyy
    return {
      vId: vehicle.vId,
      hphm: vehicle.hphm,
      hpzl: vehicle.hpzl,
      jjzzl: jjzzl,
      permitType: type,
      permitTypeName: typeName,
      applyId: raw.applyId === undefined ? '' : raw.applyId,
      effectiveTime: raw.yxqs === undefined ? '' : raw.yxqs,
      expireTime: raw.yxqz === undefined ? '' : raw.yxqz,
      status: raw.blztmc === undefined ? '' : raw.blztmc,
      canRenew: blockReason === '',
      blockReason: blockReason
    }
  }

  /**
   * 拉驾驶人信息。
   * 字段名版本间不统一，按候选键取第一个非空。
   */
  async fetchDriver(): Promise<BjzDriver | undefined> {
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_JSRXX, '{}', true)
    if (!resp.ok) {
      log.w('getJsrxx failed: ' + resp.error)
      return undefined
    }
    let body: DriverBody | undefined = undefined
    try {
      body = JSON.parse(resp.body) as DriverBody
    } catch (e) {
      return undefined
    }
    const raw: DriverRaw | undefined = body.data
    if (raw === undefined) {
      return undefined
    }
    const name: string = raw.jsrxm !== undefined && raw.jsrxm !== ''
      ? raw.jsrxm : (raw.xm !== undefined ? raw.xm : '')
    const licenseNo: string = raw.jszh !== undefined && raw.jszh !== ''
      ? raw.jszh : (raw.sfzmhm !== undefined ? raw.sfzmhm : '')
    const fileNo: string = raw.dabh !== undefined && raw.dabh !== ''
      ? raw.dabh : (raw.dabhbh !== undefined ? raw.dabhbh : '')
    if (name === '' || licenseNo === '') {
      log.w('driver info incomplete')
      return undefined
    }
    return { name: name, licenseNo: licenseNo, fileNo: fileNo }
  }

  /**
   * 驾驶人资格校验。
   * 【非 200 不阻断】官方这个接口对部分正常用户也返回非 200，
   * 参考实现只在日志里记一条，不中止流程。
   */
  async checkNum(driver: BjzDriver): Promise<void> {
    const request: CheckNumRequest = {
      jsrxm: driver.name,
      jszh: driver.licenseNo,
      dabh: driver.fileNo,
      txrxx: [],
      txrkg: '0',
      wtxr: ''
    }
    const payload: string = JSON.stringify(request)
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_CHECK_NUM, payload, true)
    if (!resp.ok) {
      log.w('applyCheckNum non-ok: ' + resp.error)
    }
  }

  /**
   * 查询可选生效日期。
   * 返回空数组表示官方当前没有可办日期（通常是有生效中证件）。
   */
  async checkHandle(vId: string, hphm: string, type: BjzPermitType): Promise<Array<string>> {
    const request: CheckHandleRequest = {
      vId: vId,
      jjzzl: permitTypeCode(type),
      hphm: hphm
    }
    const payload: string = JSON.stringify(request)
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_CHECK_HANDLE, payload, true)
    if (!resp.ok) {
      log.w('checkHandle failed: ' + resp.error)
      return []
    }
    let body: CheckHandleBody | undefined = undefined
    try {
      body = JSON.parse(resp.body) as CheckHandleBody
    } catch (e) {
      return []
    }
    if (body.code !== undefined && body.code !== BJZ_CODE_OK) {
      log.w('checkHandle code ' + String(body.code) + ' ' + (body.msg === undefined ? '' : body.msg))
      return []
    }
    const data: CheckHandleData | undefined = body.data
    if (data === undefined || data.jjrqs === undefined) {
      return []
    }
    return data.jjrqs
  }

  /**
   * 提交申请。
   *
   * 【成功判定】只有拿到 applyId 才算成功；没拿到时交给上层回查 stateList，
   * 不能凭"信息已提交"这句话就报成功。
   */
  async insertApply(payload: BjzApplyPayload): Promise<BjzApplyResult> {
    const body: string = JSON.stringify(payload)
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_INSERT_APPLY, body, true)
    if (resp.unauthorized) {
      return { success: false, applyId: '', pending: false, reason: '登录已过期，请重新授权' }
    }
    if (!resp.ok) {
      return { success: false, applyId: '', pending: false, reason: resp.error !== '' ? resp.error : '提交失败' }
    }
    let parsed: ApplyBody | undefined = undefined
    try {
      parsed = JSON.parse(resp.body) as ApplyBody
    } catch (e) {
      return { success: false, applyId: '', pending: false, reason: '返回内容异常' }
    }
    const code: number = parsed.code === undefined ? -1 : parsed.code
    const msg: string = parsed.msg === undefined ? '' : parsed.msg
    if (code !== BJZ_CODE_OK) {
      return { success: false, applyId: '', pending: false, reason: msg !== '' ? msg : '提交失败' }
    }
    const data: ApplyData | undefined = parsed.data
    let applyId: string = ''
    if (data !== undefined) {
      if (data.applyId !== undefined && data.applyId !== '') {
        applyId = data.applyId
      } else if (data.id !== undefined && data.id !== '') {
        applyId = data.id
      } else if (data.apply_id !== undefined && data.apply_id !== '') {
        applyId = data.apply_id
      } else if (data.sqid !== undefined && data.sqid !== '') {
        applyId = data.sqid
      }
    }
    if (applyId !== '') {
      return { success: true, applyId: applyId, pending: true, reason: '' }
    }
    // 无 applyId：官方给的是"信息已提交"这类文案，真实性待回查
    const looksSubmitted: boolean = msg.indexOf('信息已提交') >= 0 && msg.indexOf('审核') >= 0
    return {
      success: false,
      applyId: '',
      pending: looksSubmitted,
      reason: looksSubmitted ? '提交回执已收到，待核实' : (msg !== '' ? msg : '提交失败')
    }
  }
}

/** 全局单例 */
export const bjzPermitService: BjzPermitService = new BjzPermitService()
