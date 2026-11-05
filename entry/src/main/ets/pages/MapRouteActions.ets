import { MapEngine } from '../map/MapEngine'
import { display, UIContext } from '@kit.ArkUI'
import { mapCommon } from '@kit.MapKit'
import { ROUTE_PANEL_MAX_HEIGHT_RATIO } from '../components/RoutePanel'
import { GeoPoint, MapMarkerData, MapMarkerProvider, MarkerFetchResult, MarkerKind, isRegionHint } from '../models/MapDataSource'
import { AvoidFailedCluster, AvoidPlanOutcome, CameraCandidate, MatchedCamera, RoutePlanItem, RouteService, ROUTE_CAMERA_THRESHOLD_M } from '../services/RouteService'
import { RouteModeSpec } from '../services/RoutePlanModeService'
import { cameraJsonService } from '../services/CameraJsonService'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('MapRouteActions')
const CAMERA_LOAD_WAIT_MS: number = 3000
const CAMERA_LOAD_POLL_MS: number = 100
const AVOID_MAX_BASES: number = 3

export interface RouteActionHost {
  engine: MapEngine
  markerProvider: MapMarkerProvider
  routeItems: Array<RoutePlanItem>
  routeSelectedIndex: number
  routeCameraPool: Array<CameraCandidate>
  routeFailedClusters: Array<AvoidFailedCluster>
  routeCameras: Array<MatchedCamera>
  routeMessage: string
  routeResultText: string
  routeResultOk: boolean
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
}

export async function buildRouteCameraPool(host: RouteActionHost): Promise<void> {
  if (!cameraJsonService.isLoaded()) {
    const ok: boolean = await waitCameraData(host, CAMERA_LOAD_WAIT_MS)
    log.i('route camera pool: wait camera data done, loaded=' + ok)
  }
  const result: MarkerFetchResult = await host.markerProvider.fetchMarkers(null, 10.5)
  const cameras: MapMarkerData[] = []
  if (result.available) {
    for (let i = 0; i < result.markers.length; i++) {
      const m: MapMarkerData = result.markers[i]
      if (m.kind === MarkerKind.CAMERA && !isRegionHint(m)) {
        cameras.push(m)
      }
    }
  }
  const positions: GeoPoint[] = cameras.map((c: MapMarkerData): GeoPoint => c.position)
  const aligned: Array<mapCommon.LatLng | null> = await host.engine.alignPointsToMap(positions)
  const pool: Array<CameraCandidate> = []
  for (let i = 0; i < cameras.length; i++) {
    pool.push({ data: cameras[i], aligned: aligned[i] })
  }
  log.i('route camera pool: ' + pool.length + ' cameras, aligned='
    + pool.filter((c: CameraCandidate): boolean => c.aligned !== null).length)
  host.routeCameraPool = pool
}

async function waitCameraData(host: RouteActionHost, timeoutMs: number): Promise<boolean> {
  cameraJsonService.load().catch((err: Object): void => {
    log.e('camera data load threw: ' + String(err))
  })
  const deadline: number = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    if (cameraJsonService.isLoaded()) {
      return true
    }
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, CAMERA_LOAD_POLL_MS)
    })
  }
  return cameraJsonService.isLoaded()
}

export async function applyRouteSelection(host: RouteActionHost, fit: boolean): Promise<void> {
  const items: Array<RoutePlanItem> = host.routeItems
  if (items.length === 0) {
    return
  }
  const idx: number = host.routeSelectedIndex
  const primary: Array<mapCommon.LatLng> = items[idx].polyline
  const alts: Array<Array<mapCommon.LatLng>> = []
  for (let i = 0; i < items.length; i++) {
    if (i !== idx) {
      alts.push(items[i].polyline)
    }
  }
  const drawn: boolean = await host.engine.showRouteLines(primary, alts)
  if (!drawn) {
    host.routeMessage = '路线绘制失败，请关闭后重试'
    return
  }
  host.routeCameras = RouteService.matchCamerasOnRoute(primary, host.routeCameraPool, ROUTE_CAMERA_THRESHOLD_M)
  if (host.routeFailedClusters.length > 0) {
    await host.engine.showAvoidFailureCircles(host.routeFailedClusters)
  } else {
    host.engine.clearAvoidFailureCircles()
  }
  if (fit) {
    let bottomInsetPx: number = 0
    try {
      bottomInsetPx = Math.round(display.getDefaultDisplaySync().height * ROUTE_PANEL_MAX_HEIGHT_RATIO) + 40
    } catch (err) {
      log.e('read display for fitPolyline failed: ' + String(err))
    }
    host.engine.fitPolyline(primary, 100, bottomInsetPx)
  }
}

export function pickAvoidBases(routeItems: Array<RoutePlanItem>, routeCameraPool: Array<CameraCandidate>): Array<RoutePlanItem> {
  const bases: Array<RoutePlanItem> = [routeItems[0]]
  const rest: Array<RoutePlanItem> = []
  for (let i = 1; i < routeItems.length && i < AVOID_MAX_BASES; i++) {
    rest.push(routeItems[i])
  }
  rest.sort((x: RoutePlanItem, y: RoutePlanItem): number => {
    const ax: number = RouteService.countRemainingActiveOnRoute(x.polyline, routeCameraPool)
    const ay: number = RouteService.countRemainingActiveOnRoute(y.polyline, routeCameraPool)
    if (ax !== ay) {
      return ax - ay
    }
    return x.durationSeconds - y.durationSeconds
  })
  return bases.concat(rest)
}

export function describeClearance(clearM: number): string {
  if (!isFinite(clearM) || clearM >= Number.MAX_VALUE / 2) {
    return '沿途没有会被拍到的点位'
  }
  return '路线离点位最近 ' + Math.round(clearM) + ' 米'
}

export function describeAvoidSuccess(spec: RouteModeSpec, outcome: AvoidPlanOutcome): string {
  if (outcome.waypoints.length === 0) {
    return '规划成功（' + spec.label + '）：这条路线本来就不经过在拍点位，无需绕行，'
      + describeClearance(outcome.minClearM)
  }
  return '规划成功（' + spec.label + '）：已生成规避路线，全程不经过在拍点位，'
    + describeClearance(outcome.minClearM)
}

export function describeSelectedRoute(routeItems: Array<RoutePlanItem>, index: number, routeCameraPool: Array<CameraCandidate>): string {
  if (index < 0 || index >= routeItems.length) {
    return ''
  }
  const route: RoutePlanItem = routeItems[index]
  const active: number = RouteService.countRemainingActiveOnRoute(route.polyline, routeCameraPool)
  if (route.isAvoiding && active === 0) {
    return '已选择规避路线：全程不经过在拍点位'
  }
  if (active === 0) {
    return '已切换方案：这条路线不经过在拍点位'
  }
  if (route.isAvoiding) {
    return '已选择规避路线，但仍有 ' + active + ' 处在拍点位'
  }
  return '已切换方案：这条路线仍经过 ' + active + ' 处在拍点位'
}
