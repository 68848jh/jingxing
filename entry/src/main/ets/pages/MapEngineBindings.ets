import { MapEngine, MapPoiHit, MapReadyState, MapViewState } from '../map/MapEngine'
import { CoordSystem, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { makeLogger } from '../utils/AppLog'
import { dismissSelectedMarkerState, MarkerSelectionState } from './MapSelectionState'

const log = makeLogger('MapEngineBindings')

export interface MapPageBindingHost extends MarkerSelectionState {
  engine: MapEngine
  mapReady: MapReadyState
  mapFailDetail: string
  currentZoom: number
  currentCenter: GeoPoint
  markerCount: number
  routePanelVisible: boolean
  showToast(message: string, isError?: boolean): void
  autoLocate(): Promise<void>
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly?: boolean): void
  resetPlaceInfo(): void
  fillPlaceInfo(markerId: string, point: GeoPoint, name: string): void
  upgradePoiTitle(markerId: string, poiId: string, defaultName: string): void
  closeRouteMode(): void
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
      page.autoLocate().catch((err: Object): void => {
        log.e('autoLocate threw: ' + String(err))
      })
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
    const data: MapMarkerData = {
      id: 'map-long-press',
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
    page.selectMarker(data, true, true)
    page.fillPlaceInfo('map-long-press', point, '')
  }

  page.engine.onMapClick = (point: GeoPoint): void => {
    if (page.selectedMarker !== null) {
      dismissSelectedMarkerState(page)
    }
  }

  page.engine.onMarkerCountChange = (count: number): void => {
    page.markerCount = count
  }
}
