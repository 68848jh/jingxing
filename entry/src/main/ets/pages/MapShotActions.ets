import { common } from '@kit.AbilityKit'
import { UIContext } from '@kit.ArkUI'
import { image } from '@kit.ImageKit'
import { MapMarkerData } from '../models/MapDataSource'
import { cameraShotService } from '../services/CameraShotService'
import { makeLogger } from '../utils/AppLog'
import { MarkerSelectionState } from './MapSelectionState'

const log = makeLogger('MapShotActions')

/** 摄像头实景图：缩略图（信息卡用）+ 全屏查看层 */
export interface ShotViewerState extends MarkerSelectionState {
  selectedMarkerShotVersion: number
  shotViewerVisible: boolean
  shotViewerPixel: image.PixelMap | undefined
  shotViewerTitle: string
}

export interface ShotActionHost extends ShotViewerState {
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
}

/**
 * 加载某摄像头点位的实景缩略图。
 * 加载完成时用户可能已经切到别的点位，所以回来要校验 id 仍然是当前选中的那个。
 */
export function loadCameraShot(host: ShotActionHost, markerId: string): void {
  cameraShotService.loadThumbnail(markerId)
    .then((pixel: image.PixelMap | undefined): void => {
      if (host.selectedMarker !== null && host.selectedMarker.id === markerId) {
        host.selectedMarkerShotPixel = pixel
        host.selectedMarkerShotVersion = host.selectedMarkerShotVersion + 1
      } else if (pixel !== undefined) {
        // 用户已切走：这份 PixelMap 没人用了，立即释放，避免连续点多个点位攒内存
        pixel.release()
      }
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
 */
export function openShotViewer(host: ShotActionHost): void {
  const marker: MapMarkerData | null = host.selectedMarker
  if (marker === null) {
    return
  }
  host.shotViewerTitle = marker.title
  host.shotViewerPixel = undefined
  host.shotViewerVisible = true
  const id: string = marker.id
  cameraShotService.loadPreview(id)
    .then((pixel: image.PixelMap | undefined): void => {
      if (!host.shotViewerVisible) {
        // 用户已关掉：这份图没人用了，立即释放
        if (pixel !== undefined) {
          pixel.release()
        }
        return
      }
      host.shotViewerPixel = pixel
    })
    .catch((err: Object): void => {
      log.e('open shot viewer threw: ' + String(err))
    })
}

/** 关闭全屏实景图，顺手释放 PixelMap（大图不释放会一直占着内存） */
export function closeShotViewer(host: ShotActionHost): void {
  host.shotViewerVisible = false
  const pixel: image.PixelMap | undefined = host.shotViewerPixel
  host.shotViewerPixel = undefined
  if (pixel !== undefined) {
    try {
      pixel.release()
    } catch (err) {
      log.e('release preview pixel failed: ' + String(err))
    }
  }
}

/**
 * 给当前摄像头点位上传/更新实景图。
 *
 * 流程：拉起系统相册 → 拿到临时 uri → 拷进沙箱（按点位 id 命名）→ 刷新状态。
 * 用户取消选图时 pickImage 返回空串，静默返回，不提示（取消不是错误）。
 */
export async function uploadCameraShot(host: ShotActionHost): Promise<void> {
  const marker: MapMarkerData | null = host.selectedMarker
  if (marker === null) {
    return
  }
  const srcUri: string = await cameraShotService.pickImage()
  if (srcUri === '') {
    return
  }
  const context: common.Context = host.getUIContext().getHostContext() as common.Context
  const ok: boolean = await cameraShotService.saveShot(context, marker.id, srcUri)
  if (!ok) {
    host.showToast('图片保存失败，请重试', true)
    return
  }
  // 先清掉旧图，让卡片立刻回到"无图"（否则换图时新旧图会短暂并存）
  host.selectedMarkerShotPixel = undefined
  host.selectedMarkerShotVersion = host.selectedMarkerShotVersion + 1
  // 再解码新图。文件已经换过，必须重新解，Image 拿的是 PixelMap 引用不是路径
  loadCameraShot(host, marker.id)
  host.showToast('实景图已保存', false)
}

/** 删除当前摄像头点位的实景图 */
export async function removeCameraShot(host: ShotActionHost): Promise<void> {
  const marker: MapMarkerData | null = host.selectedMarker
  if (marker === null) {
    return
  }
  const ok: boolean = await cameraShotService.removeShot(marker.id)
  if (ok) {
    host.selectedMarkerShotPixel = undefined
    host.selectedMarkerShotVersion = host.selectedMarkerShotVersion + 1
    host.showToast('实景图已删除', false)
  } else {
    host.showToast('删除失败，请重试', true)
  }
}
