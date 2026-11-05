import { UIContext } from '@kit.ArkUI'
import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { MapCommand, MapCommandType, MapEngine, MapReadyState } from '../map/MapEngine'
import { GeoPoint, MapMarkerProvider } from '../models/MapDataSource'
import { cameraJsonService } from '../services/CameraJsonService'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('MapLifecycle')
const RELOAD_GAP_MS: number = 150

export interface MapLifecycleHost {
  engine: MapEngine
  markerProvider: MapMarkerProvider
  mapAlive: boolean
  mapReady: MapReadyState
  mapFailDetail: string
  commandSeq: number
  showToast(message: string, isError?: boolean): void
  getUIContext(): UIContext
}

export function prepareMapLifecycle(page: MapLifecycleHost, appContext: common.Context): void {
  page.engine.setContext(appContext)
  page.engine.setMarkerProvider(page.markerProvider)
  page.engine.setMarkersEnabled(true)
  page.engine.setTrafficEnabled(true)

  cameraJsonService.setContext(appContext)
  cameraJsonService.load()
    .then((ok: boolean): void => {
      if (ok) {
        page.engine.refreshMarkers()
      } else {
        log.e('cameras.json 未加载，仅使用内置数据集')
      }
    })
    .catch((err: BusinessError): void => {
      log.e('cameras.json load unexpected: ' + String(err.message))
    })

  page.engine.armWatchdog()
}

export function teardownMapLifecycle(page: MapLifecycleHost): void {
  page.engine.dispose()
}

export function sendMapCommand(page: MapLifecycleHost, type: MapCommandType, target?: GeoPoint, zoom?: number): void {
  if (!page.engine.isReady()) {
    page.showToast('地图尚未就绪', true)
    return
  }
  page.commandSeq += 1
  const cmd: MapCommand = { type: type, seq: page.commandSeq, target: target, zoom: zoom }
  if (!page.engine.exec(cmd)) {
    page.showToast('地图指令未能执行，请重试', true)
  }
}

export function reloadMapLifecycle(page: MapLifecycleHost): void {
  if (!page.mapAlive) {
    return
  }
  page.mapReady = MapReadyState.INITIALIZING
  page.mapFailDetail = ''
  page.mapAlive = false
  page.engine.resetForReload()
  setTimeout(() => {
    page.mapAlive = true
    page.engine.armWatchdog()
    log.i('map reloaded')
  }, RELOAD_GAP_MS)
}
