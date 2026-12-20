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
  BJZ_TYPE_INNER,
  BJZ_TYPE_OUTER
} from '../config/BjzConfig'
import {
  BjzApplyResult,
  BjzDriver,
  BjzPermitRecord,
  BjzPermitType,
  BjzStateResult,
  BjzVehicle,
  parseBjzTime, todayStart, formatBjzDate, permitTypeCode,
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
  /** 审核状态数字代码（5 审核中 / 6 驳回 / …） */
  blzt?: number | string
  /** 审核不通过原因代码 */
  shsbyy?: string
  /** 审核不通过原因文案 */
  shsbyyms?: string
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
  /** 档案编号：官方返回可能是数字（实测），统一按 string | number 接收再转字符串 */
  dabh?: string | number
  dabhbh?: string | number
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

interface CheckNumBody {
  /** 官方实测返回字符串 "校验通过!"（历史版本返回 true），两种都算通过 */
  data?: boolean | string
  code?: number
  msg?: string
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
  /** 是否港澳台及外籍人士：'0' 否 / '1' 是（官方 App 抓包口径，缺省报「是否港澳台不能为空」） */
  rylx: string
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
  /** 是否港澳台及外籍人士：'0' 否 / '1' 是 */
  rylx: string
  dabh: string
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

/** 用户逐次确认的六环外申请信息。各字段直接对应官方表单，不提供默认地址。 */
export interface BjzOuterApplicationInfo {
  district: string
  districtCode: string
  address: string
  longitude: number
  latitude: number
  mapLongitude: number
  mapLatitude: number
  reasonCode: string
  reasonLabel: string
  roadCode: string
  roadName: string
  applyDate: string
  /** 是否港澳台及外籍人士：'yes' / 'no'（默认否） */
  foreignPerson?: string
  /** 车辆是否已在京：是则填在京详细地址（不再选进京道路） */
  inBeijing?: boolean
  /** 在京详细地址（inBeijing 时必填） */
  stayAddress?: string
}

export interface BjzQualification {
  ok: boolean
  reason: string
}

function filled(value: string): boolean {
  return typeof value === 'string' && value.trim().length > 0
}

export function validTrip(info: BjzOuterApplicationInfo): boolean {
  if (!info || !filled(info.district) || !filled(info.address)) {
    return false
  }
  // 车辆已在京：填在京详细地址，不选进京道路；不在京：必须选进京道路名称
  if (info.inBeijing === true) {
    return filled(info.stayAddress ?? '')
  }
  return filled(info.roadName)
}

export function buildOuterPayload(vehicle: BjzVehicle, driver: BjzDriver,
  info: BjzOuterApplicationInfo, date: string,
  type: BjzPermitType = BjzPermitType.OUTER): BjzApplyPayload | undefined {
  const time: number = parseBjzTime(date)
  if (!validTrip(info) || time < todayStart() || formatBjzDate(time) !== date || !vehicle.listsComplete
    || !filled(vehicle.vId) || !filled(vehicle.hphm) || !filled(vehicle.hpzl)
    || !filled(driver.name) || !filled(driver.licenseNo)) {
    // 档案编号（dabh）官方 getJsrxx 不返回、可为空，不作为提交前置条件
    return undefined
  }
  const districtCode: string = filled(info.districtCode) ? info.districtCode.trim() : info.district.trim()
  const reasonCode: string = filled(info.reasonCode) ? info.reasonCode.trim() : '01'
  const reasonLabel: string = filled(info.reasonLabel) ? info.reasonLabel.trim() : '自驾旅游'
  const coord = (value: number, low: number, high: number): string =>
    Number.isFinite(value) && value >= low && value <= high ? String(value) : ''
  return {
    sqdzgdjd: coord(info.longitude, 115, 118),
    sqdzgdwd: coord(info.latitude, 39, 42),
    sqdzbdjd: coord(info.mapLongitude, 115, 118),
    sqdzbdwd: coord(info.mapLatitude, 39, 42),
    xxdz: info.address.trim(),
    sfzj: '1',
    zjxxdz: info.inBeijing === true ? (info.stayAddress ?? '').trim() : info.address.trim(),
    hpzl: vehicle.hpzl,
    vId: vehicle.vId,
    jsrxm: driver.name,
    jszh: driver.licenseNo,
    // 官方 App 抓包：rylx 必填（'0' 否 / '1' 是）；dabh 可为空串
    rylx: info.foreignPerson === 'yes' ? '1' : '0',
    dabh: driver.fileNo,
    hphm: vehicle.hphm,
    txrxx: [],
    jjdq: districtCode,
    jjmd: reasonCode,
    jjmdmc: reasonLabel,
    jjlk: info.roadCode.trim(),
    jjlkmc: info.roadName.trim(),
    area: info.district.trim(),
    jjdzgdwd: '',
    jjdzgdjd: '',
    // 车辆是否在京：在京填 '1'（zjxxdz 用用户填写的在京详细地址），不在京保持空串（官方抓包口径）
    jingState: info.inBeijing === true ? '1' : '',
    zjxxdzgdjd: String(info.longitude),
    zjxxdzgdwd: String(info.latitude),
    jjlkgdjd: '',
    jjlkgdwd: '',
    jjrq: date,
    jjzzl: permitTypeCode(type)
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
    allowLogin: boolean, canSubmit?: () => boolean): Promise<BjzHttpResult> {
    const tokenResult: BjzTokenResult = await bjzSessionService.ensureJjzToken()
    // 等待登录状态期间可能跨日、关闭自动续办或退出授权。在实际发出申请前再查一次。
    if (canSubmit && !canSubmit()) {
      return { ok: false, status: 0, body: '', unauthorized: false, error: '授权、设置或日期已变化，已停止提交', sent: false }
    }
    if (!tokenResult.ok) {
      return {
        ok: false,
        status: tokenResult.needLogin ? 401 : 0,
        body: '',
        unauthorized: tokenResult.needLogin,
        error: tokenResult.reason,
        sent: false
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
    if (!body) {
      return { ok: false, vehicles: [], permits: [], needLogin: false, reason: '证件响应为空' }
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
    // 【必须索引访问】ArkTS 里 JSON.parse 得到的嵌套 Record 点访问动态属性会返回
    // undefined（实测 data.bzclxx 点访问 undefined、data['bzclxx'] 正常），
    // 车辆列表整段统一走索引访问 + typeof 校验。
    const dataRec: Object | undefined = (body as Record<string, Object>)['data']
    const bzclxxRaw: Object | undefined = dataRec !== undefined && dataRec !== null && typeof dataRec === 'object'
      ? (dataRec as Record<string, Object>)['bzclxx'] : undefined
    if (!Array.isArray(bzclxxRaw)) {
      log.evt('state_list_abnormal', 'code=' + String(code)
        + ' msg=' + String(body.msg ?? '')
        + ' bodyKeys=' + Object.keys(body).join(',')
        + ' data=' + (dataRec === undefined ? 'undefined' : (dataRec === null ? 'null' : 'obj'))
        + ' dataKeys=' + (dataRec !== undefined && dataRec !== null
          ? Object.keys(dataRec as Record<string, Object>).join(',') : '-')
        + ' bzclxx=' + (bzclxxRaw === undefined ? 'undefined' : typeof bzclxxRaw))
      return { ok: false, vehicles: [], permits: [], needLogin: false, reason: '车辆列表异常' }
    }
    const rawVehicles: Array<VehicleRaw> = bzclxxRaw as Array<VehicleRaw>
    const seen: Set<string> = new Set<string>()
    const vehicles: Array<BjzVehicle> = []
    const permits: Array<BjzPermitRecord> = []
    for (let i = 0; i < rawVehicles.length; i++) {
      const rawRec: Record<string, Object> = rawVehicles[i] as Record<string, Object>
      const vId: string = typeof rawRec['vId'] === 'string' ? rawRec['vId'] as string : ''
      const hphm: string = typeof rawRec['hphm'] === 'string' ? rawRec['hphm'] as string : ''
      const hpzl: string = typeof rawRec['hpzl'] === 'string' ? rawRec['hpzl'] as string : ''
      if (!filled(vId) || !filled(hphm) || !filled(hpzl) || seen.has(vId) || seen.has(hphm)) {
        return { ok: false, vehicles: [], permits: [], needLogin: false, reason: '车辆资料缺失或重复' }
      }
      seen.add(vId)
      seen.add(hphm)
      const bzxxRaw: Object | undefined = rawRec['bzxx']
      const ecbzxxRaw: Object | undefined = rawRec['ecbzxx']
      const vehicle: BjzVehicle = {
        vId: vId, hphm: hphm, hpzl: hpzl,
        innerRemain: typeof rawRec['ylzqyms'] === 'number' ? rawRec['ylzqyms'] as number : -1,
        outerRemain: typeof rawRec['elzqyms'] === 'number' ? rawRec['elzqyms'] as number : -1,
        listsComplete: Array.isArray(bzxxRaw) && Array.isArray(ecbzxxRaw)
      }
      vehicles.push(vehicle)
      // 官方把六环内、六环外拆成两个数组，必须合并读
      // 【官方列表语义】bzxx 与 ecbzxx 都可能包含六环内/六环外两类证
      // （实测六环外证出现在 bzxx：bzxx[0].jjzzl="02"），类型以记录里的 jjzzl
      // 字段为准，不能按列表归属推断——否则六环外证会被判成 UNKNOWN，
      // 卡片误报「证件类型或车辆信息需要核实」。
      const bothLists: Array<PermitRaw> = []
      if (Array.isArray(bzxxRaw)) {
        const a: Array<PermitRaw> = bzxxRaw as Array<PermitRaw>
        for (let j = 0; j < a.length; j++) {
          bothLists.push(a[j])
        }
      }
      if (Array.isArray(ecbzxxRaw)) {
        const b: Array<PermitRaw> = ecbzxxRaw as Array<PermitRaw>
        for (let j = 0; j < b.length; j++) {
          bothLists.push(b[j])
        }
      }
      for (let j = 0; j < bothLists.length; j++) {
        permits.push(this.toPermit(vehicle, bothLists[j]))
      }
    }
    let detail: string = ''
    for (let i = 0; i < permits.length; i++) {
      const p: BjzPermitRecord = permits[i]
      detail += (i > 0 ? ' | ' : '') + p.hphm.slice(-4) + '/' + p.jjzzl + '/' + p.status
        + '/' + p.effectiveTime + '~' + p.expireTime
    }
    log.evt('state_list_parsed', 'vehicles=' + String(vehicles.length) + ' permits=' + String(permits.length)
      + ' detail=' + detail)
    return { ok: true, vehicles: vehicles, permits: permits, needLogin: false, reason: '' }
  }

  private toPermit(vehicle: BjzVehicle, raw: PermitRaw): BjzPermitRecord {
    // JSON.parse 元素同样走索引访问（点访问实测会丢字段）
    const rec: Record<string, Object> = (raw ?? {}) as Record<string, Object>
    const jjzzl: string = typeof rec['jjzzl'] === 'string' ? rec['jjzzl'] as string : ''
    const typeName: string = typeof rec['jjzzlmc'] === 'string' ? rec['jjzzlmc'] as string : ''
    // 类型以 jjzzl 为准；仅当类型名（jjzzlmc）非空且与代码相互矛盾时按 UNKNOWN 保守处理
    // （jjzzlmc 缺失是常态，不能因为名称空就丢记录）
    const type0: BjzPermitType = permitTypeOf(jjzzl)
    const expected: string = type0 === BjzPermitType.OUTER ? '六环外'
      : (type0 === BjzPermitType.INNER ? '六环内' : '')
    const type: BjzPermitType = typeName !== '' && expected !== '' && !typeName.includes(expected)
      ? BjzPermitType.UNKNOWN : type0
    const blockReason: string = typeof rec['bnbzyy'] === 'string' ? rec['bnbzyy'] as string : ''
    return {
      vId: vehicle.vId,
      hphm: vehicle.hphm,
      hpzl: vehicle.hpzl,
      jjzzl: jjzzl,
      permitType: type,
      permitTypeName: typeName || ('进京证(' + permitTypeLabel(type) + ')'),
      applyId: typeof rec['applyId'] === 'string' ? rec['applyId'] as string : '',
      effectiveTime: typeof rec['yxqs'] === 'string' ? rec['yxqs'] as string : '',
      expireTime: typeof rec['yxqz'] === 'string' ? rec['yxqz'] as string : '',
      status: typeof rec['blztmc'] === 'string' ? rec['blztmc'] as string : '',
      canRenew: blockReason === '',
      blockReason: blockReason,
      // 审核不通过原因：优先官方文案 shsbyyms，其次代码 shsbyy
      rejectReason: typeof rec['shsbyyms'] === 'string' && (rec['shsbyyms'] as string) !== ''
        ? rec['shsbyyms'] as string
        : (typeof rec['shsbyy'] === 'string' ? rec['shsbyy'] as string : '')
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
    const raw: DriverRaw | undefined = body && body.code === BJZ_CODE_OK ? body.data : undefined
    if (!raw) {
      log.w('getJsrxx no data: code=' + String(body && body.code !== undefined ? body.code : -1)
        + ' msg=' + String(body && body.msg !== undefined ? body.msg : ''))
      return undefined
    }
    const name: string = raw.jsrxm !== undefined && raw.jsrxm !== ''
      ? raw.jsrxm : (raw.xm !== undefined ? raw.xm : '')
    const licenseNo: string = raw.jszh !== undefined && raw.jszh !== ''
      ? raw.jszh : (raw.sfzmhm !== undefined ? raw.sfzmhm : '')
    const fileNo: string = raw.dabh !== undefined && raw.dabh !== null && String(raw.dabh) !== ''
      ? String(raw.dabh)
      : (raw.dabhbh !== undefined && raw.dabhbh !== null ? String(raw.dabhbh) : '')
    // 【档案编号可为空】官方 getJsrxx 实测只返回姓名与驾驶证号（dabh 为空），
    // 官方 App「人员信息」步骤也只有这两项。checkNum/申请里的 dabh 按官方
    // 抓包口径传字符串 "null"。真正必需的只有姓名与驾驶证号。
    if (!filled(name) || !filled(licenseNo)) {
      log.w('driver info incomplete: keys=' + Object.keys(raw).join(',')
        + ' name=' + String(filled(name)) + ' license=' + String(filled(licenseNo))
        + ' file=' + String(filled(fileNo)))
      return undefined
    }
    return { name: name, licenseNo: licenseNo, fileNo: fileNo }
  }

  async checkNum(driver: BjzDriver): Promise<BjzQualification> {
    const request: CheckNumRequest = {
      jsrxm: driver.name,
      jszh: driver.licenseNo,
      dabh: driver.fileNo !== '' ? driver.fileNo : '',
      rylx: driver.foreignPerson === 'yes' ? '1' : '0',
      txrxx: [],
      txrkg: '0',
      wtxr: ''
    }
    const payload: string = JSON.stringify(request)
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_CHECK_NUM, payload, true)
    if (!resp.ok) {
      log.w('applyCheckNum non-ok: ' + resp.error)
      return { ok: false, reason: resp.error !== '' ? resp.error : '驾驶人资格校验失败' }
    }
    let body: CheckNumBody | undefined = undefined
    try {
      body = JSON.parse(resp.body) as CheckNumBody
    } catch (e) {
      return { ok: false, reason: '驾驶人资格校验回执异常，已停止申请' }
    }
    if (!body) {
      return { ok: false, reason: '无法确认驾驶人资格' }
    }
    if (body.code !== BJZ_CODE_OK) {
      // 官方拒绝原因落盘（如「是否港澳台不能为空」），便于定位缺字段/口径问题
      log.evt('check_num_rejected', 'code=' + String(body.code) + ' msg=' + String(body.msg ?? ''))
      return { ok: false, reason: body.msg !== undefined && body.msg !== '' ? body.msg : '驾驶人资格校验未通过' }
    }
    // 官方 2026-12 抓包：data 是字符串 "校验通过!"（不是 boolean true），
    // 两种口径都算通过，否则资格校验永远误判失败
    if (body.data !== true && body.data !== '校验通过!') {
      return { ok: false, reason: '无法确认驾驶人资格，已停止申请' }
    }
    return { ok: true, reason: '' }
  }

  /**
   * 查询可选生效日期。
   * 返回空数组表示官方当前没有可办日期（通常是有生效中证件）。
   */
  async checkHandle(vId: string, hphm: string, type: BjzPermitType): Promise<Array<string>> {
    const typeCode: string = permitTypeCode(type)
    if (typeCode === '') {
      log.w('checkHandle skipped for unknown permit type')
      return []
    }
    const request: CheckHandleRequest = {
      vId: vId,
      jjzzl: typeCode,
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
    if (!body || body.code !== BJZ_CODE_OK) {
      return []
    }
    const data: CheckHandleData | undefined = body.data
    if (!data || !Array.isArray(data.jjrqs)) {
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
  async insertApply(payload: BjzApplyPayload, canSubmit: () => boolean): Promise<BjzApplyResult> {
    const date = parseBjzTime(payload.jjrq)
    if ((payload.jjzzl !== BJZ_TYPE_OUTER && payload.jjzzl !== BJZ_TYPE_INNER)
      || date < todayStart() || formatBjzDate(date) !== payload.jjrq || !canSubmit()) {
      return { success: false, pending: false, applyId: '', reason: '授权、证件类型或申请日期异常，已停止提交' }
    }
    const body: string = JSON.stringify(payload)
    const resp: BjzHttpResult = await this.postBusiness(BJZ_PATH_INSERT_APPLY, body, false, canSubmit)
    if (resp.sent === false) {
      return { success: false, applyId: '', pending: false, reason: resp.error }
    }
    if (resp.unauthorized) {
      return { success: false, applyId: '', pending: false, reason: '登录已过期，请重新授权' }
    }
    if (!resp.ok) {
      // 超时、断网、网关错误可能发生在服务端已受理之后，结果不确定时必须回查。
      const ambiguous: boolean = resp.status === 0 || resp.status === 408 || resp.status === 409 || resp.status >= 500
      return {
        success: false, applyId: '', pending: ambiguous,
        reason: resp.error !== '' ? resp.error : '提交状态待核实'
      }
    }
    let parsed: ApplyBody | undefined = undefined
    try {
      parsed = JSON.parse(resp.body) as ApplyBody
    } catch (e) {
      return { success: false, applyId: '', pending: true, reason: '提交回执异常，结果待核实' }
    }
    // 未识别的业务码不能等同于明确拒绝，保留防重记录，交给状态查询核实。
    if (!parsed || parsed.code !== BJZ_CODE_OK) {
      log.evt('insert_apply_rejected', 'code=' + String(parsed && parsed.code !== undefined ? parsed.code : -1)
        + ' msg=' + String(parsed && parsed.msg !== undefined ? parsed.msg : ''))
      return { success: false, applyId: '', pending: true, reason: '提交结果待核实' }
    }
    const msg: string = parsed.msg === undefined ? '' : parsed.msg
    const data: ApplyData | undefined = parsed.data
    let applyId: string = ''
    if (data) {
      if (typeof data.applyId === 'string' && filled(data.applyId)) {
        applyId = data.applyId
      } else if (typeof data.id === 'string' && filled(data.id)) {
        applyId = data.id
      } else if (typeof data.apply_id === 'string' && filled(data.apply_id)) {
        applyId = data.apply_id
      } else if (typeof data.sqid === 'string' && filled(data.sqid)) {
        applyId = data.sqid
      }
    }
    if (applyId !== '') {
      return { success: true, applyId: applyId, pending: true, reason: '' }
    }
    // 成功码但无申请编号时，不依赖文案版本判断是否受理，统一回查。
    return {
      success: false,
      applyId: '',
      pending: true,
      reason: msg !== '' ? msg : '提交回执已收到，待核实'
    }
  }
}

/** 全局单例 */
export const bjzPermitService: BjzPermitService = new BjzPermitService()
