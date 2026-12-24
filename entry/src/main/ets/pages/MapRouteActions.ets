import { MapEngine } from '../map/MapEngine'
import { display, UIContext } from '@kit.ArkUI'
import { mapCommon } from '@kit.MapKit'
import { ROUTE_PANEL_MAX_HEIGHT_RATIO } from '../components/RoutePanel'
import { CameraPointStatus, CoordSystem, GeoPoint, MapMarkerData, MapMarkerProvider, MarkerFetchResult, MarkerKind, isRegionHint } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { AvoidFailedCluster, AvoidPlanOutcome, CameraCandidate, MatchedCamera, RouteCameraSummary, RoutePlanItem, RouteService } from '../services/RouteService'
import { RouteModeSpec } from '../services/RoutePlanModeService'
import { cameraJsonService } from '../services/CameraJsonService'
import { permitStatusService, isPeakHoursNow } from '../services/PermitStatusService'
import { makeLogger } from '../utils/AppLog'
import { yieldToUiIfDue } from '../utils/CoopYield'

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
  routeAvoidPoints: Array<mapCommon.LatLng>
  routeFailedClusters: Array<AvoidFailedCluster>
  routeCameras: Array<MatchedCamera>
  routeMessage: string
  routeResultText: string
  routeResultOk: boolean
  /**
   * 手改过的起点（底图坐标系）；null 表示起点是"当前位置"。
   * 画线时用它决定要不要给起点放图钉——当前位置已有蓝色定位点，不必重复标记。
   */
  routeOriginOverride: mapCommon.LatLng | null
  /** 规划代际号：每次规划、方案切换、关闭路线或销毁都会递增 */
  routePlanSeq: number
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
}

export async function buildRouteCameraPool(host: RouteActionHost): Promise<Array<CameraCandidate>> {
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
        // 按用户持证状态过滤：办了六环外证时，六环外的执法点位不会再拍他，
        // 把它们剔出比对池——既不误报"途经拍摄点"，也让规避算法把算力
        // 集中在真会拍他的六环内点位上。
        // 这是整个比对/规避链路的唯一入口，改这一处即可覆盖全部下游。
        if (permitStatusService.countsPoint(m)) {
          cameras.push(m)
        }
      }
    }
  }
  const positions: GeoPoint[] = cameras.map((c: MapMarkerData): GeoPoint => c.position)
  const aligned: Array<mapCommon.LatLng | null> = await host.engine.alignPointsToMap(positions)
  const pool: Array<CameraCandidate> = []
  for (let i = 0; i < cameras.length; i++) {
    pool.push({ data: cameras[i], aligned: aligned[i] })
  }
  log.i('route camera pool: ' + pool.length + ' cameras (permit=' + permitStatusService.current()
    + ', peak=' + (isPeakHoursNow() ? 'yes' : 'no') + '), aligned='
    + pool.filter((c: CameraCandidate): boolean => c.aligned !== null).length)
  return pool
}

/**
 * 把手动避让点包装成比对池伪候选。
 *
 * 避让点要混进规避管线（与在拍点位同判据：150 米口径 + 方向相关 + 净空），
 * 最省事且口径完全一致的做法是伪装成"永远在拍、双向"的点位候选：
 *   - pointStatus=ACTIVE：evaluateAvoidMetrics 只跳过 INACTIVE；
 *   - captureDirection 不设：isDirectionRelevant 对缺失拍向保守返回相关（双向语义），
 *     避让点本就不管路线从哪个方向靠近，只看距离；
 *   - aligned 直接给底图坐标：长按回调已是 GCJ02，无需对齐。
 *
 * 【只在"比对池副本"里用】伪候选绝不能进 routeCameraPool 本体——
 * 面板"途经拍摄点"列表/徽标、实景图入口、摄像头筛选都认真实摄像头，
 * 避让点冒充摄像头展示会让人以为那里真有执法设备。
 */
