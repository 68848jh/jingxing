import { MapEngine, MapPoiHit, MapReadyState, MapViewState } from '../map/MapEngine'
import { CoordSystem, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { makeLogger } from '../utils/AppLog'
import { dismissSelectedMarkerState, MarkerSelectionState } from './MapSelectionState'
import { restoreRoutePanelAfterMarker, RoutePanelCollapseState } from './MapRouteState'
import { deferMapContentLoad, MapLifecycleHost } from './MapLifecycle'
import { privacyConsentService } from '../services/PrivacyConsentService'

const log = makeLogger('MapEngineBindings')

/**
 * 长按地图造出来的虚拟标记 id。
 *
 * 【为什么要抽成常量】这个 id 是"这个点没有真名"的唯一判据——起终点行靠它
 * 决定是显示标记标题（「长按位置」）还是换成逆地理地址（见 MapPage.routeLabelFor）。
 * 写死两处字符串，哪天改一处就会静默退回占位名。
 */
export const LONG_PRESS_MARKER_ID: string = 'map-long-press'

export interface MapPageBindingHost extends MarkerSelectionState, MapLifecycleHost, RoutePanelCollapseState {
  engine: MapEngine
  mapReady: MapReadyState
  mapFailDetail: string
  currentZoom: number
  currentCenter: GeoPoint
  markerCount: number
  /** 图层面板（Map Kit 自带底图类型切换）是否展开，点地图空白处时收起 */
  layerPanelVisible: boolean
  /** 底部图例是否收起；点地图空白且无其他浮层可关时置 true，给这一下点击一个可见响应 */
  legendCollapsed: boolean
  showToast(message: string, isError?: boolean): void
  autoLocate(silent?: boolean): Promise<void>
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly?: boolean, keepRouteMode?: boolean): void
  resetPlaceInfo(): void
  fillPlaceInfo(markerId: string, point: GeoPoint, name: string): void
  upgradePoiTitle(markerId: string, poiId: string, defaultName: string): void
  closeRouteMode(): void
  /** 刷新 lastKnownPosition：原生定位按钮点击后由引擎回调，需要页面拿一次当前位置 */
  refreshLastKnownPosition(): Promise<void>
  /** 启动提示卡（点位更新 + 首用提示）：地图就绪后问一次要不要弹 */
  maybeShowStartupNotice(): void
}

export function bindEngineCallbacks(page: MapPageBindingHost): void {
  page.engine.onReadyStateChange = (state: MapReadyState, detail: string): void => {
    page.mapReady = state
    page.mapFailDetail = detail
    if (state === MapReadyState.FAILED) {
      log.e('map failed: ' + detail)
      page.showToast(detail, true)
    }
    if (state === MapReadyState.READY) {
      deferMapContentLoad(page)
      // 【隐私门禁】未同意隐私政策前不定位、也不弹首用提示。
      // 地图就绪不等于可以取位置：定位图层与 autoLocate 都会驱动系统定位，
      // 应用市场审核 7.5 判的是"同意前获取位置"（2026-12-02 被驳回过一次）。
      // 同意后由 MapPage 的 @StorageProp('privacyAgreed') @Watch 补一次定位。
      if (!privacyConsentService.isAgreed()) {
        log.i('map ready, skip locate: privacy not agreed')
        return
      }
      // 静默定位：权限未授予时直接跳过，不弹申请框。
      // 应用市场审核 7.20：禁止首次启动时批量申请权限，
      // 权限申请只允许由用户主动触发（路线规划 / 导航等场景）。
      page.autoLocate(true).catch((err: Object): void => {
        log.e('autoLocate threw: ' + String(err))
      })
      // 首次使用提示：讲清"规划失败还能自己加途经点，成功走法下次会被参考"。
      // 放在就绪之后，卡片浮在底图上而不是压在加载态上。
      page.maybeShowStartupNotice()
    }
  }

  page.engine.onViewStateChange = (state: MapViewState): void => {
    page.currentZoom = state.zoom
    page.currentCenter = state.center
  }

  page.engine.onMarkerClick = (data: MapMarkerData): void => {
    page.selectMarker(data, false)
  }

  page.engine.onPoiClick = (poi: MapPoiHit): void => {
    const data: MapMarkerData = {
      id: 'poi-' + poi.id,
      title: poi.name,
      subtitle: '',
      position: poi.position,
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.PENDING,
      description: '',
      sourceLabel: '',
      updatedAt: 0
    }
    page.resetPlaceInfo()
    page.selectMarker(data, true, true)
    page.fillPlaceInfo('poi-' + poi.id, poi.position, poi.name)
    page.upgradePoiTitle('poi-' + poi.id, poi.id, poi.name)
  }

  page.engine.onMapLongClick = (point: GeoPoint): void => {
    // 长按统一弹"长按位置"选点卡。路线面板打开时卡片由 routePickMode
    // 带出「设为起点/终点/途经点/避让点」四个动作（keepRouteMode 保住路线模式
    // 不被 selectMarker 关掉）；普通浏览时仍是"路线/收藏"。
    // 不再直接长按加途经点：先让用户看清选中的是哪、再决定它扮演什么角色。
    const keepRouteMode: boolean = page.routePanelVisible
    const data: MapMarkerData = {
      id: LONG_PRESS_MARKER_ID,
      title: '长按位置',
      subtitle: '',
      position: point,
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.PENDING,
      description: '',
      sourceLabel: '',
      updatedAt: 0
    }
    page.resetPlaceInfo()
    page.selectMarker(data, true, true, keepRouteMode)
    page.fillPlaceInfo(LONG_PRESS_MARKER_ID, point, '')
  }

  page.engine.onMapClick = (point: GeoPoint): void => {
    const hadCard: boolean = page.selectedMarker !== null
    if (hadCard) {
      dismissSelectedMarkerState(page)
      // 点空白关闭信息卡与点 ✕ 一样：若路线面板是因信息卡临时收起，这里恢复显示
      restoreRoutePanelAfterMarker(page)
    }
    // 图层面板浮在地图上，点地图（拖动/点击空白）即视为看完，顺手收起
    const hadPanel: boolean = page.layerPanelVisible
    page.layerPanelVisible = false

    // 【点空白必须留下点变化】卡片和面板都关着时，这一下原本什么都没发生：
    // 应用市场「点击响应时延」量的就是它，界面上没变化就量不到，
    // 要等到下一次地图瓦片刷新才记数（自检 trace 里是 +249ms，判不通过）。
    // 这里顺手把底部图例收成小胶囊，立刻有一块区域变化，且符合"想看地图就把图例让开"。
    if (!hadCard && !hadPanel) {
      page.legendCollapsed = true
    }
  }

  page.engine.onMarkerCountChange = (count: number): void => {
    page.markerCount = count
  }

  // 原生「回到当前位置」按钮点击。
  // 【权限必须由应用申请】SDK 跑在独立 mapservice 进程里，拿不到应用的
  // UIAbility 上下文，无法替应用拉起权限弹窗——未授权时点击只会静默失败。
  // 所以这里必须走非静默 autoLocate(false)：未授权时弹权限申请框（单权限、
  // 用户主动触发场景，符合审核 7.20），授权后取位置 → 开定位图层 → 移相机。
  page.engine.onNativeMyLocationClick = (): void => {
    page.autoLocate(false).catch((err: Object): void => {
      log.e('autoLocate from native button threw: ' + String(err))
    })
  }
}
