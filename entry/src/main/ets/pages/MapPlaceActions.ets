import { UIContext } from '@kit.ArkUI'
import { MapEngine } from '../map/MapEngine'
import { common } from '@kit.AbilityKit'
import { mapCommon } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { FavoriteType, buildFavoriteId } from '../models/FavoriteModel'
import { CoordSystem, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { LandmarkEntry } from '../models/ViolationSmsParser'
import { favoriteService } from '../services/FavoriteService'
import { LOGIN_TIP_FAVORITE, requireLoginForFavorite } from '../services/HuaweiAccountService'
import { placeSearchService, PlaceHit, PlaceSearchResult, PoiDetailName, ReverseAddressInfo } from '../services/PlaceSearchService'
import { haversineMeters } from '../components/MarkerInfoCard'
import { makeLogger } from '../utils/AppLog'
import { resetPlaceInfoState, MarkerSelectionState } from './MapSelectionState'

const log = makeLogger('MapPlaceActions')

export interface MapPlaceActionHost extends MarkerSelectionState {
  getUIContext(): UIContext
  currentCenter: GeoPoint
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly?: boolean): void
  lastKnownPosition: GeoPoint | null
  showToast(message: string, isError: boolean): void
  engine: MapEngine
  /** 地点检索命中后收起搜索框 + 历史面板，把屏幕还给信息卡 */
  collapseSearch(): void
}

export function placeDisplayTitle(marker: MapMarkerData): string {
  const raw: string = marker.title
  if (raw === '') {
    return '地图地点'
  }
  return /^[A-Za-z][A-Za-z0-9_]*$/.test(raw) ? '地图地点' : raw
}

export function resetPlaceInfo(page: MapPlaceActionHost): void {
  resetPlaceInfoState(page)
}

export function upgradePoiTitle(page: MapPlaceActionHost, markerId: string, poiId: string, shortName: string): void {
  const context: common.Context = page.getUIContext().getHostContext() as common.Context
  placeSearchService.poiDetailName(context, poiId)
    .then((detail: PoiDetailName): void => {
      const marker: MapMarkerData | null = page.selectedMarker
      if (!detail.ok || detail.name === '' || detail.name === shortName) {
        return
      }
      if (marker === null || marker.id !== markerId) {
        return
      }
      page.selectedMarker = {
        id: marker.id,
        title: detail.name,
        subtitle: marker.subtitle,
        position: marker.position,
        kind: marker.kind,
        verifyStatus: marker.verifyStatus,
        description: marker.description,
        sourceLabel: marker.sourceLabel,
        updatedAt: marker.updatedAt
      }
    })
    .catch((err: BusinessError): void => {
      log.e('poi detail name unexpected: ' + String(err))
    })
}

export function fillPlaceInfo(page: MapPlaceActionHost, markerId: string, point: GeoPoint, title: string): void {
  const here: GeoPoint | null = page.lastKnownPosition
  if (here !== null) {
    page.selectedMarkerDistanceM = haversineMeters(
      here.latitude, here.longitude, point.latitude, point.longitude)
  }
  page.selectedMarkerFavorited = favoriteService.isFavorite(FavoriteType.PLACE, markerId)

  const context: common.Context = page.getUIContext().getHostContext() as common.Context
  placeSearchService.reverseAddressInfo(context, point.latitude, point.longitude, title)
    .then((info: ReverseAddressInfo): void => {
      if (page.selectedMarker !== null && page.selectedMarker.id === markerId) {
        page.selectedMarkerAddress = info.description
        page.selectedMarkerRegion = info.region
        page.selectedMarkerStreet = info.street
        page.selectedMarkerRoad = info.road
      }
    })
    .catch((err: BusinessError): void => {
      log.e('reverseAddressInfo unexpected: ' + String(err))
    })
}

