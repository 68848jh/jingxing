import { common } from '@kit.AbilityKit'
import { mapCommon } from '@kit.MapKit'
import { LocateResult, LocateState, LocationService } from '../services/LocationService'
import { NavProgress, NavService, RouteProjection } from '../services/NavService'
import { CameraPointStatus, MapMarkerData } from '../models/MapDataSource'
import { CameraCandidate, MatchedCamera, RoutePlanItem, RouteService, ROUTE_CAMERA_THRESHOLD_M } from '../services/RouteService'
import { makeLogger } from '../utils/AppLog'
import { prepareNavTrackingState } from './MapNavState'

const log = makeLogger('MapNavFlow')
const NAV_TICK_MS: number = 2000
const NAV_REDRAW_STEP_M: number = 40

export interface NavFlowHost {
  routeSelectedIndex: number
  routeItems: Array<RoutePlanItem>
  routeCameraPool: Array<CameraCandidate>
  navStopFlag: boolean
  navTimer: number
  navActive: boolean
  navAnchorM: number
  navDrawnM: number
  navOffRouteNotified: boolean
  navArrivedNotified: boolean
  navLocating: boolean
  navWarn: string
  navNextCamera: MatchedCamera | null
  navTraveledM: number
  navRemainM: number
  navRemainS: number
  navOffRoute: boolean
  navArrived: boolean
  routePanelVisible: boolean
  editingEnd: string
  editingText: string
  editSuggestions: Array<string>
  engine: any
  showToast(message: string, isError: boolean): void
  stopNav(backToRoute: boolean): void
  getUIContext(): any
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

  host.stopNav(false)
  host.editingEnd = ''
  host.editingText = ''
  host.editSuggestions = []
  host.navStopFlag = false
  host.navAnchorM = 0
  host.navDrawnM = -1
  host.navOffRouteNotified = false
  host.navArrivedNotified = false
  prepareNavTrackingState(host, route.distanceMeters, route.durationSeconds)
  host.navNextCamera = firstCameraAhead(route, 0, host.routeCameraPool)
  host.routePanelVisible = false
  host.showToast('导航已开始，正在沿路线跟踪进度', false)
  host.engine.clearAvoidFailureCircles()
  const drawn: boolean = await host.engine.showNavProgressLine(route.polyline, 0)
  if (!drawn) {
    host.navWarn = '导航描线绘制失败，进度数值仍会更新'
    log.w('nav progress line not drawn, keep tracking')
  }
  if (host.navStopFlag || !host.navActive) {
    log.i('nav aborted during first draw')
    return
  }
  log.i('nav started: route[' + idx + '] ' + Math.round(route.distanceMeters) + 'm, '
    + route.polyline.length + ' points')
  await navTickFlow(host)
  host.navTimer = setInterval((): void => {
    navTickFlow(host).catch((err: Object): void => {
      log.e('nav tick threw: ' + String(err))
    })
  }, NAV_TICK_MS)
}

export async function navTickFlow(host: NavFlowHost): Promise<void> {
  if (!host.navActive || host.navStopFlag) {
    return
  }
  const idx: number = host.routeSelectedIndex
  if (idx < 0 || idx >= host.routeItems.length) {
    return
  }
  const route: RoutePlanItem = host.routeItems[idx]
  const ctx: common.Context = host.getUIContext().getHostContext() as common.Context
  host.navLocating = true
  const loc: LocateResult = await LocationService.getCurrentLocation(ctx)
  if (!host.navActive || host.navStopFlag) {
    return
  }
  if (loc.state !== LocateState.SUCCESS || loc.position === undefined) {
    host.navLocating = false
    host.navWarn = '未能获取定位（' + (loc.message !== '' ? loc.message : '请检查定位权限与开关')
      + '），进度已暂停'
    return
  }
  const aligned: mapCommon.LatLng | null = await host.engine.alignPointToMap(loc.position)
  if (!host.navActive || host.navStopFlag) {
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
  host.navNextCamera = firstCameraAhead(route, progress.traveledM, host.routeCameraPool)
  if (host.navDrawnM < 0 || Math.abs(progress.traveledM - host.navDrawnM) >= NAV_REDRAW_STEP_M
    || progress.arrived) {
    host.navDrawnM = progress.traveledM
    host.engine.showNavProgressLine(route.polyline, progress.traveledM)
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

export function firstCameraAhead(
  route: RoutePlanItem,
  traveledM: number,
  routeCameraPool: Array<CameraCandidate>
): MatchedCamera | null {
  if (routeCameraPool.length === 0) {
    return null
  }
  let matched: Array<MatchedCamera> = RouteService.matchCamerasOnRoute(
    route.polyline, routeCameraPool, ROUTE_CAMERA_THRESHOLD_M)
  let best: MatchedCamera | null = null
  let bestAheadM: number = Number.MAX_VALUE
  for (let i = 0; i < matched.length; i++) {
    if (matched[i].data.pointStatus !== undefined
      && matched[i].data.pointStatus === CameraPointStatus.INACTIVE) {
      continue
    }
    const proj: RouteProjection | null = NavService.projectAfter(
      matched[i].alignedPosition, route.polyline, traveledM)
    if (proj === null || proj.arclenM < traveledM) {
      continue
    }
    const aheadM: number = proj.arclenM - traveledM
    if (aheadM < bestAheadM) {
      bestAheadM = aheadM
      best = matched[i]
    }
  }
  return best
}
