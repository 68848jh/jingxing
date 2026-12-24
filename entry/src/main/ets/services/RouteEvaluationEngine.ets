/**
 * 京行 - 路线评估引擎
 *
 * 【职责】给一条路线打分，并回答两个问题：
 *   ① 这条路线"实际上"还经过几个会被拍到的摄像头？（判定成败的唯一口径）
 *   ② 这条路线整体怎么样？（里程/时长/净空/风险，用于候选排序与文案）
 *
 * 【为什么要把评估单独拿出来】
 * 旧方案里"评估"散落在搜索循环内部（每个候选都要就地算一遍指标），
 * 结果是搜索逻辑和评估口径缠在一起，改一次阈值要动四五处，很容易漂移：
 * 曾经出现过"搜索用 170 米、判定用 150 米"的口径分裂（两个数字现在分别是 60 / 40），
 * 导致算法说避开了、界面却还画着红圈。
 * 现在评估只有这一个出口，成败口径、徽标口径、红圈口径三者物理上不可能不一致。
 *
 * 【什么算"会被拍到"】三个条件同时成立（统一入口 CameraDirectionEngine.isCaptured）：
 *   1) 位置：车在镜头可拍区域内——单向点位是扇形（镜头前方 ≤ 可拍半径、偏离拍向 ≤ 35°），
 *      双向 / 拍向缺失是同半径圆（CAPTURE_REACH_M = 12 米）；
 *   2) 状态：点位仍在执法（停拍点位不拍）；
 *   3) 朝向：行进方向与拍向夹角 < 60°（车是顺着镜头拍的方向开的）。
 * 三个条件缺一不可。只看距离会把"隔着一条街但从没进过镜头"的设备也算成威胁。
 */

import { mapCommon } from '@kit.MapKit'
import { CameraCandidate, MatchedCamera, RouteSegment } from './RouteService'
import { CameraSpatialEngine } from './CameraSpatialEngine'
import { CameraDirectionEngine } from './CameraDirectionEngine'

const EARTH_RADIUS_M: number = 6371000
const DEG_TO_RAD: number = Math.PI / 180

/**
 * 可拍半径（米）：传给 CameraDirectionEngine 的圆半径入参。
 * 真正的数字只在 CameraDirectionEngine.CAPTURE_REACH_M 定义一次——
 * 本文件与 RouteService 都从它派生，不再各写一个常数。
 * 不能 import RouteService：那边反过来 import 本文件，会形成循环依赖。
 */
export const EVAL_CAMERA_THRESHOLD_M: number = CameraDirectionEngine.captureReachM(undefined, 0)
/**
 * 净空计算上限（米）：超过这个距离对判定与排序都没有意义，一律封顶。
 * 与 RouteService.AVOID_CLEAR_MAX_RADIUS_M 同值同义。
 */
export const EVAL_CLEAR_MAX_RADIUS_M: number = 600

/** 一次路线评估的完整结果 */
export interface RouteEvaluation {
  /** 会被拍到的点位数（判定成败的唯一依据，0 = 真避开） */
  hitCount: number
  /** 路线净空（米）：离最近"会被拍到"点位的距离，封顶 EVAL_CLEAR_MAX_RADIUS_M；
   *  范围内没有时 = Number.MAX_VALUE */
  clearM: number
  /** 连续风险代价（分）：越靠近点位越大，给搜索提供梯度 */
  riskCost: number
  /** 总里程（米） */
  lengthM: number
  /** 命中点位的 id 列表（红圈与文案用） */
  hitIds: Array<string>
  /** 命中点位的坐标（红圈圆心） */
  hitPositions: Array<mapCommon.LatLng>
}

/** 折线包围盒 */
export interface EvalBBox {
  minLat: number
  maxLat: number
  minLon: number
  maxLon: number
}

/** 路线折线上的一个最近点投影结果 */
interface PolylineProjection {
  /** 折线上的投影点 */
  point: mapCommon.LatLng
  /** 从折线起点到投影点的弧长（米） */
  arclenM: number
  /** 投影处行进方向（东分量，单位向量） */
  dirEast: number
  /** 投影处行进方向（北分量，单位向量） */
  dirNorth: number
  /** 摄像头到折线的距离（米） */
  offsetM: number
}

