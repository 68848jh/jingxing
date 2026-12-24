import { UIContext } from '@kit.ArkUI'
import { common } from '@kit.AbilityKit'
import { geoLocationManager } from '@kit.LocationKit'
import { MapEngine } from '../map/MapEngine'
import { mapCommon } from '@kit.MapKit'
import { CoordSystem } from '../models/MapDataSource'
import { LocateResult, LocateState, LocationPermLevel, LocationService } from '../services/LocationService'
import { NavProgress, NavService, RouteProjection } from '../services/NavService'
import { usageAnalytics, UsageAction } from '../services/UsageAnalytics'
import { CameraPointStatus, MapMarkerData } from '../models/MapDataSource'
import { CameraCandidate, MatchedCamera, RoutePlanItem, RouteService, ROUTE_CAMERA_THRESHOLD_M } from '../services/RouteService'
import { makeLogger } from '../utils/AppLog'
import { NavTrackingState, NavRouteCamera, prepareNavTrackingState } from './MapNavState'

const log = makeLogger('MapNavFlow')
/** 导航定位轮询间隔：1 秒。2 秒一次时剩余距离与进度线整段跳变，观感很"卡"。 */
const NAV_TICK_MS: number = 1000
/**
 * 进度线重绘步长（米）。setPoints 是同步原地改点，没有重建开销，
 * 所以步长可以压到很小——8 米在市区约等于"每 tick 都更新"，
 * 视觉上连续，而不是每 40 米跳一格。
 */
const NAV_REDRAW_STEP_M: number = 8
/**
 * 判定"已经驶过某个点位"的余量（米）。
 *
 * 【为什么是 5 而不是 0】弧长是按折线累加算的，定位点本身有十几米误差，
 * 车身也还有长度。留 5 米余量，让"正在从它旁边经过"的那一两秒里
 * 它仍然显示为"下一拍摄点"——那正是最该提醒的时刻。
 * 超过 5 米就彻底退出候选，不再回到候选集里（这一点是"不再切换"的关键）。
 */
const NAV_CAM_PASSED_M: number = 5

/**
 * 连续定位订阅回调（导航会话期间持有）。
 * 【模块级而不是挂 host】全程只有一个导航会话（单 MapPage），回调只做
 * "记下最新一帧"一件事；停止导航的所有路径汇聚到 stopNavTracking，
 * 由它调 stopNavLocationWatch 退订，不会泄漏。
 */
let navLocListener: ((loc: geoLocationManager.Location) => void) | null = null
/** 连续定位最新一帧；tick 只读它，不再每秒发起一次性的定位请求 */
let navLocLatest: geoLocationManager.Location | null = null

/**
 * 开始导航连续定位订阅（NAVIGATION 场景）。
 * 失败返回 false，tick 内部退回"每秒单次定位"的旧路径，功能不缺失。
 */
export function startNavLocationWatch(): boolean {
  stopNavLocationWatch()
  navLocListener = (loc: geoLocationManager.Location): void => {
    navLocLatest = loc
  }
  const ok: boolean = LocationService.startNavLocationWatch(navLocListener)
  if (!ok) {
    navLocListener = null
  }
  return ok
}

/** 停止导航连续定位订阅（幂等）。所有停止导航的路径都必须经过这里。 */
export function stopNavLocationWatch(): void {
  if (navLocListener !== null) {
    LocationService.stopLocationWatch(navLocListener)
    navLocListener = null
  }
  navLocLatest = null
}

export interface NavFlowHost extends NavTrackingState {
  routeSelectedIndex: number
  routeItems: Array<RoutePlanItem>
  routeCameraPool: Array<CameraCandidate>
  navStopFlag: boolean
  /** 导航会话代际：停止/重启/关闭路线/销毁后，旧异步回调全部失效 */
  navSessionSeq: number
  navTimer: number
  navAnchorM: number
  navDrawnM: number
  navOffRouteNotified: boolean
  navArrivedNotified: boolean
  /** tick 防重入锁及持锁会话；finally 只能由持锁会话复位 */
  navTickBusy: boolean
  navTickOwner: number
  routePanelVisible: boolean
  routePanelCollapsed: boolean
  editingEnd: string
  editingText: string
  engine: MapEngine
  showToast(message: string, isError: boolean): void
  stopNav(backToRoute: boolean): void
  getUIContext(): UIContext
}

