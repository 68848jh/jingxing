/**
 * 京行 - 摄像头空间索引引擎
 *
 * 【职责】把散落的摄像头点位装进一个可按矩形查询的网格索引里，
 * 让"路线附近有哪些点位"从"每次全池扫一遍"变成"只查路线经过的格子"。
 *
 * 【为什么需要】规避算法会对同一条路线的多个候选反复做邻近查询
 * （每个候选都要问一遍"我附近有哪些点位、离我多远"）。
 * 数据池只有几百个点位时全池扫描还能忍，但 A* 搜索里每个节点都要查一次，
 * 全池扫描就是 O(节点数 × 点位数)，几万个节点直接卡死。
 * 网格索引把单次查询压到 O(格子内点数)，是整个搜索链路能跑起来的前提。
 *
 * 【为什么是网格而不是 R 树】
 * 1) 点位分布是"沿路稀疏、城内相对均匀"，网格在这种分布上不输 R 树；
 * 2) R 树的插入/分裂/重平衡代码量是网格的十几倍，出 bug 的代价是"查漏点位"——
 *    漏一个点位就等于把一次会被拍到的行程判成规避成功，这是最不能接受的错误；
 * 3) 网格查询边界是显式的、可逐格验证的，出错也好定位。
 * 宁可多写几十行枚举，不引入一棵需要相信它正确的树。
 *
 * 【坐标系】本引擎只接受"已经对齐到底图坐标系"的点位（CameraCandidate.aligned 非空）。
 * 未对齐的点位在索引里被直接跳过——拿 WGS84 原始坐标跟底图 GCJ-02 路线比距离，
 * 差值可达数百米，索引再准结论也是错的。
 *
 * 【纯内存、无 IO】构造函数只吃一个数组，不碰网络、不读文件。
 */

import { mapCommon } from '@kit.MapKit'
import { CameraPointStatus, shouldAvoidCamera } from '../models/MapDataSource'
import { CameraCandidate } from './RouteService'

const EARTH_RADIUS_M: number = 6371000
const DEG_TO_RAD: number = Math.PI / 180

/**
 * 网格边长（米）。
 *
 * 取值是三方面折中：
 *   - 太小（<200）：查询时要遍历的格子数暴涨，索引反而变慢；
 *   - 太大（>1000）：单格里塞几十个点位，退化成小范围全扫；
 *   - 城区摄像头沿主干道分布，相邻点位典型间距 300~800 米，
 *     600 米格子在"格数"和"格内点数"之间比较均衡。
 */
const GRID_CELL_M: number = 600

/** 一个已经进索引的点位：原始候选 + 对齐坐标 + 网格坐标 */
export interface IndexedCamera {
  /** 原始候选（含原始数据，供红圈/列表展示） */
  candidate: CameraCandidate
  /** 对齐后的底图坐标（索引与计算一律用它） */
  position: mapCommon.LatLng
  /** 网格列号（经度方向） */
  col: number
  /** 网格行号（纬度方向） */
  row: number
  /** 该点位是否仍在执法（停拍点位不参与规避，只参与展示） */
  active: boolean
}

/** 一次邻近查询的命中：点位 + 距查询点的距离（米） */
export interface CameraProximity {
  /** 索引位次（调试用，不参与业务） */
  camera: IndexedCamera
  /** 距查询点的平面距离（米） */
  distanceM: number
}

/**
 * 网格空间索引。
 *
 * 使用方式：
 *   const idx = new CameraSpatialEngine(pool)
 *   const near = idx.queryRadius(pt, 200)   // 200 米内的点位
 *   const inBox = idx.queryBox(minLat, maxLat, minLon, maxLon)
 */
export class CameraSpatialEngine {
  /** 索引内的全部有效点位（按插入顺序，查询结果不保证顺序） */
  private readonly cameras: Array<IndexedCamera> = []
  /** 网格：key = col + ',' + row，value = 该格内的点位下标 */
  private readonly grid: Map<string, Array<number>> = new Map<string, Array<number>>()
  /** 网格原点（最小纬度/经度对应的格坐标），用于把经纬度折算成格号 */
  private readonly originLat: number
  private readonly originLon: number
  /** 每格纬度跨度（度）与经度跨度（度） */
  private readonly cellLatDeg: number
  /** 经度方向格宽按"本区域中心纬度"折算一次，避免高纬地区格宽畸变 */
  private readonly cellLonDeg: number
  /** 点位数（不含未对齐/已剔除的） */
  readonly size: number