export function buildAvoidPointCandidates(points: Array<mapCommon.LatLng>): Array<CameraCandidate> {
  const pool: Array<CameraCandidate> = []
  for (let i = 0; i < points.length; i++) {
    const p: mapCommon.LatLng = points[i]
    const data: MapMarkerData = {
      id: 'route-avoid-' + (i + 1),
      title: '避让点 ' + (i + 1),
      subtitle: '',
      position: { latitude: p.latitude, longitude: p.longitude, coord: CoordSystem.GCJ02 },
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.VERIFIED,
      description: '用户设置的避让点：规划路线时避免经过该位置附近',
      sourceLabel: '手动添加',
      updatedAt: 0,
      pointStatus: CameraPointStatus.ACTIVE
    }
    pool.push({ data: data, aligned: { latitude: p.latitude, longitude: p.longitude } })
  }
  return pool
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

export async function applyRouteSelection(host: RouteActionHost, fit: boolean,
  planSeq: number, summary?: RouteCameraSummary): Promise<void> {
  // 画线、红圈和视野适配共用同一个规划代际，所有入口都必须传序号。
  const stale = (): boolean => {
    return host.routePlanSeq !== planSeq
  }
  const items: Array<RoutePlanItem> = host.routeItems
  if (items.length === 0 || stale()) {
    return
  }
  const idx: number = host.routeSelectedIndex
  if (idx < 0 || idx >= items.length) {
    return
  }
  const selectedSummary: RouteCameraSummary = summary === undefined
    ? RouteService.summarizeRoute(items[idx], host.routeCameraPool) : summary
  updateRouteCameraSummary(host, selectedSummary)
  const primary: Array<mapCommon.LatLng> = items[idx].polyline
  const alts: Array<Array<mapCommon.LatLng>> = []
  for (let i = 0; i < items.length; i++) {
    if (i !== idx) {
      alts.push(items[i].polyline)
    }
  }
  const drawn: boolean = await host.engine.showRouteLines(primary, alts,
    host.routeOriginOverride !== null)
  if (stale()) {
    return
  }
  if (!drawn) {
    host.routeMessage = '路线绘制失败，请关闭后重试'
    return
  }
  // 原生绘制后让出一帧；恢复时再次检查代际，旧任务不得继续画圈或调整视野。
  await yieldToUiIfDue('draw-match')
  if (stale()) {
    return
  }
  // 结构化留痕：路线"看着不对"时，先看候选数、命中数、距离对不对。
  // 只记计数与距离，不记地址与坐标——日志不能变成行程记录。
  const plan: RoutePlanItem = items[idx]
  log.evt('route_applied', 'alts=' + String(items.length - 1)
    + ' pts=' + String(primary.length)
    + ' cams=' + String(host.routeCameras.length)
    + ' failedClusters=' + String(host.routeFailedClusters.length)
    + ' distKm=' + (plan.distanceMeters / 1000).toFixed(1)
    + ' durMin=' + String(Math.round(plan.durationSeconds / 60)))
  if (host.routeFailedClusters.length > 0) {
    await host.engine.showAvoidFailureCircles(host.routeFailedClusters)
  } else {
    host.engine.clearAvoidFailureCircles()
  }
  if (stale()) {
    return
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

/** 同步发布卡片、清单和结论；不再在原生绘制完成后以另一套口径覆盖清单。 */
export function updateRouteCameraSummary(host: RouteActionHost, summary: RouteCameraSummary,
  refreshResult: boolean = false): void {
  const route: RoutePlanItem = host.routeItems[host.routeSelectedIndex]
  const known: boolean = host.routeCameraPool.some((c: CameraCandidate): boolean => c.aligned !== null)
    && route.polyline.length >= 2
    && route.polyline.every((p: mapCommon.LatLng): boolean =>
      Number.isFinite(p.latitude) && Number.isFinite(p.longitude))
  const count: number = known ? summary.count : -1
  route.cameraCount = count
  route.remainingActiveCameras = count
  host.routeItems = host.routeItems.slice()
  host.routeCameras = known ? summary.matchedCameras : []
  if (refreshResult || (host.routeResultOk && count !== 0)) {
    const avoidSummary: RouteCameraSummary | null = host.routeAvoidPoints.length === 0 ? null
      : RouteService.summarizeRoute(route, buildAvoidPointCandidates(host.routeAvoidPoints))
    const avoidCount: number = avoidSummary === null ? 0 : avoidSummary.count
    host.routeResultOk = count === 0 && avoidCount === 0 && !route.avoidFailed
      && route.deliveryVerified !== false
    host.routeResultText = describeSelectedRouteByCount(route, count)
    if (avoidCount > 0) {
      host.routeResultText = (count === 0 ? '当前路线无在拍点位' : host.routeResultText)
        + '；仍有 ' + avoidCount + ' 处避让点未避开'
    }
    host.routeFailedClusters = RouteService.failedClustersFromHits(summary.hits.concat(
      avoidSummary === null ? [] : avoidSummary.hits))
  }
}

/** 基准候选的预计算结果：排序只读它，不在比较器里现算 */
interface BaseScore {
  route: RoutePlanItem
  remaining: number
}

/**
 * 挑基准方案：已有零命中时优先送验，否则第 0 条排第一，其余按"剩余在拍点位数 → 时长"排序。
 *
 * 【为什么要把计数提到排序外面】比较器里现算 countRemainingActiveOnRoute，
 * 一次排序是 O(n log n) 次"整条折线 × 池子"的全量比对（3 条备选就要跑十几次，
 * 几十到几百毫秒的同步块）。每条只算一次再排，结果完全一致（计数是确定值），
 * 计算量从十几次降到 3 次，中间还能让帧。
 *
 * 【为什么要能复用已有计数】页面在第 5 步已经为每条方案算过一次命中点位，
 * 池子没变时（没有避让点）那些结果就是这里要的值——再扫一遍纯属重复。
 * 38km 路线 × 6300 点位一遍约 500ms，两次基准就是 1 秒主线程时间。
 */
export async function pickAvoidBases(routeItems: Array<RoutePlanItem>,
  routeCameraPool: Array<CameraCandidate>,
  cached?: Map<RoutePlanItem, RouteCameraSummary>): Promise<Array<RoutePlanItem>> {
  if (routeItems.length === 0) {
    return []
  }
  // 变体可能排在前三条之外。已有无命中方案时先验收，不能让精简预算把它跳过。
  // 输入含手动避让点时 cached 为空，此时不能把普通点位计数当作完整结论。
  const bases: Array<RoutePlanItem> = [routeItems[0]]
  if (cached !== undefined && cached.get(routeItems[0])?.count !== 0) {
    let clean: RoutePlanItem | undefined = undefined
    for (let i = 1; i < routeItems.length; i++) {
      const item = routeItems[i]
      if (cached.get(item)?.count === 0 && (clean === undefined || item.durationSeconds < clean.durationSeconds)) {
        clean = item
      }
    }
    if (clean !== undefined) {
      bases.unshift(clean)
    }
  }
  const rest: Array<RoutePlanItem> = []
  for (let i = 1; i < routeItems.length && i < AVOID_MAX_BASES; i++) {
    if (bases.indexOf(routeItems[i]) < 0) {
      rest.push(routeItems[i])
    }
  }
  const scored: Array<BaseScore> = []
  for (let i = 0; i < rest.length; i++) {
    const known: RouteCameraSummary | undefined = cached === undefined ? undefined : cached.get(rest[i])
    if (known !== undefined) {
      scored.push({ route: rest[i], remaining: known.count })
      continue
    }
    await yieldToUiIfDue('pick-bases')
    scored.push({
      route: rest[i],
      remaining: RouteService.countRemainingActiveOnRoute(rest[i].polyline, routeCameraPool,
        rest[i].roadSegments)
    })
  }
  scored.sort((x: BaseScore, y: BaseScore): number => {
    if (x.remaining !== y.remaining) {
      return x.remaining - y.remaining
    }
    return x.route.durationSeconds - y.route.durationSeconds
  })
  const ordered: Array<RoutePlanItem> = []
  for (let i = 0; i < scored.length; i++) {
    ordered.push(scored[i].route)
  }
  return bases.concat(ordered).slice(0, AVOID_MAX_BASES)
}

// 【"离点位最近 N 米"已从成功结论中移除】
// 那是给调优看的数据，不是给开车人看的判断：用户只关心拍不拍，62 米还是 140 米
// 不影响决策，却挤占结论的可读性，并与下方清单行的绿字结论同屏重复。
// describeClearance 随之删除（已无调用者）；历史记录里早先存下的 summary
// 仍按原文展示，不需要重新生成。
export function describeAvoidSuccess(spec: RouteModeSpec, outcome: AvoidPlanOutcome): string {
  if (outcome.waypoints.length === 0 && outcome.baseActiveCount === 0) {
    return '规划成功（' + spec.label + '）：这条路线本来就不经过在拍点位，无需绕行'
  }
  if (outcome.farDetour === true) {
    return '规划成功（' + spec.label + '）：已避开全程在拍点位，多绕约 '
      + Math.round((outcome.extraRatio === undefined ? 0 : outcome.extraRatio) * 100) + '%'
  }
  return '规划成功（' + spec.label + '）：已生成规避路线，全程不经过在拍点位'
}

export function describeSelectedRoute(routeItems: Array<RoutePlanItem>, index: number, routeCameraPool: Array<CameraCandidate>): string {
  if (index < 0 || index >= routeItems.length) {
    return ''
  }
  const route: RoutePlanItem = routeItems[index]
  const active: number = RouteService.countRemainingActiveOnRoute(route.polyline, routeCameraPool,
    route.roadSegments)
  return describeSelectedRouteByCount(route, active)
}

/**
 * 同上，但直接吃已经算好的"剩余在拍点位数"。
 *
 * 【为什么要有这个重载】点击切换方案时，页面已经为这条路线跑过一次 summarizeRoute
 * （命中点位就在手上），再为了生成一句文案全量扫一遍，等于把点击响应时间翻倍。
 * 点击响应时延是上架自检的性能项，这条同步块直接算在"抬手→首帧"里。
 */
export function describeSelectedRouteByCount(route: RoutePlanItem, active: number): string {
  if (active < 0) {
    return '当前路线的拍摄点位尚未完成核对，请重新规划'
  }
  if (active === 0 && (route.avoidFailed || route.deliveryVerified === false)) {
    return '当前路线无在拍点位，但尚未通过交付验证，请重新规划'
  }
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
