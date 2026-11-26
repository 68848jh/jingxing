/**
 * 京行 - 进京证持证状态
 *
 * 【职责】回答一个问题：按用户当前的持证状态，某个执法类型的点位还会不会拍他？
 *   进而决定"哪些点位要参与规避计算"。
 *
 * 【政策口径】
 *   - 未办理：进六环内、六环外都会被拍 → 全量执法类型都算；
 *   - 六环外证：只允许在六环外行驶，进六环内仍会被拍 → 六环内的执法仍算；
 *   - 六环内证：六环内、六环外都合法 → 只剩"高峰期限行"仍算
 *     （高峰期限行是独立于进京证的规则，进京证不豁免它）。
 *
 * 【为什么按执法类型过滤，而不是按地理位置判断"在不在六环内"】
 * 数据源已经给每个点位标了执法类型（iconType → EnforcementType），
 * 这就是"这个点位管什么证"的权威答案，比拿六环多边形做点在多边形内判定更准，
 * 也不用维护六环边界坐标。数据里每个点位都自带执法类型
 * （INNER_PERMIT / PEAK_HOURS / OUTER_PERMIT 都有，另有少量未标），
 * 不用自己按坐标推算。
 *
 * 【本期只开放 未办理 / 六环外】六环内档位置灰不可点（办了六环内证的用户
 * 大概率不会用这个应用），但判定逻辑已按它写好，将来放开只需去掉 UI 置灰。
 *
 * 状态经 AppStorage('permitStatus') 广播，页面用 @StorageProp 响应，
 * 并持久化到本地存储，重启后保持。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { EnforcementType, MapMarkerData, PermitStatus } from '../models/MapDataSource'

const DOMAIN: number = 0x0700
const TAG: string = 'PermitStatusService'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

/** AppStorage 键：页面用 @StorageProp('permitStatus') 监听状态变化 */
export const PERMIT_STORAGE_KEY: string = 'permitStatus'

/** Preferences 文件名 */
const PREF_NAME: string = 'permit_status_store'

/** 一种持证状态的展示信息 */
export interface PermitStatusSpec {
  /** 状态值 */
  value: string
  /** 按钮短标签 */
  label: string
  /** 完整说明（列表/提示用） */
  detail: string
  /** 本期是否可选（false = 按钮置灰） */
  selectable: boolean
}

/** 未办理（默认，全量点位参与计算） */
const NONE_SPEC: PermitStatusSpec = {
  value: PermitStatus.NONE,
  label: '未办理',
  detail: '未办证，全部点位参与规避',
  selectable: true
}

/** 六环内（本期置灰：办了六环内证的用户大概率不需要本应用） */
const INNER_SPEC: PermitStatusSpec = {
  value: PermitStatus.INNER,
  label: '六环内',
  detail: '六环内外合法，仅高峰限行仍拍',
  selectable: false
}

/** 六环外（仅六环内的执法点位参与计算） */
const OUTER_SPEC: PermitStatusSpec = {
  value: PermitStatus.OUTER,
  label: '六环外',
  detail: '六环外合法，进六环内仍会被拍',
  selectable: true
}

/** 全部状态（展示顺序：未办理 → 六环内 → 六环外） */
export const PERMIT_STATUS_SPECS: Array<PermitStatusSpec> = [NONE_SPEC, INNER_SPEC, OUTER_SPEC]

/** 按状态值取展示信息；未知值回退"未办理"（保守：全量参与计算） */
export function permitStatusSpec(status: string): PermitStatusSpec {
  for (let i = 0; i < PERMIT_STATUS_SPECS.length; i++) {
    if (PERMIT_STATUS_SPECS[i].value === status) {
      return PERMIT_STATUS_SPECS[i]
    }
  }
  return NONE_SPEC
}

/**
 * 按持证状态判断"某个执法类型还会不会拍本车"。
 *
 * 高峰期限行：任何证都不豁免（独立规则，进京证不管高峰限行）。
 * 六环内证执法：办了六环内证才豁免。
 * 六环外证执法：办了六环内证或六环外证都豁免（六环内证覆盖六环外）。
 */
export function enforcementApplies(status: string, type: EnforcementType): boolean {
  switch (type) {
    case EnforcementType.PEAK_HOURS:
      return true
    case EnforcementType.INNER_PERMIT:
      return status !== PermitStatus.INNER
    case EnforcementType.OUTER_PERMIT:
      return status === PermitStatus.NONE
    default:
      return true
  }
}

/**
 * 现在是否处于早晚高峰限行时段。
 *
 * 口径（外埠车五环内高峰禁行）：工作日 7:00-9:00、17:00-20:00。
 *   - 周六日直接不算高峰；
 *   - 节假日按工作日处理（**保守**：宁可多算风险，也不要在节假日漏判——
 *     这里不依赖网络请求节假日数据，接口失败时不会因为"查不到"而放宽判定）。
 *
 * 【为什么要它】336 个 PEAK_HOURS 点位在任何时段都被当成满额风险，
 * 导致中午 12 点、晚上 21 点规划时照样为它们绕远路——用户看到的
 * 就是"明明不用绕却绕了"。按当前时段剔除这批点位，路线会更短更合理。
 */