export class RouteEvaluationEngine {
  private readonly match: (line: Array<mapCommon.LatLng>, roads?: Array<RouteSegment>,
    subset?: Array<CameraCandidate>) => Array<MatchedCamera>
  private readonly cache: Map<string, RouteEvaluation> = new Map<string, RouteEvaluation>()
  private reused: number = 0

  constructor(match: (line: Array<mapCommon.LatLng>, roads?: Array<RouteSegment>,
    subset?: Array<CameraCandidate>) => Array<MatchedCamera>) {
    this.match = match
  }

  edgeHit(from: mapCommon.LatLng, to: mapCommon.LatLng, name: string, camera: CameraCandidate): boolean {
    const road: RouteSegment = { start: from, end: to, name: name, action: '' }
    return this.match([from, to], [road], [camera]).length > 0
  }

  cacheHits(): number {
    return this.reused
  }

  evaluate(polyline: Array<mapCommon.LatLng>, roads?: Array<RouteSegment>,
    known?: Array<MatchedCamera>): RouteEvaluation {
    // 仅限本次规划。保留完整精度、点序及分段，长途不缓存。
    const key: string = polyline.length <= 1500 && (roads === undefined || roads.length <= 1500)
      ? JSON.stringify(polyline) + '|' + JSON.stringify(roads ?? []) : ''
    const cached = this.cache.get(key)
    if (cached !== undefined) {
      this.reused++
      return cached
    }
    const matched = known ?? this.match(polyline, roads)
    const result: RouteEvaluation = {
      hitCount: matched.length, clearM: Number.MAX_VALUE, riskCost: 0,
      lengthM: RouteEvaluationEngine.polylineLengthM(polyline), hitIds: [], hitPositions: []
    }
    for (let i = 0; i < matched.length; i++) {
      const item = matched[i]
      result.hitIds.push(item.data.id)
      result.hitPositions.push(item.alignedPosition)
      result.clearM = Math.min(result.clearM, item.distanceMeters)
      const reach = CameraDirectionEngine.captureReachM(item.data.captureDirection, EVAL_CAMERA_THRESHOLD_M)
      const depth = 1 - Math.min(item.distanceMeters, reach) / reach
      result.riskCost += depth * depth * 100
    }
    if (key.length > 0 && this.cache.size < 24) {
      this.cache.set(key, result)
    }
    return result
  }