export async function startNavFlow(host: NavFlowHost): Promise<void> {
  const idx: number = host.routeSelectedIndex
  if (host.routeItems.length === 0) {
    host.showToast('还没有规划好的路线，请先点一个点位规划路线', true)
    return
  }
  if (idx < 0 || idx >= host.routeItems.length) {
    host.showToast('请先选择一条路线', true)
    return
  }
  const route: RoutePlanItem = host.routeItems[idx]
  if (route.polyline.length < 2) {
    host.showToast('路线数据不完整，无法开始导航', true)
    return
  }
  if (!host.engine.isReady()) {
    host.showToast('地图尚未就绪，暂时无法开始导航', true)
    return
  }

  const ctx: common.Context = host.getUIContext().getHostContext() as common.Context
  // 先停止旧会话再等待权限；权限返回时只允许最后一次启动请求继续。
  host.stopNav(false)
  const session: number = ++host.navSessionSeq
  host.navStopFlag = false
  const isCurrent = (): boolean => {
    return session === host.navSessionSeq && host.navStopFlag === false
  }
  // 用户主动点击「开始导航」：导航必须用精确定位，此处一次携带
  // APPROXIMATELY_LOCATION + LOCATION 两个权限补齐（LOCATION 不可单独申请，
  // 一次只弹一个框，审核 7.20）。
  // 正常路径下路线规划阶段已授权，这里静默通过不弹框；仅在用户规划时
  // 手改过起点（跳过了定位）的情况下才补弹权限框。
  const permBlocked: LocateResult | null = await LocationService.ensurePermission(
    ctx, false, LocationPermLevel.PRECISE)
  if (!isCurrent()) {
    return
  }
  if (permBlocked !== null) {
    // 权限被拒不启动导航：否则界面显示"导航已开始"，后续定位却持续失败
    host.showToast(permBlocked.message, true)
    return
  }

  host.editingEnd = ''
  host.editingText = ''
  host.navStopFlag = false
  host.navTickBusy = false
  host.navTickOwner = 0
  host.navAnchorM = 0
  host.navDrawnM = -1
  host.navOffRouteNotified = false
  host.navArrivedNotified = false
  prepareNavTrackingState(host, route.distanceMeters, route.durationSeconds)
  // 点位表建一次：这一步是"点位 × 折线点"的全量比对，放 tick 里就是每秒一次
  host.navRouteCameras = buildRouteCameras(route, host.routeCameraPool)
  host.navNextCamera = nextCameraAhead(host.navRouteCameras, 0)
  host.routePanelVisible = false
  host.routePanelCollapsed = false
  host.showToast('导航已开始，正在沿路线跟踪进度', false)
  host.engine.clearAvoidFailureCircles()
  // 描线只建一次，后续每次 tick 只改"剩余段"的点（见 MapEngine.updateNavProgressLine）
  const drawn: boolean = await host.engine.beginNavProgressLine(route.polyline)
  if (!isCurrent() || !host.navActive) {
    log.i('nav aborted during first draw')
    return
  }
  if (!drawn) {
    host.navWarn = '导航描线绘制失败，进度数值仍会更新'
    log.w('nav progress line not drawn, keep tracking')
  } else {
    host.engine.updateNavProgressLine(route.polyline, 0)
    host.navDrawnM = 0
  }
  usageAnalytics.record(UsageAction.NAVIGATE)
  log.i('nav started: route[' + idx + '] ' + Math.round(route.distanceMeters) + 'm, '
    + route.polyline.length + ' points')
  // 连续定位订阅（NAVIGATION 场景）：导航期间系统持续上报，tick 只读最新帧。
  // 相比每秒一次的单次 getCurrentLocation，会话保持的连续定位功耗更低、
  // 弱信号下上报也更稳。订阅失败时 tick 内部退回单次定位，功能不缺失。
  if (!startNavLocationWatch()) {
    log.w('nav continuous location watch failed, fall back to per-tick single fix')
  }
  await navTickFlow(host, session)
  if (!isCurrent() || !host.navActive) {
    log.i('nav aborted before timer start')
    return
  }
  host.navTimer = setInterval((): void => {
    navTickFlow(host, session).catch((err: Object): void => {
      log.e('nav tick threw: ' + String(err))
    })
  }, NAV_TICK_MS)
}

export async function navTickFlow(host: NavFlowHost, session: number): Promise<void> {
  if (session !== host.navSessionSeq || !host.navActive || host.navStopFlag) {
    return
  }
  if (host.navTickBusy) {
    log.i('nav tick skipped: previous tick still running')
    return
  }
  host.navTickBusy = true
  host.navTickOwner = session
  try {
    await navTickBody(host, session)
  } finally {
    if (host.navTickOwner === session) {
      host.navTickOwner = 0
      host.navTickBusy = false
    }
  }
}

