/**
 * 京行 - 路线快照存储（收藏的"已算好的路线"本体）
 *
 * 【为什么不放进 Preferences】一条 25 公里的路线折线有 900~1500 个点，
 * 序列化后 40KB 上下，远超 Preferences 单值的容量上限（KB 级）。
 * 硬塞进去要么写失败、要么把整个收藏库拖慢。所以：**元数据进 Preferences
 * （FavoriteItem），折线本体进文件**，收藏项里只留一个文件名。
 *
 * 【为什么存扁平数组】折线按 [lat, lng, lat, lng, ...] 存而不是对象数组：
 * 同样精度下 JSON 体积约省一半（不用重复写 "latitude"/"longitude" 键），
 * 读取时按 2 个一组还原。
 *
 * 【目录与命名】filesDir/route-snap/<安全化后的 id>.json。id 来自终点坐标
 * （"39.90812,116.39747"），逗号点号都是合法文件名，只需替换分隔符防止越界。
 */

import { fileIo } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { RouteSegment } from './RouteService'

const DOMAIN: number = 0x0001
const TAG: string = 'RouteSnapshotService'
const DIR_NAME: string = 'route-snap'

/**
 * 一条已规划路线的快照。
 *
 * 有了 polyline 就能**直接开始导航**，不需要重新请求 navi——
 * 这正是"收藏一条路线"和"收藏一个地点"的本质区别。
 */
export interface RouteSnapshot {
  /** 终点名 */
  destName: string
  destLat: number
  destLng: number
  /** 终点坐标系（'wgs84' / 'gcj02'） */
  destCoord: string
  /** 起点说明（当前位置 / 指定起点），仅作展示 */
  originLabel: string
  /** 折线，扁平存储：[lat0, lng0, lat1, lng1, ...] */
  flat: number[]
  distanceMeters: number
  durationSeconds: number
  /** 新快照保留主辅路判定所需信息；旧快照缺失时按当前几何数据复核。 */
  roadSegments?: Array<RouteSegment>
  deliveryVerified?: boolean
  /** 交付路线剩余在拍点位数（0 = 全程干净） */
  cameraCount: number
  /** 规划结果摘要 */
  summary: string
  /** 保存时间戳 */
  savedAt: number
}

/**
 * 跨页"直接用这条收藏的路线开始导航"请求（AppStorage 槽位载荷）。
 * 只带快照文件名与终点名，折线由地图页从文件读。
 */
export interface RouteNavRequest {
  snapshotId: string
  destName: string
}

/** 槽位名（地图页 @StorageProp 必须一致） */
export const PENDING_ROUTE_NAV: string = 'pendingRouteNav'

export class RouteSnapshotService {
  private dir: string = ''

  /** 必须在读写前调用一次；失败时后续读写全部降级为 false/null，不抛异常 */
  init(context: common.Context): void {
    this.dir = context.filesDir + '/' + DIR_NAME
    try {
      if (!fileIo.accessSync(this.dir)) {
        fileIo.mkdirSync(this.dir)
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'init dir failed: %{public}s', JSON.stringify(err))
    }
  }

  /** 把 id 转成安全文件名（去掉路径分隔符与冒号，其余原样保留可读性） */
  private pathOf(id: string): string {
    const safe: string = id.replace(/[\/\\:*?"<>|]/g, '_')
    return this.dir + '/' + safe + '.json'
  }

  async save(id: string, snap: RouteSnapshot): Promise<boolean> {
    if (this.dir.length === 0) {
      return false
    }
    const path: string = this.pathOf(id)
    try {
      const file: fileIo.File = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC)
      try {
        fileIo.writeSync(file.fd, JSON.stringify(snap))
        fileIo.fsyncSync(file.fd)
      } finally {
        fileIo.closeSync(file)
      }
      return true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'save failed: %{public}s', JSON.stringify(err))
      return false
    }
  }

  async load(id: string): Promise<RouteSnapshot | null> {
    if (this.dir.length === 0) {
      return null
    }
    const path: string = this.pathOf(id)
    try {
      if (!fileIo.accessSync(path)) {
        return null
      }
      const text: string = fileIo.readTextSync(path)
      const parsed: RouteSnapshot = JSON.parse(text) as RouteSnapshot
      if (parsed === null || !Array.isArray(parsed.flat) || parsed.flat.length < 4) {
        return null
      }
      return parsed
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'load failed: %{public}s', JSON.stringify(err))
      return null
    }
  }

  remove(id: string): void {
    if (this.dir.length === 0) {
      return
    }
    const path: string = this.pathOf(id)
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path)
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'remove failed: %{public}s', JSON.stringify(err))
    }
  }
}

export const routeSnapshotService: RouteSnapshotService = new RouteSnapshotService()