export async function togglePlaceFavorite(page: MapPlaceActionHost): Promise<void> {
  const marker: MapMarkerData | null = page.selectedMarker
  if (marker === null) {
    return
  }
  const type: FavoriteType = FavoriteType.PLACE
  if (page.selectedMarkerFavorited) {
    const ok: boolean = await favoriteService.remove(buildFavoriteId(type, marker.id))
    if (ok) {
      page.selectedMarkerFavorited = false
      page.showToast('已取消收藏', false)
    } else {
      page.showToast('取消收藏失败，请稍后重试', true)
    }
    return
  }
  const title: string = placeDisplayTitle(marker)
  // 收藏与账号绑定：未登录只拦"新增"，取消收藏上面已经放行
  if (!requireLoginForFavorite(false)) {
    page.showToast(LOGIN_TIP_FAVORITE, true)
    return
  }
  const subtitle: string = page.selectedMarkerAddress !== ''
    ? page.selectedMarkerAddress
    : marker.position.latitude.toFixed(5) + ', ' + marker.position.longitude.toFixed(5)
  // 把 marker.position 一并写入：收藏页要靠它提供"跳回地图定位 / 路线 / 导航"入口。
  // 不带位置的收藏项只能看名字，无法定位，价值大打折扣。
  const ok: boolean = await favoriteService.add(type, marker.id, title, subtitle, marker.position)
  if (ok) {
    page.selectedMarkerFavorited = true
    page.showToast('已收藏「' + title + '」', false)
  } else {
    page.showToast('收藏失败，请稍后重试', true)
  }
}

export async function searchPlaceFallback(page: MapPlaceActionHost, kw: string): Promise<void> {
  const context: common.Context = page.getUIContext().getHostContext() as common.Context
  const bias: mapCommon.LatLng = {
    latitude: page.currentCenter.latitude,
    longitude: page.currentCenter.longitude
  }
  const outcome: PlaceSearchResult = await placeSearchService.searchPlace(context, kw, bias)
  if (!outcome.serviceOk) {
    page.showToast(outcome.message, true)
    return
  }
  const hit: PlaceHit | null = outcome.place
  if (hit === null) {
    page.showToast('未找到"' + kw + '"相关的点位、地标或地点', true)
    return
  }
  const result: MapMarkerData = buildPlaceSearchResult(hit)
  page.selectMarker(result, true)
  // 命中地点 = 搜索完成：收起搜索框与历史面板，信息卡取而代之占据屏幕
  page.collapseSearch()
  page.showToast('已定位地点：' + hit.name, false)
  focusSearchResult(page, { latitude: hit.latitude, longitude: hit.longitude, coord: CoordSystem.GCJ02 }, 14)
}

export function buildPlaceSearchResult(hit: PlaceHit): MapMarkerData {
  return {
    id: 'poi-' + hit.name,
    title: hit.name,
    subtitle: '地点检索 · ' + (hit.address !== '' ? hit.address : '搜索结果'),
    position: { latitude: hit.latitude, longitude: hit.longitude, coord: CoordSystem.GCJ02 },
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.VERIFIED,
    description: hit.address !== '' ? hit.address : 'Map Kit 地点检索结果',
    sourceLabel: 'Map Kit 地点检索',
    updatedAt: 0
  }
}

export function buildLandmarkSearchResult(lm: LandmarkEntry): MapMarkerData {
  return {
    id: 'search-' + lm.name,
    title: lm.name,
    subtitle: '搜索结果 · ' + lm.district + (lm.withinSixRing ? ' · 六环内' : ' · 六环外'),
    position: { latitude: lm.latitude, longitude: lm.longitude, coord: CoordSystem.GCJ02 },
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.PENDING,
    description: '内置地标库整理位置（近似坐标），非精确定位' +
      (lm.captureDirection !== undefined && lm.captureDirection !== ''
        ? '；抓拍方向：' + lm.captureDirection : ''),
    sourceLabel: '内置地标库',
    updatedAt: Date.now()
  }
}

export function focusSearchResult(page: MapPlaceActionHost, point: GeoPoint, zoom: number): void {
  page.engine.showSearchHighlight(point).catch((err: BusinessError): void => {
    log.e('showSearchHighlight unexpected: ' + String(err))
  })
  page.engine.moveCameraTo(point, zoom).catch((err: BusinessError): void => {
    log.e('search moveCameraTo unexpected: ' + String(err))
  })
}