  constructor(pool: Array<CameraCandidate>) {
    this.cellLatDeg = GRID_CELL_M / (DEG_TO_RAD * EARTH_RADIUS_M)
    // 先取全部对齐点位的包围盒，用来定网格原点与经度方向格宽
    let minLat: number = Number.MAX_VALUE
    let maxLat: number = -Number.MAX_VALUE
    let minLon: number = Number.MAX_VALUE
    let maxLon: number = -Number.MAX_VALUE
    let valid: number = 0
    for (let i = 0; i < pool.length; i++) {
      const p: mapCommon.LatLng | null = pool[i].aligned
      if (p === null) {
        continue
      }
      valid++
      if (p.latitude < minLat) {
        minLat = p.latitude
      }
      if (p.latitude > maxLat) {
        maxLat = p.latitude
      }
      if (p.longitude < minLon) {
        minLon = p.longitude
      }
      if (p.longitude > maxLon) {
        maxLon = p.longitude
      }
    }
    if (valid === 0) {
      // 空池：给一个合法但不会被查询命中的原点，后续所有查询返回空数组
      this.originLat = 0
      this.originLon = 0
      this.cellLonDeg = this.cellLatDeg
      this.size = 0
      return
    }
    // 原点取包围盒左下角再往外留一格：保证所有点位格号都 ≥0，
    // 折算时不会出现负格号（负格号能做，但查询边界要额外处理，容易漏格）
    this.originLat = minLat - this.cellLatDeg
    this.originLon = minLon - this.cellLatDeg
    // 经度方向格宽用包围盒中心纬度的余弦：本应用是单城市数据集，纬度跨度小，
    // 用一个经度值折算足够；跨纬度大范围数据集需要按行分别折算，当前不需要
    const midLat: number = (minLat + maxLat) * 0.5
    const cosLat: number = Math.max(0.1, Math.cos(midLat * DEG_TO_RAD))
    this.cellLonDeg = this.cellLatDeg / cosLat

    for (let i = 0; i < pool.length; i++) {
      const p: mapCommon.LatLng | null = pool[i].aligned
      if (p === null) {
        continue
      }
      const col: number = Math.floor((p.longitude - this.originLon) / this.cellLonDeg)
      const row: number = Math.floor((p.latitude - this.originLat) / this.cellLatDeg)
      const status: CameraPointStatus | undefined = pool[i].data.pointStatus
      const entry: IndexedCamera = {
        candidate: pool[i],
        position: p,
        col: col,
        row: row,
        active: shouldAvoidCamera(status)
      }
      const idx: number = this.cameras.length
      this.cameras.push(entry)
      const key: string = CameraSpatialEngine.cellKey(col, row)
      const bucket: Array<number> | undefined = this.grid.get(key)
      if (bucket === undefined) {
        this.grid.set(key, [idx])
      } else {
        bucket.push(idx)
      }
    }
    this.size = this.cameras.length
  }

  private static cellKey(col: number, row: number): string {
    return col + ',' + row
  }

  /** 是否为空索引（空索引上所有查询返回空数组，不抛异常） */
  isEmpty(): boolean {
    return this.size === 0
  }

  /** 全部在执法点位（停拍点位已剔除）：需要遍历全池时用它，避免调用方再判一次状态 */
  activeCameras(): Array<IndexedCamera> {
    const out: Array<IndexedCamera> = []
    for (let i = 0; i < this.cameras.length; i++) {
      if (this.cameras[i].active) {
        out.push(this.cameras[i])
      }
    }
    return out
  }

  /** 全部点位（含停拍）：仅用于展示类统计，规避算法不要用它 */
  allCameras(): Array<IndexedCamera> {
    return this.cameras.slice()
  }

