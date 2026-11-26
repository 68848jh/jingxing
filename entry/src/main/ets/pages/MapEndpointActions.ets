import { common } from '@kit.AbilityKit'
import { UIContext } from '@kit.ArkUI'
import { mapCommon } from '@kit.MapKit'
import { CoordSystem, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { placeSearchService, PlaceHit, PlaceSearchResult } from '../services/PlaceSearchService'
import { SearchHistoryItem, searchHistoryService } from '../services/SearchHistoryService'
import {
  AVOID_MIN_END_DIST_M,
  AVOID_MIN_WAYPOINT_GAP_M,
  AVOID_POINT_LIMIT,
  AVOID_WAYPOINT_LIMIT
} from '../services/RouteService'
import { distanceBetweenM } from '../services/RouteGeometry'
import { makeLogger } from '../utils/AppLog'
import { ORIGIN_FOLLOW_LABEL, RoutePanelState, toFixedPointName } from './MapRouteState'
import { SearchUiState } from './MapSearchState'
import { MapEngine } from '../map/MapEngine'

const log = makeLogger('MapEndpointActions')

/** 起终点就地编辑：状态在 RoutePanelState + SearchUiState，另需刷新历史与触发重规划 */
export interface EndpointActionHost extends RoutePanelState, SearchUiState {
  endpointSeq: number
  currentCenter: GeoPoint
  engine: MapEngine
  /** 最近一次定位（WGS84）。起终点调换时用它当新终点，见 swapRouteEndpoints */
  lastKnownPosition: GeoPoint | null
  /** 下一次规划收尾时把相机移到起点（用户刚改过起点时置位，见 MapPage.focusOriginIfPending） */
  originFocusPending: boolean
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
  refreshSearchHistory(): void
  planRouteForSelected(targetOverride?: MapMarkerData, keepOrigin?: boolean): Promise<void>
}

/**
 * 起终点就地编辑。
 *
 * 设计取舍：只改一端就重规划一次，不做"两端都填完再规划"。
 * 理由是这个面板本质是查询结果页——用户改起点是想看"从这里走会不会被拍"，
 * 立刻重规划能马上看到红圈变化；攒着改完再点确定反而多一步。
 *
 * 坐标口径：地点检索返回的就是底图坐标系（GCJ02），直接拿来当起终点，
 * 不再走 alignPointToMap（那是数据集的 WGS84 点位才需要的）。
 */
export function beginEndpointEdit(host: EndpointActionHost, which: string): void {
  let text: string = which === 'origin' ? host.routeOriginLabel : host.routeDestinationName
  // 起点跟随定位时输入框留空。
  // 【判据只认 routeOriginOverride，不认标签文案】标签现在是「我的位置 · 育知路 30号院」，
  // 那是给人看的显示名（角色 + 地址），不是用户要输入的检索词，带进输入框反而要先删掉
  // 才能改。之前这里还额外比对过「当前位置」文案，现在有统一判据了，去掉冗余分支。
  if (which === 'origin' && (host.routeOriginOverride === null
    || host.routeOriginLabel.indexOf('未能获取定位') >= 0)) {
    text = ''
  }
  host.editingEnd = which
  host.editingText = text
  host.editSuggestions = searchHistoryService.suggest(text)
    .map((item: SearchHistoryItem): string => item.text)
}

export function changeEndpointText(host: EndpointActionHost, text: string): void {
  host.editingText = text
  host.editSuggestions = searchHistoryService.suggest(text)
    .map((item: SearchHistoryItem): string => item.text)
}

export function cancelEndpointEdit(host: EndpointActionHost): void {
  clearEndpointEditor(host)
}

/** 「使用我的位置」：清掉手改起点，退回定位默认值 */
export function useMyLocationAsOrigin(host: EndpointActionHost): void {
  host.routeOriginOverride = null
  host.routeOriginLabel = ''
  clearEndpointEditor(host)
  // 等待确认态不立刻重算：用户可能还想再改终点，"开始规划"按钮按下时才统一发起。
  if (host.routeAwaitingConfirm) {
    return
  }
  if (host.routeTarget !== null) {
    host.planRouteForSelected(host.routeTarget, true)
      .catch((err: Object): void => {
        log.e('replan by use-my-location failed: ' + String(err))
      })
  }
}

/**
 * 确认某一端的新值并重规划。
 * 解析失败（地点检索没命中 / 服务不可用）时保留编辑态，让用户直接改，
 * 不静默退出编辑——那样用户会以为改成功了。
 */
export async function confirmEndpoint(host: EndpointActionHost, which: string, text: string): Promise<void> {
  const kw: string = text.trim()
  if (kw === '') {
    if (which === 'origin') {
      useMyLocationAsOrigin(host)
    } else {
      host.showToast('终点不能为空', true)
    }
    return
  }
  // 终点没设时只允许改起点：先定起点、再定终点是自然的操作顺序，
  // 命中这里不能静默 return（输入框不关、无提示，用户只会觉得"点了没反应"）。
  if (host.routeTarget === null && which !== 'origin') {
    host.showToast('请先在地图上选择终点，再修改终点名称', true)
    return
  }
  // 这里不能拿 routeLoading 当锁：规划请求一发起就是 true，而规避重规划要跑好几秒，
  // 用户改完起点想马上再改终点时会被静默吞掉。真正要防的是"两端同时提交"，
  // 用 editingEnd 已清空来判定即可（提交瞬间就清了）。
  const ctx: common.Context = host.getUIContext().getHostContext() as common.Context
  const bias: mapCommon.LatLng = {
    latitude: host.currentCenter.latitude,
    longitude: host.currentCenter.longitude
  }
  let hit: PlaceHit | null = null
  try {
    const outcome: PlaceSearchResult = await placeSearchService.searchPlace(ctx, kw, bias)
    if (!outcome.serviceOk) {
      host.showToast(outcome.message, true)
      return
    }
    hit = outcome.place
  } catch (err) {
    log.e('confirm endpoint search failed: ' + String(err))
    host.showToast('地点检索失败，请重试', true)
    return
  }
  if (hit === null) {
    host.showToast('未找到"' + kw + '"，换个说法试试', true)
    return
  }
  // 检索期间用户可能已关掉面板：此时这次结果已经过期，不能拿它去覆盖现状。
  // 终点是否为空不再作为过期条件——改起点时终点本来就可能还没设（见下方分支），
  // 旧写法把它一并判成过期，表现就是"起点改了没反应"。
  if (!host.routePanelVisible) {
    return
  }
  const point: mapCommon.LatLng = { latitude: hit.latitude, longitude: hit.longitude }
  clearEndpointEditor(host)
  // 起终点写进搜索历史：这两处是用户真正想导航去的地方，比纯搜索更值得复用
  searchHistoryService.record(kw).then((ok: boolean): void => {
    if (ok) {
      host.refreshSearchHistory()
    } else {
      host.showToast('搜索历史保存失败', true)
    }
  }).catch((err: Object): void => {
    log.e('record endpoint history failed: ' + String(err))
    host.showToast('搜索历史保存失败', true)
  })

  if (which === 'origin') {
    // 先记下起点再取终点：planRouteForSelected 内部会改 routeTarget，
    // 取值必须发生在调用之前，否则拿到的是被覆盖后的新终点。
    const target: MapMarkerData | null = host.routeTarget
    host.routeOriginOverride = point
    // Map Kit 对无路名地物会返回空串 name，会让面板起点行兜底显示回「我的位置」，
    // 用户以为没改成。空串时用用户输入的关键词兜底，至少保证面板文案与输入一致。
    host.routeOriginLabel = hit.name !== '' ? hit.name : kw
    log.i('confirmEndpoint origin: hit.name="' + hit.name + '", kw="' + kw
      + '", label="' + host.routeOriginLabel + '"')
    // 还没有终点：起点先落库，等用户在地图上点选终点时一并生效
    if (target === null) {
      host.showToast('起点已设为「' + host.routeOriginLabel + '」，请在地图上选择终点', false)
      return
    }
    // 让规划收尾时把相机带到新起点（必须在 planRouteForSelected 之前置位）
    host.originFocusPending = true
    // 等待确认态：只更新起点，"开始规划"按钮按下时才真正算
    if (host.routeAwaitingConfirm) {
      return
    }
    host.planRouteForSelected(target, true)
      .catch((err: Object): void => {
        log.e('replan by origin failed: ' + String(err))
      })
    return
  }
  // 改终点：把点位换成一个虚拟标记，复用原有规划入口（终点对齐/信息卡都走同一条路）。
  // id 必须每次唯一（不能用地点名拼），否则连续两次设成同名地点会撞同一个 id。
  // 名称与起点同理：Map Kit 对无路名地物返回空串 name，直接透传会让终点行
  // 兜底显示回"未设置"，用户以为没改成功——空串用关键词兜底。
  const destName: string = hit.name !== '' ? hit.name : kw
  host.endpointSeq++
  const newTarget: MapMarkerData = {
    id: 'route-dest-' + host.endpointSeq,
    title: destName,
    subtitle: '路线终点 · ' + (hit.address !== '' ? hit.address : '地点检索结果'),
    position: { latitude: hit.latitude, longitude: hit.longitude, coord: CoordSystem.GCJ02 },
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.VERIFIED,
    description: hit.address !== '' ? hit.address : 'Map Kit 地点检索结果',
    sourceLabel: 'Map Kit 地点检索',
    updatedAt: Date.now()
  }
  // 等待确认态：更新 routeTarget 与面板显示，不立刻算
  if (host.routeAwaitingConfirm) {
    host.routeTarget = newTarget
    host.routeDestinationName = destName
    return
  }
  host.planRouteForSelected(newTarget, true)
    .catch((err: Object): void => {
      log.e('replan by destination failed: ' + String(err))
    })
}

function clearEndpointEditor(host: EndpointActionHost): void {
  host.editingEnd = ''
  host.editingText = ''
  host.editSuggestions = []
}

/**
 * 手动添加途经点（路线模式下长按地图触发）。
 *
 * 坐标口径：长按回调给的已是底图坐标系（Map Kit 事件回调 GCJ02），
 * 与地点检索结果同理，不再走 alignPointToMap。
 *
 * 预检口径与自动规避布点共用同一组常量（navi 的真实约束）：
 *   - 总数 ≤ AVOID_WAYPOINT_LIMIT（navi 上限 5 个）；
 *   - 途经点间距 ≥ AVOID_MIN_WAYPOINT_GAP_M（navi 报"途经点过近"的量级）；
 *   - 距终点/手改起点 ≥ AVOID_MIN_END_DIST_M（navi 报"起终点过近"的量级）。
 * 预检不通过就如实提示并拒绝添加——加进去再让 navi 整单失败，
 * 用户会以为"长按功能是坏的"。
 *
 * 添加成功后：等待确认态只更新列表（"开始规划"按下才生效）；
 * 已有结果则立即按 keepOrigin=true 重算（途经点参与 navi 规划）。
 */
export function addRouteViaWaypoint(host: EndpointActionHost, point: GeoPoint): void {
  if (host.routeViaWaypoints.length >= AVOID_WAYPOINT_LIMIT) {
    host.showToast('最多添加 ' + AVOID_WAYPOINT_LIMIT + ' 个途经点，请先删除部分途经点', true)
    return
  }
  const candidate: mapCommon.LatLng = { latitude: point.latitude, longitude: point.longitude }
  for (let i = 0; i < host.routeViaWaypoints.length; i++) {
    if (distanceBetweenM(candidate, host.routeViaWaypoints[i]) < AVOID_MIN_WAYPOINT_GAP_M) {
      host.showToast('与已有途经点距离不足 ' + AVOID_MIN_WAYPOINT_GAP_M + ' 米，换个位置长按', true)
      return
    }
  }
  // 距终点预检：终点是 GCJ02（检索/长按/POI）才能直接量距；
  // WGS84 数据集终点量距会带几百米偏差，判了也不准，交给 navi 如实报错。
  if (host.routeTarget !== null && host.routeTarget.position.coord === CoordSystem.GCJ02) {
    const dest: mapCommon.LatLng = {
      latitude: host.routeTarget.position.latitude,
      longitude: host.routeTarget.position.longitude
    }
    if (distanceBetweenM(candidate, dest) < AVOID_MIN_END_DIST_M) {
      host.showToast('离终点不足 ' + AVOID_MIN_END_DIST_M + ' 米，无法作为途经点', true)
      return
    }
  }
  // 距起点预检：只有手改起点（已对齐、GCJ02）才量得出；
  // "当前位置"起点要等规划时才知道，量不了就不硬判，navi 报错会如实透出。
  if (host.routeOriginOverride !== null
    && distanceBetweenM(candidate, host.routeOriginOverride) < AVOID_MIN_END_DIST_M) {
    host.showToast('离起点不足 ' + AVOID_MIN_END_DIST_M + ' 米，无法作为途经点', true)
    return
  }
  // 换新数组而不是 push：@State 数组靠引用变化触发面板刷新更稳
  host.routeViaWaypoints = host.routeViaWaypoints.concat([candidate])
  // 同步到地图：绿色"途"字圆点，与面板列表一一对应
  host.engine.syncViaWaypointMarkers(host.routeViaWaypoints).catch((err: Object): void => {
    log.e('sync via waypoint markers failed: ' + String(err))
  })
  const order: number = host.routeViaWaypoints.length
  if (host.routeAwaitingConfirm) {
    host.showToast('已添加途经点 ' + order + '/' + AVOID_WAYPOINT_LIMIT
      + '，点击"开始规划"生效', false)
    return
  }
  // 【不自动重算】一次规划几秒到几十秒（长路线 avoid 阶段实测 48s），
  // 加一个点就整算一遍，连加三个要等三遍。改成标记过期 + 由底部「重新规划」统一触发。
  host.routeStale = true
  host.showToast('已添加途经点 ' + order + '/' + AVOID_WAYPOINT_LIMIT
    + '，待重新规划', false)
}

/**
 * 删除第 index 个手动途经点。
 * 等待确认态只更新列表展示；已有结果则标记过期，由底部「重新规划」统一触发。
 */
export function removeRouteViaWaypoint(host: EndpointActionHost, index: number): void {
  if (index < 0 || index >= host.routeViaWaypoints.length) {
    return
  }
  const next: Array<mapCommon.LatLng> = []
  for (let i = 0; i < host.routeViaWaypoints.length; i++) {
    if (i !== index) {
      next.push(host.routeViaWaypoints[i])
    }
  }
  host.routeViaWaypoints = next
  // 同步到地图：移除对应 marker，剩余重编号
  host.engine.syncViaWaypointMarkers(host.routeViaWaypoints).catch((err: Object): void => {
    log.e('sync via waypoint markers failed: ' + String(err))
  })
  if (host.routeAwaitingConfirm) {
    return
  }
  // 与添加同理：不自动重算，只标记过期
  host.routeStale = true
  host.showToast('已移除途经点，待重新规划', false)
}

/**
 * 路线模式长按选点卡「设为起点」：把长按位置直接定为起点。
 *
 * 坐标口径：长按回调给的已是底图坐标系（GCJ02），routeOriginOverride
 * 期望的也是对齐后的底图坐标，直接写入，不再对齐。
 *
 * 预检口径与 addRouteViaWaypoint 共用（navi 的真实约束）：
 * 距终点/途经点不足 AVOID_MIN_END_DIST_M 会被 navi 整单拒绝（起终点过近），
 * 与其加进去再让 navi 报错，不如提前如实提示。
 */
export function setRouteOriginAt(host: EndpointActionHost, point: GeoPoint, label: string): void {
  const candidate: mapCommon.LatLng = { latitude: point.latitude, longitude: point.longitude }
  if (host.routeTarget !== null && host.routeTarget.position.coord === CoordSystem.GCJ02) {
    const dest: mapCommon.LatLng = {
      latitude: host.routeTarget.position.latitude,
      longitude: host.routeTarget.position.longitude
    }
    if (distanceBetweenM(candidate, dest) < AVOID_MIN_END_DIST_M) {
      host.showToast('离终点不足 ' + AVOID_MIN_END_DIST_M + ' 米，无法作为起点', true)
      return
    }
  }
  for (let i = 0; i < host.routeViaWaypoints.length; i++) {
    if (distanceBetweenM(candidate, host.routeViaWaypoints[i]) < AVOID_MIN_END_DIST_M) {
      host.showToast('离途经点不足 ' + AVOID_MIN_END_DIST_M + ' 米，无法作为起点', true)
      return
    }
  }
  // 先记下终点再写起点：planRouteForSelected 内部会改 routeTarget，
  // 取值必须发生在调用之前（与 confirmEndpoint 同一教训）。
  const target: MapMarkerData | null = host.routeTarget
  host.routeOriginOverride = candidate
  // 地址是选点卡异步反查回来的，可能还没到或反查不到：空串用「地图选点」兜底，
  // 面板起点行至少有个与人话的占位，而不是空白。
  host.routeOriginLabel = label !== '' ? label : '地图选点'
  if (host.routeAwaitingConfirm) {
    return
  }
  if (target !== null) {
    host.planRouteForSelected(target, true)
      .catch((err: Object): void => {
        log.e('replan by map-picked origin failed: ' + String(err))
      })
  }
}

/**
 * 路线模式长按选点卡「设为终点」：把长按位置包装成虚拟终点标记，
 * 复用原有规划入口（终点对齐/信息卡/开始导航都走同一条路，与 confirmEndpoint 同构）。
 * id 必须每次唯一（endpointSeq 递增），连续两次长不能撞同一个 id。
 */
export function setRouteDestinationAt(host: EndpointActionHost, point: GeoPoint, label: string): void {
  const candidate: mapCommon.LatLng = { latitude: point.latitude, longitude: point.longitude }
  if (host.routeOriginOverride !== null
    && distanceBetweenM(candidate, host.routeOriginOverride) < AVOID_MIN_END_DIST_M) {
    host.showToast('离起点不足 ' + AVOID_MIN_END_DIST_M + ' 米，无法作为终点', true)
    return
  }
  for (let i = 0; i < host.routeViaWaypoints.length; i++) {
    if (distanceBetweenM(candidate, host.routeViaWaypoints[i]) < AVOID_MIN_END_DIST_M) {
      host.showToast('离途经点不足 ' + AVOID_MIN_END_DIST_M + ' 米，无法作为终点', true)
      return
    }
  }
  host.endpointSeq++
  const name: string = label !== '' ? label : '地图选点'
  const newTarget: MapMarkerData = {
    id: 'route-dest-' + host.endpointSeq,
    title: name,
    subtitle: '路线终点 · 地图长按选点',
    position: { latitude: point.latitude, longitude: point.longitude, coord: CoordSystem.GCJ02 },
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '路线模式下长按地图设置的终点',
    sourceLabel: '地图长按选点',
    updatedAt: Date.now()
  }
  // 等待确认态：只更新 routeTarget 与面板显示，"开始规划"按下才真正算
  if (host.routeAwaitingConfirm) {
    host.routeTarget = newTarget
    host.routeDestinationName = name
    return
  }
  host.planRouteForSelected(newTarget, true)
    .catch((err: Object): void => {
      log.e('replan by map-picked destination failed: ' + String(err))
    })
}

/**
 * 起终点调换：位置与名称一起互换。
 *
 * 【为什么允许"当前位置"变成终点】最典型的一次调换就是"从目的地回家"——
 * 此刻起点就是当前位置。新终点取 lastKnownPosition（WGS84，规划时会再对齐），
 * 不需要用户先手动指定一个起点再调换。
 *
 * 【新起点必须先对齐成 GCJ02】routeOriginOverride 的契约是"已对齐的底图坐标"
 * （见 setRouteOriginAt 注释），而终点可能是 WGS84 数据集点位。漏了这一步
 * 路线会整体偏几百米，而且不报错——只有把线画出来才看得出。
 *
 * 【不自动重算】与途经点/避让点同口径：置 routeStale，底部换成「重新规划」。
 * 调换等于换整条线，一次算路可能几十秒，什么时候算交给用户点。
 */
export function swapRouteEndpoints(host: EndpointActionHost): Promise<void> {
  return swapRouteEndpointsAsync(host).catch((err: Object): void => {
    log.e('swap endpoints failed: ' + String(err))
  })
}

async function swapRouteEndpointsAsync(host: EndpointActionHost): Promise<void> {
  const target: MapMarkerData | null = host.routeTarget
  if (target === null) {
    host.showToast('请先设置终点', true)
    return
  }
  // 新起点 = 旧终点
  const newOrigin: mapCommon.LatLng | null = await host.engine.alignPointToMap(target.position)
  if (newOrigin === null) {
    host.showToast('终点坐标无法对齐，暂不能调换', true)
    return
  }
  // 新终点 = 旧起点：手改起点已是 GCJ02 可直接用；"当前位置"才需要拿缓存定位
  let newDestPos: GeoPoint | null = null
  if (host.routeOriginOverride !== null) {
    newDestPos = {
      latitude: host.routeOriginOverride.latitude,
      longitude: host.routeOriginOverride.longitude,
      coord: CoordSystem.GCJ02
    }
  } else if (host.lastKnownPosition !== null) {
    newDestPos = host.lastKnownPosition
  }
  if (newDestPos === null) {
    host.showToast('未获取到当前位置，暂不能调换', true)
    return
  }
  // 名称在写回之前取，否则 routeOriginLabel 已被覆盖。
  // 旧起点原本跟随定位时名字是「我的位置 · 育知路 30号院」，剥成「育知路 30号院」——
  // 调换后它是固定终点，不该再带"跟着我走"的语义（见 toFixedPointName）。
  const oldDestName: string = host.routeDestinationName !== '' ? host.routeDestinationName : '终点'
  const oldOriginName: string = host.routeOriginLabel !== ''
    ? toFixedPointName(host.routeOriginLabel) : ORIGIN_FOLLOW_LABEL

  host.endpointSeq++
  host.routeOriginOverride = { latitude: newOrigin.latitude, longitude: newOrigin.longitude }
  host.routeOriginLabel = oldDestName
  host.routeTarget = {
    id: 'route-dest-' + host.endpointSeq,
    title: oldOriginName,
    subtitle: '路线终点 · 起终点调换',
    position: newDestPos,
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '起终点调换后设置的终点',
    sourceLabel: '起终点调换',
    updatedAt: Date.now()
  }
  host.routeDestinationName = oldOriginName

  // 等待确认态只换字段：用户还没点「开始规划」，谈不上"待重新规划"
  if (host.routeAwaitingConfirm) {
    return
  }
  host.routeStale = true
  host.showToast('已调换起终点，待重新规划', false)
}

/**
 * 路线模式长按选点卡「设为避让点」。
 *
 * 语义：路线不要从这里经过。避让点不占 navi 途经点名额、不传给 navi 算路——
 * 它只在规划时并入摄像头比对池副本（见 planRouteForSelected），
 * 与在拍点位按同一判据（150 米口径）参与规避：路线经过避让点 150 米内
 * 规避算法就会尝试绕开，绕不开则如实报失败并画红圈。
 *
 * 预检：上限 AVOID_POINT_LIMIT；与已有避让点间距 ≥ AVOID_MIN_WAYPOINT_GAP_M
 * （叠在一起的两个避让点对规避毫无增益，只会白占列表）。
 */
export function addRouteAvoidPoint(host: EndpointActionHost, point: GeoPoint): void {
  if (host.routeAvoidPoints.length >= AVOID_POINT_LIMIT) {
    host.showToast('最多添加 ' + AVOID_POINT_LIMIT + ' 个避让点，请先删除部分避让点', true)
    return
  }
  const candidate: mapCommon.LatLng = { latitude: point.latitude, longitude: point.longitude }
  for (let i = 0; i < host.routeAvoidPoints.length; i++) {
    if (distanceBetweenM(candidate, host.routeAvoidPoints[i]) < AVOID_MIN_WAYPOINT_GAP_M) {
      host.showToast('与已有避让点距离不足 ' + AVOID_MIN_WAYPOINT_GAP_M + ' 米，换个位置试试', true)
      return
    }
  }
  // 换新数组而不是 push：@State 数组靠引用变化触发面板刷新更稳
  host.routeAvoidPoints = host.routeAvoidPoints.concat([candidate])
  // 同步到地图：琥珀色「避」字圆点，与面板列表一一对应
  host.engine.syncAvoidPointMarkers(host.routeAvoidPoints).catch((err: Object): void => {
    log.e('sync avoid point markers failed: ' + String(err))
  })
  const order: number = host.routeAvoidPoints.length
  if (host.routeAwaitingConfirm) {
    host.showToast('已添加避让点 ' + order + '/' + AVOID_POINT_LIMIT
      + '，点击"开始规划"生效', false)
    return
  }
  // 与途经点同口径：不自动重算，标记过期由「重新规划」统一触发
  host.routeStale = true
  host.showToast('已添加避让点 ' + order + '/' + AVOID_POINT_LIMIT
    + '，待重新规划', false)
}

/**
 * 删除第 index 个避让点。
 * 等待确认态只更新列表展示；已有结果则标记过期，由底部「重新规划」统一触发。
 */
export function removeRouteAvoidPoint(host: EndpointActionHost, index: number): void {
  if (index < 0 || index >= host.routeAvoidPoints.length) {
    return
  }
  const next: Array<mapCommon.LatLng> = []
  for (let i = 0; i < host.routeAvoidPoints.length; i++) {
    if (i !== index) {
      next.push(host.routeAvoidPoints[i])
    }
  }
  host.routeAvoidPoints = next
  host.engine.syncAvoidPointMarkers(host.routeAvoidPoints).catch((err: Object): void => {
    log.e('sync avoid point markers failed: ' + String(err))
  })
  if (host.routeAwaitingConfirm) {
    return
  }
  host.routeStale = true
  host.showToast('已移除避让点，待重新规划', false)
}
