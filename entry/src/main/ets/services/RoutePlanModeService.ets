/**
 * 京行地图 - 路线规划模式（安全 / 常规 / 激进）
 *
 * 三种模式控制"规避路线离摄像头点位有多远"：
 *   - 安全模式：绕得更远，离点位 ≥ SAFE 米，最安全但路线最绕
 *   - 常规模式：离点位 ≥ NORMAL 米，平衡
 *   - 激进模式：离点位 ≥ AGGRESSIVE 米，路线最近，但不低于 AGGRESSIVE 米
 *
 * 【硬约束】三种模式都建立在"路线安全"的前提下：任意模式都必须满足
 *   "整条路线离每个在拍点位都不小于该模式的 minClearM"，
 *   且"路线自身上一处也不剩"（150 米口径）。做不到就如实报规避失败，
 *   绝不拿一条不达标的路线冒充成功——这是之前几轮反复纠正过的口径。
 *
 * 模式经 AppStorage('routePlanMode') 广播，页面用 @StorageProp 响应，
 * 并持久化到本地存储，重启后保持。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0700
const TAG: string = 'RoutePlanModeService'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

/** 安全模式 */
export const MODE_SAFE: string = 'safe'
/** 常规模式（默认） */
export const MODE_NORMAL: string = 'normal'
/** 激进模式 */
export const MODE_AGGRESSIVE: string = 'aggressive'

/** AppStorage 键：页面用 @StorageProp('routePlanMode') 监听模式变化 */
export const MODE_STORAGE_KEY: string = 'routePlanMode'

/** Preferences 文件名 */
const PREF_NAME: string = 'route_mode_store'

/**
 * 一种模式的完整参数。
 * minClearM 是这一档的核心：路线离任何在拍点位的最小距离下限（米）。
 * 其余参数随档位联动微调，保证"更远"这件事在三档间是单调的。
 */
export interface RouteModeSpec {
  /** 模式值 */
  value: string
  /** 模式名（安全模式 / 常规模式 / 激进模式） */
  label: string
  /** 一句话说明（列表里展示） */
  summary: string
  /** 详细说明（选中后展示，讲清"会得到什么样的路线"） */
  detail: string
  /** 路线离在拍点位的最小距离下限（米）。0 表示只要求"不经过"（150 米判定口径） */
  minClearM: number
  /** 绕行途经点的净空目标（米）：途经点本身离点位至少这么远，比 minClearM 更宽 */
  waypointClearM: number
  /** 绕行偏移档（米）：从近到远依次尝试，第一个达标即用 */
  offsetCandidates: Array<number>
  /** 偏移档未达标时允许兜底的最大距离（米） */
  offsetMaxTryM: number
  /** 走廊模式的偏移档（米） */
  corridorOffsets: Array<number>
  /** 走廊模式的途经点软净空门槛（米）：带内达到该值即采用该偏移档 */
  corridorSoftClearM: number
  /** 允许的额外时长（秒）：绕得越远，允许比最快方案慢得越多 */
  extraDurationS: number
}

/** 安全模式：距点 ≥300 米，绕行幅度最大 */
const SAFE_SPEC: RouteModeSpec = {
  value: MODE_SAFE,
  label: '安全模式',
  summary: '路线离点位很远，路线绕，更安全',
  detail: '整条路线离任何在拍点位都不少于 300 米。绕行幅度最大、耗时最长，但被拍到的风险最低。',
  minClearM: 300,
  waypointClearM: 600,
  offsetCandidates: [600, 1000, 1500, 2200],
  offsetMaxTryM: 2200,
  corridorOffsets: [1000, 1600, 2200, 2800],
  corridorSoftClearM: 350,
  extraDurationS: 1200
}

/** 常规模式：距点 ≥180 米（默认档） */
const NORMAL_SPEC: RouteModeSpec = {
  value: MODE_NORMAL,
  label: '常规模式',
  summary: '路线离点位较远',
  detail: '整条路线离任何在拍点位都不少于 180 米。在"绕得开"和"不太绕"之间取平衡，适合日常通勤。',
  minClearM: 180,
  waypointClearM: 450,
  offsetCandidates: [500, 900, 1400, 2000],
  offsetMaxTryM: 2000,
  corridorOffsets: [800, 1200, 1800, 2600],
  corridorSoftClearM: 250,
  extraDurationS: 900
}

