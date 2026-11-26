import { common } from '@kit.AbilityKit'
import { UIContext } from '@kit.ArkUI'
import { image } from '@kit.ImageKit'
import { MapMarkerData } from '../models/MapDataSource'
import { cameraShotService } from '../services/CameraShotService'
import { makeLogger } from '../utils/AppLog'
import {
  MarkerSelectionState,
  replaceShotPreview,
  setMarkerHasShot
} from './MapSelectionState'

const log = makeLogger('MapShotActions')

/** 摄像头实景图：缩略图（信息卡用）+ 全屏查看层 */
export interface ShotViewerState extends MarkerSelectionState {
}

export interface ShotActionHost extends ShotViewerState {
  pageDisposed: boolean
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
}

function releasePixelQuietly(pixel: image.PixelMap | undefined, tag: string): void {
  if (pixel === undefined) {
    return
  }
  try {
    pixel.release()
  } catch (err) {
    log.e('release ' + tag + ' pixel failed: ' + String(err))
  }
}

/**
 * 查询某摄像头点位有没有实景图（卡片据此决定显不显示「实景图」按钮）。
 *
 * 【为什么只查存在性、不解码】卡片里已经没有缩略图了，只需要一个 true/false。
 * 为了判空去解码一张 480px 的图（约 700KB）是纯浪费。真正的解码留给
 * 用户点开全屏时才做（见 openShotViewer）。
 *
 * 【请求序号 + 点位 id 双重校验】连续切换点位时，旧请求可能晚于新请求完成。
 * 每次加载递增 shotLoadSeq，回来时序号/点位有一个对不上就丢弃结果。
 *
 * 【为什么 key 和 markerId 分开传】图片按稳定键 pointKey（坐标）存取，
 * 但"这个结果属于哪张卡片"要按 markerId 判断——用户切到另一个点位时，
 * id 变了才说明卡片真的换了。
 */
export function loadCameraShot(host: ShotActionHost, pointKey: string, markerId: string): void {
  if (host.pageDisposed) {
    return
  }
  if (pointKey === '') {
    // 没有稳定键（底图 POI、长按选点）：不可能有图，直接置否，不发请求
    setMarkerHasShot(host, false)
    return
  }
  const reqSeq: number = ++host.shotLoadSeq
  cameraShotService.ensureShot(pointKey)
    .then((has: boolean): void => {
      if (host.pageDisposed || reqSeq !== host.shotLoadSeq || host.selectedMarker === null
        || host.selectedMarker.id !== markerId) {
        // 用户已切走或已有更新的请求：结果作废
        return
      }
      setMarkerHasShot(host, has)
    })
    .catch((err: Object): void => {
      log.e('load camera shot threw: ' + String(err))
    })
}

/**
 * 打开全屏实景图。
 *
 * 先置可见再解码：全屏层立刻出现（带"加载中"占位），解码几十毫秒后才出图，
 * 比"等图好了再弹层"感觉更快，也不会让用户以为点击没生效。
 *
 * 连续打开时旧请求的迟到结果不得写入新会话：序号校验失败立即释放。
 */
export function openShotViewer(host: ShotActionHost): void {
  const marker: MapMarkerData | null = host.selectedMarker
  if (host.pageDisposed || marker === null) {
    return
  }
  const pointKey: string = marker.pointKey !== undefined ? marker.pointKey : ''
  if (pointKey === '') {
    // 没有稳定键就没有图可看，也不该打开一个永远空白的全屏层
    host.showToast('该点位暂无实景图', false)
    return
  }
  host.shotViewerTitle = marker.title
  host.shotViewerMarkerId = marker.id
  host.shotViewerEmpty = false
  replaceShotPreview(host, undefined)
  host.shotViewerVisible = true
  const id: string = marker.id
  const reqSeq: number = ++host.shotViewerLoadSeq
  cameraShotService.loadPreview(pointKey)
    .then((pixel: image.PixelMap | undefined): void => {
      if (host.pageDisposed || reqSeq !== host.shotViewerLoadSeq || !host.shotViewerVisible
        || host.shotViewerMarkerId !== id || host.selectedMarker === null
        || host.selectedMarker.id !== id) {
        // 用户已关掉或又开了一张：这份图没人用了，立即释放
        releasePixelQuietly(pixel, 'stale preview')
        return
      }
      if (pixel === undefined) {
        // 下载/解码都没拿到图：明确告诉用户"这个点位没有实景图"，
        // 不能让界面停在"正在加载…"上一直转
        host.shotViewerEmpty = true
        return
      }
      replaceShotPreview(host, pixel)
    })
    .catch((err: Object): void => {
      log.e('open shot viewer threw: ' + String(err))
    })
}

/** 关闭全屏实景图，顺手释放 PixelMap（大图不释放会一直占着内存） */
export function closeShotViewer(host: ShotActionHost): void {
  host.shotViewerVisible = false
  host.shotViewerMarkerId = ''
  host.shotViewerEmpty = false
  // 使进行中的预览加载作废，回来时走 stale 分支释放
  host.shotViewerLoadSeq = host.shotViewerLoadSeq + 1
  replaceShotPreview(host, undefined)
}
