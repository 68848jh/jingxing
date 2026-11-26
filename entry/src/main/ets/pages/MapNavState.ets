import { MatchedCamera } from '../services/RouteService'

/**
 * 导航途中一个点位在路线上的固定位置。
 *
 * 【为什么要提前算定、而不是每 tick 现算】这是"下一拍摄点一直在切换"的根因所在。
 * 旧实现每 tick 调 `NavService.projectAfter(点位, 折线, 已行驶弧长)`：
 * 它把搜索范围限制在"已行驶弧长之后"，然后把 t 夹到 [0,1]。
 * 于是一个**刚刚驶过**的点位会被夹到下一段折线的起点，
 * 得到一个 `arclenM ≈ 已行驶弧长` 的假位置——表现为"它还有几米就到"。
 * 而随着已行驶弧长跨过一个个折线顶点，这个假位置在 0~段长之间来回摆，
 * 与真正在前方的点位轮流胜出，面板上的名字就一秒一变。
 *
 * 改成一次算定真实弧长后，"前方距离"变成单调递减的减法，
 * 驶过（超过 NAV_CAM_PASSED_M）就永久退出候选，不可能再跳回来。
 */
export interface NavRouteCamera {
  /** 点位本体（含标题、执法类型、距路线横向距离） */
  cam: MatchedCamera
  /** 点位在路线上的弧长（米），从起点算起，导航期间固定不变 */
  arclenM: number
}

export interface NavTrackingState {
  navActive: boolean
  navArrived: boolean
  navRemainM: number
  navRemainS: number
  navTraveledM: number
  navTotalM: number
  navOffRoute: boolean
  navLocating: boolean
  navWarn: string
  navNextCamera: MatchedCamera | null
  /**
   * 本轮导航的"路线上点位"表（按弧长升序）。
   *
   * 导航开始时建一次，之后只读。旧实现每 tick 都重新做一遍
   * "点位 × 折线点"的全量比对（城区实测 3M 次点段投影 / tick，约 150ms），
   * 1 秒一次的 tick 有一大半时间耗在这上面，主线程一直在掉帧。
   */
  navRouteCameras: Array<NavRouteCamera>
}

export function prepareNavTrackingState(state: NavTrackingState, totalMeters: number, totalSeconds: number): void {
  state.navActive = true
  state.navArrived = false
  state.navRemainM = totalMeters
  state.navRemainS = totalSeconds
  state.navTraveledM = 0
  state.navTotalM = totalMeters
  state.navOffRoute = false
  state.navLocating = true
  state.navWarn = ''
  state.navNextCamera = null
  state.navRouteCameras = []
}

export function resetNavTrackingState(state: NavTrackingState): void {
  state.navActive = false
  state.navArrived = false
  state.navRemainM = 0
  state.navRemainS = 0
  state.navTraveledM = 0
  state.navTotalM = 0
  state.navOffRoute = false
  state.navLocating = false
  state.navWarn = ''
  state.navNextCamera = null
  state.navRouteCameras = []
}
