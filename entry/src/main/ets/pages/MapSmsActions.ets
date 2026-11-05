import { common } from '@kit.AbilityKit'
import { UIContext } from '@kit.ArkUI'
import { mapCommon } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { MapEngine } from '../map/MapEngine'
import { CoordSystem, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import {
  LandmarkEntry,
  SmsViolationParse,
  extractDirection,
  landmarkPoint,
  parseLocationOnly,
  parseSharedPointText,
  parseViolationSms,
  resolveLandmark
} from '../models/ViolationSmsParser'
import { placeSearchService, PlaceHit, PlaceSearchResult } from '../services/PlaceSearchService'
import { makeLogger } from '../utils/AppLog'
import { SmsPanelState } from './MapSmsState'
import { buildSmsDescription } from './MapSmsText'

const log = makeLogger('MapSmsActions')

export interface SmsActionHost extends SmsPanelState {
  engine: MapEngine
  currentCenter: GeoPoint
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly?: boolean): void
}

/**
 * 解析违法告知短信、分享点位文本或裸路段文本，在地图标注违法地点：
 * 1. 先按完整短信解析（"…在<路段>，被…记录了『<违法行为>』…"）；
 * 2. 识别不出时按分享点位文本解析
 *    （如"回龙观西大街风雅园三区口 东向西---更新时间：2022/1/19 0:16:19"）；
 * 3. 再识别不出时把整段输入当作告知路段兜底（如"房山区六环路阎村桥北"）；
 * 4. 定位：内置地标库优先（直接锚定地标近似坐标），
 *    未命中时调用 Map Kit 地点检索兜底，并尽量向道路就近贴合
 *    （摄像头在道路上，路侧 POI 锚点贴合到其门前道路范围内）。
 *
 * 【能力边界】两种定位都是近似定位，不是精确定位；
 * 点位如实标记"待核实"，来源注明定位方式。
 * 地标库与地点检索均未命中时如实提示，绝不编坐标。
 */
export function submitViolationSms(host: SmsActionHost, raw: string): void {
  host.smsPanelVisible = false
  if (raw.trim().length === 0) {
    host.showToast('请先粘贴短信内容或输入路段', true)
    return
  }
  if (!host.engine.isReady()) {
    host.showToast('地图尚未就绪，暂时无法标注', true)
    return
  }

  let parse: SmsViolationParse | null = parseViolationSms(raw)
  const isFullSms: boolean = parse !== null
  if (parse === null) {
    parse = parseSharedPointText(raw)
  }
  if (parse === null) {
    parse = parseLocationOnly(raw)
    if (parse === null) {
      host.showToast('未识别出告知路段，请粘贴短信或输入如"房山区六环路阎村桥北"', true)
      return
    }
  }
  const landmark: LandmarkEntry | null = resolveLandmark(parse.locationText, parse.district)
  if (landmark !== null) {
    annotateSmsByLandmark(host, parse, landmark, isFullSms)
    return
  }
  // 内置地标库未命中：Map Kit 地点检索兜底（任意路段文本）
  annotateSmsByPlaceSearch(host, parse, isFullSms).catch((err: BusinessError): void => {
    log.e('sms place search unexpected: ' + String(err))
    host.showToast('标注失败，请重试', true)
  })
}

/** 地标库命中路径：直接锚定地标近似坐标标注（摄像头在道路上，不再人为偏移） */
function annotateSmsByLandmark(host: SmsActionHost, parse: SmsViolationParse,
  landmark: LandmarkEntry, isFullSms: boolean): void {
  const direction: string = extractDirection(parse.locationText, landmark.name)
  const point: GeoPoint = landmarkPoint(landmark, direction)
  const now: number = Date.now()
  host.smsMarkerSeq += 1
  const data: MapMarkerData = {
    id: 'sms-' + host.smsMarkerSeq,
    title: parse.locationText,
    subtitle: isFullSms
      ? ('违法记录' + (parse.timeText !== '' ? ' · ' + parse.timeText : ''))
      : '违法地点标注',
    position: point,
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.PENDING,
    description: buildSmsDescription(parse, landmark, isFullSms, now, false),
    sourceLabel: isFullSms ? '交警短信解析（近似定位）' : '路段解析（近似定位）',
    updatedAt: now
  }
  placeSmsMarker(host, data, point)
}

/** 地点检索兜底路径：按路段文本调用 Map Kit 地点检索（道路优先贴合）后标注 */
async function annotateSmsByPlaceSearch(host: SmsActionHost, parse: SmsViolationParse,
  isFullSms: boolean): Promise<void> {
  const context: common.Context = host.getUIContext().getHostContext() as common.Context
  const bias: mapCommon.LatLng = {
    latitude: host.currentCenter.latitude,
    longitude: host.currentCenter.longitude
  }
  const outcome: PlaceSearchResult =
    await placeSearchService.searchRoadOriented(context, parse.locationText, bias)
  if (!outcome.serviceOk) {
    host.showToast(outcome.message, true)
    return
  }
  const hit: PlaceHit | null = outcome.place
  if (hit === null) {
    host.showToast('已识别路段"' + parse.locationText + '"，但内置地标库与地点检索均未命中', true)
    return
  }
  const point: GeoPoint = {
    latitude: hit.latitude,
    longitude: hit.longitude,
    coord: CoordSystem.GCJ02
  }
  const now: number = Date.now()
  host.smsMarkerSeq += 1
  const data: MapMarkerData = {
    id: 'sms-' + host.smsMarkerSeq,
    title: parse.locationText,
    subtitle: isFullSms
      ? ('违法记录' + (parse.timeText !== '' ? ' · ' + parse.timeText : ''))
      : '违法地点标注',
    position: point,
    kind: MarkerKind.CUSTOM,
    verifyStatus: VerifyStatus.PENDING,
    description: buildSmsDescription(parse, null, isFullSms, now, outcome.snappedToRoad === true),
    sourceLabel: (isFullSms ? '交警短信解析' : '路段解析') + ' · 地点检索（近似定位）',
    updatedAt: now
  }
  placeSmsMarker(host, data, point)
}

/** 把短信/路段标注点上图：信息卡选中 + 相机移动，结果如实提示 */
function placeSmsMarker(host: SmsActionHost, data: MapMarkerData, point: GeoPoint): void {
  host.engine.addMarkerData(data).then((ok: boolean): void => {
    if (ok) {
      host.selectMarker(data, false)
      host.showToast('已在近似位置标注违法记录点', false)
      host.engine.moveCameraTo(point, 14).catch((err: BusinessError): void => {
        log.e('moveCameraTo unexpected: ' + String(err))
      })
    } else {
      host.showToast('标注失败，请重试', true)
    }
  }).catch((err: BusinessError): void => {
    log.e('addMarker unexpected: ' + String(err))
    host.showToast('标注失败，请重试', true)
  })
}