  /**
   * 把点投影到折线上最近的位置，同时给出该处行进方向与距离。
   *
   * 传 captureDirection 时按"可拍区域"找点：折线进入过镜头可拍区域，就返回区域内
   * 离镜头最近的点（单向扇形从侧方经过时，全局最近点在扇形外，拿它判会漏）；
   * 整条折线都没进过区域，才退回纯几何最近点，调用方据此判"不在区域内"。
   * 不传则为纯几何投影。
   *
   * 实现与 RouteService.closestOnPolyline 同构，但去掉了那里的
   * camera/offsetM/direction 可选参数——那些参数是为了让同一个函数
   * 兼做"投影基准"与"真实摄像头"两种语义，调用点很难一眼看出用的是哪种。
   * 这里只做一件事：p 到 polyline 的最近投影。
   */
  static projectOntoPolyline(p: mapCommon.LatLng,
    polyline: Array<mapCommon.LatLng>, captureDirection?: string): PolylineProjection | null {
    if (polyline.length < 2) {
      return null
    }
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = Math.cos(p.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
    const reach: number = captureDirection === undefined ? 0
      : CameraDirectionEngine.captureReachM(captureDirection, EVAL_CAMERA_THRESHOLD_M)
    const reach2: number = reach * reach
    let arclen: number = 0
    let best: PolylineProjection | null = null
    let bestDist2: number = Number.MAX_VALUE
    let bestZone: PolylineProjection | null = null
    let bestZoneDist2: number = Number.MAX_VALUE
    for (let i = 0; i + 1 < polyline.length; i++) {
      const ax: number = (polyline[i].longitude - p.longitude) * kLon
      const ay: number = (polyline[i].latitude - p.latitude) * kLat
      const dx: number = (polyline[i + 1].longitude - polyline[i].longitude) * kLon
      const dy: number = (polyline[i + 1].latitude - polyline[i].latitude) * kLat
      const len2: number = dx * dx + dy * dy
      if (len2 === 0) {
        continue
      }
      let t: number = -(ax * dx + ay * dy) / len2
      if (t < 0) {
        t = 0
      } else if (t > 1) {
        t = 1
      }
      const cx: number = ax + t * dx
      const cy: number = ay + t * dy
      const dist2: number = cx * cx + cy * cy
      const len: number = Math.sqrt(len2)
      if (dist2 < bestDist2) {
        bestDist2 = dist2
        best = RouteEvaluationEngine.buildProjection(p, kLat, kLon, arclen + t * len, len, cx, cy, dist2,
          dx, dy)
      }
      // 可拍区域找点：只有离镜头够近的段才做（绝大多数段很远，不付这份代价）
      if (captureDirection !== undefined && dist2 <= reach2) {
        const off: number = Math.sqrt(dist2)
        const inv: number = off > 0 ? 1 / off : 0
        let zx: number = cx
        let zy: number = cy
        let zt: number = t
        if (!CameraDirectionEngine.inCaptureZone(captureDirection,
          cx * inv, cy * inv, off, EVAL_CAMERA_THRESHOLD_M)) {
          zt = RouteEvaluationEngine.nearestZoneTOnSegment(ax, ay, dx, dy,
            captureDirection, EVAL_CAMERA_THRESHOLD_M)
          if (zt < 0) {
            arclen += len
            continue
          }
          zx = ax + zt * dx
          zy = ay + zt * dy
        }
        const zd2: number = zx * zx + zy * zy
        if (zd2 < bestZoneDist2) {
          bestZoneDist2 = zd2
          bestZone = RouteEvaluationEngine.buildProjection(p, kLat, kLon, arclen + zt * len, len,
            zx, zy, zd2, dx, dy)
        }
      }
      arclen += len
    }
    if (bestZone !== null) {
      return bestZone
    }
    return best
  }

  /** 投影结果组装：局部米制坐标 → 经纬度 + 距离 + 该段行进方向 */
  private static buildProjection(p: mapCommon.LatLng, kLat: number, kLon: number,
    arclenM: number, len: number, cx: number, cy: number, dist2: number,
    dx: number, dy: number): PolylineProjection {
    return {
      point: {
        latitude: p.latitude + cy / kLat,
        longitude: p.longitude + cx / kLon
      },
      arclenM: arclenM,
      dirEast: dx / len,
      dirNorth: dy / len,
      offsetM: Math.sqrt(dist2)
    }
  }

  /**
   * 折线段上落在镜头可拍区域内、离镜头最近的点（参数 t ∈ [0,1]）；整段都不在区域内返回 -1。
   *
   * 【为什么不能只看最近点】单向点位的可拍区域是扇形，路线从镜头侧方经过时，
   * 离镜头最近的点在扇形外（正侧方 90°），可车在扇形里走过了几十米。
   * 只拿最近点去判会把它漏掉——必须在线段上找"进入过区域"的证据。
   *
   * 可拍区域（圆 / 扇形 / 扇形∪压线圈）边界只有圆弧和射线，线段与区域的交集若非空，
   * 端点、最近点、圆交点、射线交点中必有一点落在区域内——逐候选用 inCaptureZone 验证即可，
   * 不能用"位置在区域内"反推行进方向也合法。
   *
   * 坐标为以镜头为原点的局部平面米制：a = 段起点，d = 段向量。
   */
  static nearestZoneTOnSegment(ax: number, ay: number, dx: number, dy: number,
    direction: string | undefined, circleRadiusM: number): number {
    const len2: number = dx * dx + dy * dy
    if (len2 <= 0) {
      return -1
    }
    // 扇形区域：单向 1 个，双向 2 个反向；解析不出 / "双向"未指明轴向时退回整圆
    const sectorVecs: Array<Array<number>> = CameraDirectionEngine.parseCaptureVectors(direction)
    const reach: number = CameraDirectionEngine.captureReachM(direction, circleRadiusM)
    const ts: Array<number> = [0, 1, Math.max(0, Math.min(1, -(ax * dx + ay * dy) / len2))]
    // 线段与区域外边界圆、压线圈的交点（压线圈：扇形 ∪ 压线小圆，边界多一段小圆弧）
    const radii: Array<number> = sectorVecs.length > 0
      ? [reach, CameraDirectionEngine.VIEW_MIN_OFFSET_M] : [reach]
    for (let r = 0; r < radii.length; r++) {
      const qa: number = len2
      const qb: number = 2 * (ax * dx + ay * dy)
      const qc: number = ax * ax + ay * ay - radii[r] * radii[r]
      const discriminant: number = qb * qb - 4 * qa * qc
      if (discriminant >= 0) {
        const root: number = Math.sqrt(discriminant)
        ts.push((-qb - root) / (2 * qa), (-qb + root) / (2 * qa))
      }
    }
    // 线段与扇形两条边界射线的交点；只保留位于射线上（镜头前方）的一点。
    // 双向点位有两个扇形，每个都要算——否则双向的边界交点会漏，红圈画不出来。
    for (let v = 0; v < sectorVecs.length; v++) {
      const vec: Array<number> = sectorVecs[v]
      const halfRad: number = CameraDirectionEngine.SECTOR_HALF_ANGLE_LIMIT_DEG * DEG_TO_RAD
      const cosH: number = Math.cos(halfRad)
      const sinH: number = Math.sin(halfRad)
      const boundaries: Array<Array<number>> = [
        [vec[0] * cosH - vec[1] * sinH, vec[0] * sinH + vec[1] * cosH],
        [vec[0] * cosH + vec[1] * sinH, -vec[0] * sinH + vec[1] * cosH]
      ]
      for (let b = 0; b < boundaries.length; b++) {
        const bx: number = boundaries[b][0]
        const by: number = boundaries[b][1]
        const denominator: number = dx * by - dy * bx
        if (Math.abs(denominator) < 1e-9) {
          continue
        }
        const t: number = -(ax * by - ay * bx) / denominator
        const px: number = ax + t * dx
        const py: number = ay + t * dy
        if (t >= 0 && t <= 1 && px * bx + py * by >= 0) {
          ts.push(t)
        }
      }
    }
    let bestT: number = -1
    let bestOff: number = Number.MAX_VALUE
    for (let c = 0; c < ts.length; c++) {
      const t: number = ts[c]
      if (t < 0 || t > 1) {
        continue
      }
      const eastM: number = ax + t * dx
      const northM: number = ay + t * dy
      const offsetM: number = Math.sqrt(eastM * eastM + northM * northM)
      if (offsetM > reach || offsetM >= bestOff) {
        continue
      }
      const invOffset: number = offsetM > 0 ? 1 / offsetM : 0
      if (CameraDirectionEngine.inCaptureZone(direction, eastM * invOffset, northM * invOffset,
        offsetM, circleRadiusM)) {
        bestT = t
        bestOff = offsetM
      }
    }
    return bestT
  }

  /** 折线总长（米） */
  static polylineLengthM(polyline: Array<mapCommon.LatLng>): number {
    let total: number = 0
    for (let i = 0; i + 1 < polyline.length; i++) {
      total += Math.sqrt(CameraSpatialEngine.planeDist2M(polyline[i], polyline[i + 1]))
    }
    return total
  }

  /** 折线包围盒（空折线为 null） */
  static bboxOf(polyline: Array<mapCommon.LatLng>): EvalBBox | null {
    if (polyline.length === 0) {
      return null
    }
    let minLat: number = polyline[0].latitude
    let maxLat: number = polyline[0].latitude
    let minLon: number = polyline[0].longitude
    let maxLon: number = polyline[0].longitude
    for (let i = 1; i < polyline.length; i++) {
      if (polyline[i].latitude < minLat) {
        minLat = polyline[i].latitude
      } else if (polyline[i].latitude > maxLat) {
        maxLat = polyline[i].latitude
      }
      if (polyline[i].longitude < minLon) {
        minLon = polyline[i].longitude
      } else if (polyline[i].longitude > maxLon) {
        maxLon = polyline[i].longitude
      }
    }
    return { minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon }
  }
}