async function navTickBody(host: NavFlowHost, session: number): Promise<void> {
  const isCurrent = (): boolean => {
    return session === host.navSessionSeq && host.navActive && !host.navStopFlag
  }
  if (!isCurrent()) {
    return
  }
  const idx: number = host.routeSelectedIndex
  if (idx < 0 || idx >= host.routeItems.length) {
    return
  }
  const route: RoutePlanItem = host.routeItems[idx]
  const ctx: common.Context = host.getUIContext().getHostContext() as common.Context
  host.navLocating = true
  // 定位来源二选一：
  // 1) 连续定位已订阅（正常路径）：直接读最新帧。不再每秒发起一次性的
  //    getCurrentLocation——单次请求每次都是独立定位会话（功耗高于连续订阅），
  //    且 8 秒超时在弱信号下会让 tick 连续跳过、进度断续。
  //    第一帧还没来（冷启动定位需几秒）时本 tick 直接等下一帧，
  //    不重复拉起单次请求，导航开关/权限静默检查也不会每秒做三遍 IPC。
  // 2) 订阅失败（兜底路径）：保持旧的每秒单次定位。
  let loc: LocateResult | null = null
  if (navLocListener !== null) {
    if (navLocLatest === null) {
      return
    }
    loc = {
      state: LocateState.SUCCESS,
      position: {
        latitude: navLocLatest.latitude,
        longitude: navLocLatest.longitude,
        coord: CoordSystem.WGS84
      },
      message: ''
    }
  } else {
    loc = await LocationService.getCurrentLocation(
      ctx, true, LocationPermLevel.PRECISE)
  }
  if (!isCurrent()) {
    return
  }
  if (loc.state !== LocateState.SUCCESS || loc.position === undefined) {
    host.navLocating = false
    host.navWarn = '未能获取定位（' + (loc.message !== '' ? loc.message : '请检查定位权限与开关')
      + '），进度已暂停'
    return
  }
  const aligned: mapCommon.LatLng | null = await host.engine.alignPointToMap(loc.position)
  if (!isCurrent()) {
    return
  }
  host.navLocating = false
  if (aligned === null) {
    host.navWarn = '定位坐标无法对齐到底图坐标系，进度已暂停'
    return
  }
  host.navWarn = ''
  const progress: NavProgress | null = NavService.progress(
    aligned, route.polyline, route.durationSeconds, host.navAnchorM)
  if (progress === null) {
    return
  }
  host.navAnchorM = progress.traveledM
  host.navTraveledM = progress.traveledM
  host.navRemainM = progress.remainM
  host.navRemainS = progress.remainSeconds
  host.navOffRoute = progress.offRoute
  host.navNextCamera = nextCameraAhead(host.navRouteCameras, progress.traveledM)
  if (host.navDrawnM < 0 || Math.abs(progress.traveledM - host.navDrawnM) >= NAV_REDRAW_STEP_M
    || progress.arrived) {
    host.navDrawnM = progress.traveledM
    host.engine.updateNavProgressLine(route.polyline, progress.traveledM)
  }
  if (progress.offRoute && !host.navOffRouteNotified) {
    host.navOffRouteNotified = true
    host.showToast('已偏离规划路线，本应用不会自动重算', true)
  } else if (!progress.offRoute) {
    host.navOffRouteNotified = false
  }
  if (progress.arrived && !host.navArrivedNotified) {
    host.navArrivedNotified = true
    host.navArrived = true
    host.showToast('已到达目的地附近', false)
    log.i('nav arrived, traveled=' + Math.round(progress.traveledM) + 'm')
  }
}

/**
 * 建立"路线上点位"表：每个点位在路线上的弧长一次算定，按弧长升序。
 *
 * 【为什么必须一次算定】见 NavRouteCamera 的注释：每 tick 重新投影会让
 * 已驶过的点位被夹到下一段起点，得到假的"还有几米"，于是它和真正的前方点位
 * 轮流胜出，面板上的名字一秒一变。算定之后"前方距离"只是减法，单调递减。
 */
export function buildRouteCameras(route: RoutePlanItem,
  routeCameraPool: Array<CameraCandidate>): Array<NavRouteCamera> {
  const out: Array<NavRouteCamera> = []
  if (routeCameraPool.length === 0 || route.polyline.length < 2) {
    return out
  }
  const matched: Array<MatchedCamera> = RouteService.matchCamerasOnRoute(
    route.polyline, routeCameraPool, ROUTE_CAMERA_THRESHOLD_M, route.roadSegments)
  for (let i = 0; i < matched.length; i++) {
    // 停拍点位不该出现在"下一拍摄点"里
    const status: CameraPointStatus | undefined = matched[i].data.pointStatus
    if (status !== undefined && status === CameraPointStatus.INACTIVE) {
      continue
    }
    // 全量投影（不从"已行驶弧长"起算），拿到点位在路线上的真实位置
    const proj: RouteProjection | null = NavService.project(matched[i].alignedPosition, route.polyline)
    if (proj === null) {
      continue
    }
    out.push({ cam: matched[i], arclenM: proj.arclenM })
  }
  out.sort((a: NavRouteCamera, b: NavRouteCamera): number => a.arclenM - b.arclenM)
  return out
}

/**
 * 取"前方最近的拍摄点"：点位表按弧长升序，第一条未被驶过的就是它。
 *
 * 已驶过的点位靠"弧长差 < -NAV_CAM_PASSED_M"永久排除——
 * 因为弧长是固定的、已行驶里程是单调不减的，这个判断只会从 false 变 true 一次，
 * 不可能反复横跳。这就是"下一拍摄点一直在切换"的根治点。
 */
export function nextCameraAhead(cameras: Array<NavRouteCamera>,
  traveledM: number): MatchedCamera | null {
  for (let i = 0; i < cameras.length; i++) {
    if (cameras[i].arclenM - traveledM < -NAV_CAM_PASSED_M) {
      continue
    }
    return cameras[i].cam
  }
  return null
}
