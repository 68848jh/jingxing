/**
 * 京行 - 路线规划模式（安全 / 常规 / 激进）
 *
 * 三种模式控制"规避路线愿意为绕开摄像头多走多远"：
 *   - 安全模式：更愿意绕远，路线离点位通常 ≥ 120 米
 *   - 常规模式：平衡，通常 ≥ 70 米
 *   - 激进模式：尽量少绕，只要不经过即可（通常 ≥ 40 米）
 *
 * 【这里的米数是 minClearM，不是 waypointClearM】三档的 minClearM 是 120 / 70 / 40，
 * 指的是"路线本身离在拍点位的距离"；waypointClearM（300 / 180 / 100）是绕行途经点
 * 自身的净空目标，比路线更宽，不要混着对外讲——曾经商店文案把 300/180 当成路线净空写，
 * 用户按"离 300 米"去理解，实际只保证 120 米，属于虚假宣传。
 *
 * 【成败判据只有一个】路线自身上"经过"（150 米内、且拍向与行进方向相关）
 *   的在拍点位必须为 0。做到了就算规划成功，做不到才报失败并用红圈标出
 *   那几个导致失败的摄像头。
 *
 * 【minClearM 的角色】它是"偏好"不是"门槛"：距离越大越理想，算法会在这个
 *   方向上继续找；但找不到更远的路线时，只要不经过就照样交付成功。
 *   曾经把它当硬约束（"离点位不足 70 米就算失败"），结果是用户手加途经点后
 *   路线明明已经不经过任何摄像头，只因最近处差几十米就被判失败并画红圈——
 *   红圈从"失败原因"变成了"附近有摄像头"的地图标注，属于误用。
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
  /** 路线离在拍点位的最小距离下限（米）。等于判定口径时表示"只要求不经过" */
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

/** 安全模式：尽量远离点位（minClearM ≈120 米，途经点净空 300 米），绕行幅度最大 */
const SAFE_SPEC: RouteModeSpec = {
  value: MODE_SAFE,
  label: '安全模式',
  summary: '路线尽量远离点位，绕得远，更安全',
  detail: '离在拍点位约 120 米以上，绕得最远、最稳。',
  minClearM: 120,
  waypointClearM: 300,
  offsetCandidates: [600, 1000, 1500, 2200],
  offsetMaxTryM: 2200,
  corridorOffsets: [1000, 1600, 2200, 2800],
  corridorSoftClearM: 180,
  extraDurationS: 1200
}

/** 常规模式：尽量远离点位（minClearM ≈70 米，途经点净空 180 米，默认档） */
const NORMAL_SPEC: RouteModeSpec = {
  value: MODE_NORMAL,
  label: '常规模式',
  summary: '路线尽量离点位远一些',
  detail: '离在拍点位约 70 米以上，绕行与耗时取平衡，适合日常通勤。',
  minClearM: 70,
  waypointClearM: 180,
  offsetCandidates: [500, 900, 1400, 2000],
  offsetMaxTryM: 2000,
  corridorOffsets: [800, 1200, 1800, 2600],
  corridorSoftClearM: 110,
  extraDurationS: 900
}

/**
 * 激进模式：几乎不额外绕路，只要路线不经过点位即可（= 判定口径）。
 * 成败判据与其他两档完全一样：路线自身经过的在拍点位必须为 0（判定口径内）。
 *
 * 【三档净空与判定口径的关系】判定口径（CameraDirectionEngine.CAPTURE_REACH_M）
 * 是"真会被拍"的横向半径，现为 12 米；minClearM 是"希望离多远"的偏好，
 * 必须 ≥ 口径才有意义：激进 40 / 常规 70 / 安全 120。
 * 这三档是刻意保留的冗余量，不随口径一起缩——口径缩了只是"不算命中"，
 * 不代表"离得够远"，安全档的价值正在于此。
 * 途经点净空 waypointClearM 与走廊软净空 corridorSoftClearM 按同样比例保持。
 * offsetCandidates / corridorOffsets 是"绕出多远"的档位，与判定口径无关，保持不变——
 * 缩它们会让 navi 换不到隔壁路，反而绕不开。
 */
const AGGRESSIVE_SPEC: RouteModeSpec = {
  value: MODE_AGGRESSIVE,
  label: '激进模式',
  summary: '路线贴近原路，只求不经过点位',
  detail: '几乎不绕路，只保证不经过在拍点位。',
  minClearM: 40,
  waypointClearM: 100,
  offsetCandidates: [350, 600, 1000, 1500],
  offsetMaxTryM: 1500,
  corridorOffsets: [600, 900, 1400, 2000],
  corridorSoftClearM: 60,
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