export function isPeakHoursNow(): boolean {
  const now: Date = new Date()
  const day: number = now.getDay()
  // 0=周日, 6=周六：周末不实行高峰限行
  if (day === 0 || day === 6) {
    return false
  }
  const minutes: number = now.getHours() * 60 + now.getMinutes()
  const morning: boolean = minutes >= 7 * 60 && minutes < 9 * 60
  const evening: boolean = minutes >= 17 * 60 && minutes < 20 * 60
  return morning || evening
}

/** 点位是否"只带高峰限行这一种执法类型"（这类点位在非高峰时段完全不拍） */
function isPeakHoursOnly(data: MapMarkerData): boolean {
  const types: EnforcementType[] | undefined = data.enforcementTypes
  if (types === undefined || types.length === 0) {
    // 未标类型的点位不按高峰处理（保守保留）
    return false
  }
  for (let i = 0; i < types.length; i++) {
    if (types[i] !== EnforcementType.PEAK_HOURS) {
      return false
    }
  }
  return true
}

/**
 * 某个点位在当前持证状态 + 当前时段下是否仍要参与规避计算。
 *
 * 两道过滤（任一不通过就剔除）：
 *   1) 证类型：办了六环外证后六环外的执法点位不再拍本车；
 *   2) 时段：非高峰时段，"只带高峰限行"的点位完全不拍。
 *
 * 判定规则（任一类型仍会拍 → 计入）：
 *   - 点位没有执法类型（iconType 4/5，位置待确认 / 不确定是否被罚）→ **保守计入**，
 *     宁可在没风险的地方多绕一点，也不要漏掉真会拍的点位；
 *   - 有执法类型 → 逐个判断，只要有一个仍适用就算。
 *
 * 【为什么把时段过滤放在这里而不是搜索/评估内部】
 * 这里是比对池的唯一构建入口（buildRouteCameraPool），在这一层剔除后，
 * 图搜索、评估引擎、失败判定、面板清单全部自动一致，
 * 不需要在每个算法里各写一遍时段判断（那样迟早出现口径分裂）。
 */
export function shouldCountPoint(status: string, data: MapMarkerData): boolean {
  const types: EnforcementType[] | undefined = data.enforcementTypes
  if (types === undefined || types.length === 0) {
    return true
  }
  // 非高峰时段剔除"纯高峰限行"点位
  if (!isPeakHoursNow() && isPeakHoursOnly(data)) {
    return false
  }
  for (let i = 0; i < types.length; i++) {
    if (enforcementApplies(status, types[i])) {
      return true
    }
  }
  return false
}

export class PermitStatusService {
  private store: preferences.Preferences | undefined = undefined

  /** 载入本地持久化的状态并广播到 AppStorage。应用入口调用一次。 */
  init(context: common.Context): void {
    // 先给默认值，避免首帧读到 undefined
    if (AppStorage.get<string>(PERMIT_STORAGE_KEY) === undefined) {
      AppStorage.setOrCreate<string>(PERMIT_STORAGE_KEY, PermitStatus.NONE)
    }
    preferences.getPreferences(context, PREF_NAME)
      .then((store: preferences.Preferences): void => {
        this.store = store
        const saved: preferences.ValueType = store.getSync(PERMIT_STORAGE_KEY, PermitStatus.NONE)
        let status: string = typeof saved === 'string' ? saved : PermitStatus.NONE
        // 持久化里若存着本期未开放的值（六环内），回落到未办理，
        // 避免出现"界面上没这个选项、实际却在用它算"的错位
        if (!permitStatusSpec(status).selectable) {
          status = PermitStatus.NONE
        }
        AppStorage.setOrCreate<string>(PERMIT_STORAGE_KEY, status)
        logi('permit status loaded: ' + status)
      })
      .catch((): void => {
        logw('load permit status failed, fallback to none')
        AppStorage.setOrCreate<string>(PERMIT_STORAGE_KEY, PermitStatus.NONE)
      })
  }

  /** 当前状态值 */
  current(): string {
    const saved: string | undefined = AppStorage.get<string>(PERMIT_STORAGE_KEY)
    return saved === undefined ? PermitStatus.NONE : saved
  }

  /** 当前状态的展示信息 */
  currentSpec(): PermitStatusSpec {
    return permitStatusSpec(this.current())
  }

  /** 当前状态下某点位是否参与规避计算 */
  countsPoint(data: MapMarkerData): boolean {
    return shouldCountPoint(this.current(), data)
  }

  /** 切换状态：立即广播 + 持久化。不可选的状态直接忽略。 */
  setStatus(status: string): void {
    if (!permitStatusSpec(status).selectable) {
      logw('setStatus rejected (not selectable): ' + status)
      return
    }
    AppStorage.setOrCreate<string>(PERMIT_STORAGE_KEY, status)
    this.persist(status)
    logi('permit status -> ' + status)
  }

  /** 写入本地存储（失败不影响当前会话，仅下次启动回退为未办理） */
  private persist(status: string): void {
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      logw('persist skipped: store not ready')
      return
    }
    store.put(PERMIT_STORAGE_KEY, status)
      .then((): Promise<void> => {
        return store.flush()
      })
      .catch((): void => {
        logw('persist permit status failed')
      })
  }
}

/** 全局单例 */
export const permitStatusService: PermitStatusService = new PermitStatusService()
