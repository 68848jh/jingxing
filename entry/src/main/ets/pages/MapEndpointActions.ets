import { common } from '@kit.AbilityKit'
import { UIContext } from '@kit.ArkUI'
import { mapCommon } from '@kit.MapKit'
import { CoordSystem, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { placeSearchService, PlaceHit, PlaceSearchResult } from '../services/PlaceSearchService'
import { SearchHistoryItem, searchHistoryService } from '../services/SearchHistoryService'
import { makeLogger } from '../utils/AppLog'
import { RoutePanelState } from './MapRouteState'
import { SearchUiState } from './MapSearchState'

const log = makeLogger('MapEndpointActions')

/** 起终点就地编辑：状态在 RoutePanelState + SearchUiState，另需刷新历史与触发重规划 */
export interface EndpointActionHost extends RoutePanelState, SearchUiState {
  endpointSeq: number
  currentCenter: GeoPoint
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
  // 起点标签是"当前位置"这类描述而不是地名，直接带进输入框会让用户以为要删
  if (which === 'origin' && (host.routeOriginLabel === '当前位置'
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
  if (host.routeTarget === null) {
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
  // 检索期间用户可能已关掉面板或换了终点：此时这次结果已经过期，不能拿它去覆盖现状
  if (!host.routePanelVisible || host.routeTarget === null) {
    return
  }
  const point: mapCommon.LatLng = { latitude: hit.latitude, longitude: hit.longitude }
  clearEndpointEditor(host)
  // 起终点写进搜索历史：这两处是用户真正想导航去的地方，比纯搜索更值得复用
  searchHistoryService.record(kw).then((): void => {
    host.refreshSearchHistory()
  }).catch((err: Object): void => {
    log.e('record endpoint history failed: ' + String(err))
  })

  if (which === 'origin') {
    // 先记下起点再取终点：planRouteForSelected 内部会改 routeTarget，
    // 取值必须发生在调用之前，否则拿到的是被覆盖后的新终点。
    const target: MapMarkerData = host.routeTarget
    host.routeOriginOverride = point
    host.routeOriginLabel = hit.name
    host.planRouteForSelected(target, true)
      .catch((err: Object): void => {
        log.e('replan by origin failed: ' + String(err))
      })
    return
  }
  // 改终点：把点位换成一个虚拟标记，复用原有规划入口（终点对齐/信息卡都走同一条路）。
  // id 必须每次唯一（不能用地点名拼），否则连续两次设成同名地点会撞同一个 id。
  host.endpointSeq++
  const newTarget: MapMarkerData = {
    id: 'route-dest-' + host.endpointSeq,
    title: hit.name,
    subtitle: '路线终点 · ' + (hit.address !== '' ? hit.address : '地点检索结果'),
    position: { latitude: hit.latitude, longitude: hit.longitude, coord: CoordSystem.GCJ02 },
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.VERIFIED,
    description: hit.address !== '' ? hit.address : 'Map Kit 地点检索结果',
    sourceLabel: 'Map Kit 地点检索',
    updatedAt: Date.now()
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