/**
 * 激进模式：距点 ≥80 米。
 * 这里仍要求"整条路线一处在拍点位都不剩"（150 米判定口径），
 * 只是途经点贴得更近、绕行幅度更小、允许更快到达——路线更贴近原路线，但依然安全。
 */
const AGGRESSIVE_SPEC: RouteModeSpec = {
  value: MODE_AGGRESSIVE,
  label: '激进模式',
  summary: '路线离点位稍近，路线近',
  detail: '整条路线离任何在拍点位都不少于 80 米，途经点贴着点位边缘走。绕行幅度最小、最接近原路线，耗时最短。',
  minClearM: 80,
  waypointClearM: 260,
  offsetCandidates: [350, 600, 1000, 1500],
  offsetMaxTryM: 1500,
  corridorOffsets: [600, 900, 1400, 2000],
  corridorSoftClearM: 150,
  extraDurationS: 600
}

/** 全部模式（列表展示顺序：从最安全到最激进） */
export const ROUTE_MODE_SPECS: Array<RouteModeSpec> = [SAFE_SPEC, NORMAL_SPEC, AGGRESSIVE_SPEC]

/** 按模式值取参数；未知值回退常规模式 */
export function routeModeSpec(mode: string): RouteModeSpec {
  for (let i = 0; i < ROUTE_MODE_SPECS.length; i++) {
    if (ROUTE_MODE_SPECS[i].value === mode) {
      return ROUTE_MODE_SPECS[i]
    }
  }
  return NORMAL_SPEC
}

export class RoutePlanModeService {
  private store: preferences.Preferences | undefined = undefined

  /** 载入本地持久化的模式并广播到 AppStorage。应用入口调用一次。 */
  init(context: common.Context): void {
    // 先给默认值，避免首帧读到 undefined
    if (AppStorage.get<string>(MODE_STORAGE_KEY) === undefined) {
      AppStorage.setOrCreate<string>(MODE_STORAGE_KEY, MODE_NORMAL)
    }
    preferences.getPreferences(context, PREF_NAME)
      .then((store: preferences.Preferences): void => {
        this.store = store
        const saved: preferences.ValueType = store.getSync(MODE_STORAGE_KEY, MODE_NORMAL)
        const mode: string = typeof saved === 'string' ? saved : MODE_NORMAL
        AppStorage.setOrCreate<string>(MODE_STORAGE_KEY, mode)
        logi('route mode loaded: ' + mode)
      })
      .catch((): void => {
        logw('load route mode failed, fallback to normal')
        AppStorage.setOrCreate<string>(MODE_STORAGE_KEY, MODE_NORMAL)
      })
  }

  /** 当前模式值 */
  current(): string {
    const saved: string | undefined = AppStorage.get<string>(MODE_STORAGE_KEY)
    return saved === undefined ? MODE_NORMAL : saved
  }

  /** 当前模式的完整参数 */
  currentSpec(): RouteModeSpec {
    return routeModeSpec(this.current())
  }

  /** 切换模式：立即广播 + 持久化 */
  setMode(mode: string): void {
    AppStorage.setOrCreate<string>(MODE_STORAGE_KEY, mode)
    this.persist(mode)
    logi('route mode -> ' + mode)
  }

  /** 把模式写入本地存储（失败不影响当前会话，仅下次启动回退为常规模式） */
  private persist(mode: string): void {
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      logw('persist skipped: store not ready')
      return
    }
    store.put(MODE_STORAGE_KEY, mode)
      .then((): Promise<void> => {
        return store.flush()
      })
      .catch((): void => {
        logw('persist route mode failed')
      })
  }
}

/** 全局单例 */
export const routePlanModeService: RoutePlanModeService = new RoutePlanModeService()
