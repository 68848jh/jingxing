import { image } from '@kit.ImageKit'
import { MapMarkerData } from '../models/MapDataSource'

export interface MarkerInfoState {
  selectedMarkerAddress: string
  selectedMarkerRegion: string
  selectedMarkerStreet: string
  selectedMarkerRoad: string
  selectedMarkerDistanceM: number
  selectedMarkerFavorited: boolean
}

export interface MarkerSelectionState extends MarkerInfoState {
  selectedMarker: MapMarkerData | null
  selectedMarkerCompact: boolean
  selectedMarkerPlaceOnly: boolean
  /** 当前点位是否有实景图（卡片据此决定显不显示「实景图」按钮） */
  selectedMarkerHasShot: boolean
  shotLoadSeq: number
  shotViewerVisible: boolean
  shotViewerPixel: image.PixelMap | undefined
  /**
   * 全屏层是否已确认"这个点位确实没有实景图"。
   *
   * 【为什么需要这个标志】pixel 为 undefined 有两种完全不同的含义：
   * 正在下载/解码，和下载完了但服务端就没有这张图。前者该显示"正在加载"，
   * 后者该显示"暂无实景图"。只看 pixel 会把两者混为一谈，
   * 没图的点位就会永远停在"正在加载…"上。
   */
  shotViewerEmpty: boolean
  shotViewerTitle: string
  shotViewerMarkerId: string
  shotViewerLoadSeq: number
}

export function resetPlaceInfoState(state: MarkerInfoState): void {
  state.selectedMarkerAddress = ''
  state.selectedMarkerRegion = ''
  state.selectedMarkerStreet = ''
  state.selectedMarkerRoad = ''
  state.selectedMarkerDistanceM = -1
  state.selectedMarkerFavorited = false
}

function releasePixel(pixel: image.PixelMap | undefined): void {
  if (pixel === undefined) {
    return
  }
  try {
    pixel.release()
  } catch (err) {
    // 已释放过的对象再 release 会抛错，清理流程不因此中断
  }
}

/**
 * 更新"当前点位有没有实景图"。
 *
 * 【为什么不需要版本号】这里存的是布尔值，不是 PixelMap 句柄。@Prop 传布尔值
 * 会正常触发卡片刷新，原来那套"普通属性 + 版本号 @Watch + setTimeout 搬运"
 * 是给 native 句柄绕路的，现在整个不需要了。
 */
export function setMarkerHasShot(state: MarkerSelectionState, has: boolean): void {
  state.selectedMarkerHasShot = has
}

export function replaceShotPreview(state: MarkerSelectionState,
  next: image.PixelMap | undefined): void {
  const old: image.PixelMap | undefined = state.shotViewerPixel
  if (old === next) {
    return
  }
  state.shotViewerPixel = next
  releasePixel(old)
}

/** 所有清空/换点入口统一收口：作废旧解码、关闭预览并释放预览图。 */
export function dismissSelectedMarkerState(state: MarkerSelectionState): void {
  // 【空态直接返回】这个函数挂在几乎每个点击入口前面（筛选、清空搜索、切页…），
  // 没有选中点位时再写一遍这十来个 @State，等于让整页 build() 白跑一次。
  // 有选中态或预览图时才需要真正清理。
  const dirty: boolean = state.selectedMarker !== null || state.shotViewerVisible ||
    state.selectedMarkerHasShot || state.shotViewerPixel !== undefined
  if (!dirty) {
    return
  }
  state.shotLoadSeq += 1
  state.shotViewerLoadSeq += 1
  state.shotViewerVisible = false
  state.shotViewerMarkerId = ''
  state.shotViewerTitle = ''
  state.shotViewerEmpty = false
  replaceShotPreview(state, undefined)
  state.selectedMarkerHasShot = false
  state.selectedMarker = null
  state.selectedMarkerCompact = false
  state.selectedMarkerPlaceOnly = false
  resetPlaceInfoState(state)
}