  /**
   * 半径查询：返回距 p 不超过 radiusM 的全部点位，按距离升序。
   *
   * 【为什么要按格扩一圈再算距离】查询圆和格子边界不重合时，圆的边缘会切进相邻格，
   * 只查"圆心所在格"必定漏点位。这里把包围圆的正方形所覆盖的格子全部遍历，
   * 再对每个点位算真实距离过滤——多算一些点位，绝不漏点位。
   */
  queryRadius(p: mapCommon.LatLng, radiusM: number, activeOnly: boolean): Array<CameraProximity> {
    const out: Array<CameraProximity> = []
    if (this.size === 0 || !(radiusM > 0)) {
      return out
    }
    const dLat: number = radiusM / (DEG_TO_RAD * EARTH_RADIUS_M)
    const dLon: number = radiusM / (Math.max(0.1, Math.cos(p.latitude * DEG_TO_RAD))
      * DEG_TO_RAD * EARTH_RADIUS_M)
    const colMin: number = Math.floor((p.longitude - dLon - this.originLon) / this.cellLonDeg)
    const colMax: number = Math.floor((p.longitude + dLon - this.originLon) / this.cellLonDeg)
    const rowMin: number = Math.floor((p.latitude - dLat - this.originLat) / this.cellLatDeg)
    const rowMax: number = Math.floor((p.latitude + dLat - this.originLat) / this.cellLatDeg)
    const radius2: number = radiusM * radiusM
    for (let col = colMin; col <= colMax; col++) {
      for (let row = rowMin; row <= rowMax; row++) {
        const bucket: Array<number> | undefined = this.grid.get(CameraSpatialEngine.cellKey(col, row))
        if (bucket === undefined) {
          continue
        }
        for (let b = 0; b < bucket.length; b++) {
          const cam: IndexedCamera = this.cameras[bucket[b]]
          if (activeOnly && !cam.active) {
            continue
          }
          const d2: number = CameraSpatialEngine.planeDist2M(p, cam.position)
          if (d2 > radius2) {
            continue
          }
          out.push({ camera: cam, distanceM: Math.sqrt(d2) })
        }
      }
    }
    out.sort((x: CameraProximity, y: CameraProximity): number => x.distanceM - y.distanceM)
    return out
  }

  /**
   * 矩形查询（经纬度包围盒）：返回盒内全部点位。
   * 用于"路线包围盒粗筛"——折线包围盒按阈值外扩后仍在外面的点位，
   * 任何距离口径都不可能命中，直接整批跳过。
   */
  queryBox(minLat: number, maxLat: number, minLon: number, maxLon: number,
    activeOnly: boolean): Array<IndexedCamera> {
    const out: Array<IndexedCamera> = []
    if (this.size === 0) {
      return out
    }
    const colMin: number = Math.floor((minLon - this.originLon) / this.cellLonDeg)
    const colMax: number = Math.floor((maxLon - this.originLon) / this.cellLonDeg)
    const rowMin: number = Math.floor((minLat - this.originLat) / this.cellLatDeg)
    const rowMax: number = Math.floor((maxLat - this.originLat) / this.cellLatDeg)
    for (let col = colMin; col <= colMax; col++) {
      for (let row = rowMin; row <= rowMax; row++) {
        const bucket: Array<number> | undefined = this.grid.get(CameraSpatialEngine.cellKey(col, row))
        if (bucket === undefined) {
          continue
        }
        for (let b = 0; b < bucket.length; b++) {
          const cam: IndexedCamera = this.cameras[bucket[b]]
          if (activeOnly && !cam.active) {
            continue
          }
          if (cam.position.latitude < minLat || cam.position.latitude > maxLat) {
            continue
          }
          if (cam.position.longitude < minLon || cam.position.longitude > maxLon) {
            continue
          }
          out.push(cam)
        }
      }
    }
    return out
  }

  /** 距 p 最近的在执法点位距离（米）：没有点位时为 Number.MAX_VALUE */
  nearestActiveDistanceM(p: mapCommon.LatLng, capM: number): number {
    // 用半径查询逐步放大：先按 capM 一次查够，查不到就是"范围内没有"
    const near: Array<CameraProximity> = this.queryRadius(p, capM, true)
    if (near.length === 0) {
      return Number.MAX_VALUE
    }
    return near[0].distanceM
  }

  /**
   * 以 p 为原点的局部平面距离平方（米²）。
   * 用平面近似而不是 haversine：候选评估时每个点位算一次，城区尺度（公里级）
   * 误差在厘米量级，对"150 米判定圈"这种阈值毫无影响，但快得多。
   */
  static planeDist2M(a: mapCommon.LatLng, b: mapCommon.LatLng): number {
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = Math.cos(a.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
    const dy: number = (b.latitude - a.latitude) * kLat
    const dx: number = (b.longitude - a.longitude) * kLon
    return dx * dx + dy * dy
  }
}
