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
import { hilog } from '@kit.PerformanceAnalysisKit'
import { CameraSpatialEngine, IndexedCamera } from './CameraSpatialEngine'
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

/** 途经比对折线点数的软上限：长距离折线（外地→北京动辄上万点）若全量参与投影，
 *  每个点位 O(N) 的同步主线程扫描会冻结 UI 被看门狗强杀。1500 个抽样点对应
 *  每公里 1~2 个点，对判定口径的命中精度损失可忽略（折线在抽样间隔内近似直线）。
 *  与 RouteService.MATCH_POLYLINE_MAX_POINTS 同值同义。 */
const EVAL_POLYLINE_MAX_POINTS: number = 1500

/** 长距离比对折线点数的硬上限（>50km 路线用）：
 *  844km 折线即使用 1500 点抽稀，6347 个点位 × 1500 段内部循环仍是百万级，
 *  同步主线程要跑数秒。长距离场景用户对命中精度不敏感（路线只是
 *  "示意经过北京哪些路段"），把折线抽得更狠（300 点 ≈ 每公里 0.4 点，
 *  折线段近似直线在公里级仍成立），把单次评估压回亚秒级。 */
const EVAL_POLYLINE_LONG_HAUL_POINTS: number = 300

/** 触发激进抽稀的路线长度阈值（米）：超过则把折线压到 LONG_HAUL 上限。 */
const EVAL_LONG_HAUL_LENGTH_M: number = 50000

/**
 * 单次评估允许的"点位 × 折线点"投影次数预算。
 *
 * 【为什么需要预算，而不是固定抽稀点数】固定 1500 点只对"候选点位数量也固定"的场景成立。
 * 实际上候选点位数随路线包围盒变化：城区短途只有几百个，跨城 30km 路线能罩住
 * 半个城市的点位池（数千个）。同样是 1500 点，前者 30 万次投影（几十毫秒），
 * 后者 900 万次（主线程一两秒，看门狗风险）。
 * 按预算反推抽稀点数后，单次评估的成本与路线长度、点位密度都解耦，
 * 稳定在"120 万次投影"量级（约 60~120ms）。
 *
 * 【精度代价】点位越多抽得越稀，但抽稀只影响"折线形状的采样密度"，
 * 不影响判定阈值（见 EVAL_CAMERA_THRESHOLD_M）。折线在几百米间隔内近似直线，
 * 对"路线是否从点位旁边过"这个判断的精度损失可以忽略。
 */
const EVAL_PROJECTION_BUDGET: number = 1200000
/** 抽稀后保留的最少折线点数：再少就连"路过"和"擦边"都分不清了 */
const EVAL_POLYLINE_MIN_POINTS: number = 200

/** 长距离比对的折线"有效段"裁剪半径（米）。
 *  折线上距任何池内点位都超过该值的折线段对结果不可能有贡献（判定口径 + 余量），
 *  直接剔除。10 公里阈值是经过权衡的：足够小能把 844km 折线裁到只剩北京周边段，
 *  足够大不会误裁"经过摄像头城市边缘"的折线。 */
const EVAL_POLYLINE_POOL_CLIP_RADIUS_M: number = 10000

/** 折线抽稀：等距抽样把点数压到 maxPoints 以内；≤ maxPoints 时原样返回。
 *  抽样保留首尾点，保证比对用的折线始终覆盖完整行程。 */
function decimatePolyline(polyline: Array<mapCommon.LatLng>,
  maxPoints: number): Array<mapCommon.LatLng> {
  if (polyline.length <= maxPoints) {
    return polyline
  }
  const out: Array<mapCommon.LatLng> = []
  const step: number = (polyline.length - 1) / (maxPoints - 1)
  for (let i = 0; i < maxPoints; i++) {
    out.push(polyline[Math.round(i * step)])
  }
  return out
}

/** 按池内点位的包围盒反剪折线：只保留"距池内某点不超过 radiusM"的折线点。
 *  外地→北京这种长距离路线，绝大部分折线段在外地，那里没有池内点位——
 *  不裁掉的话，比对循环对每个池内点位都要扫一遍完整折线（千万次级同步计算），
 *  主线程冻结被看门狗强杀（实测 844km 折线 + 6347 点位 → 5s 同步 evaluate）。 */
function clipPolylineToPoolBox(polyline: Array<mapCommon.LatLng>,
  index: CameraSpatialEngine, radiusM: number): Array<mapCommon.LatLng> {
  if (polyline.length < 100) {
    return polyline
  }
  // 池子的有效点位包围盒（用索引内全部点位，含停拍——裁剪只是减计算量，与是否执法无关）
  const cams: Array<IndexedCamera> = index.allCameras()
  if (cams.length === 0) {
    return polyline
  }
  let minLat: number = Number.MAX_VALUE
  let maxLat: number = -Number.MAX_VALUE
  let minLon: number = Number.MAX_VALUE
  let maxLon: number = -Number.MAX_VALUE
  for (let i = 0; i < cams.length; i++) {
    const p: mapCommon.LatLng = cams[i].position
    if (p.latitude < minLat) { minLat = p.latitude }
    if (p.latitude > maxLat) { maxLat = p.latitude }
    if (p.longitude < minLon) { minLon = p.longitude }
    if (p.longitude > maxLon) { maxLon = p.longitude }
  }
  const dLat: number = radiusM / (DEG_TO_RAD * EARTH_RADIUS_M)
  const minAbsLat: number = Math.min(Math.abs(minLat), Math.abs(maxLat))
  const cosLat: number = Math.max(0.1, Math.cos(minAbsLat * DEG_TO_RAD))
  const dLon: number = radiusM / (cosLat * DEG_TO_RAD * EARTH_RADIUS_M)
  const out: Array<mapCommon.LatLng> = []
  for (let i = 0; i < polyline.length; i++) {
    const p: mapCommon.LatLng = polyline[i]
    if (p.latitude >= minLat - dLat && p.latitude <= maxLat + dLat
      && p.longitude >= minLon - dLon && p.longitude <= maxLon + dLon) {
      out.push(p)
    }
  }
  return out.length >= 2 ? out : []
}

/** 一次路线评估的完整结果 */
export interface RouteEvaluation {
  /** 会被拍到的点位数（判定成败的唯一依据，0 = 真避开） */
  hitCount: number
  /** 投影点落在判定口径内的点位数（诊断用，不判成败；单向点位的投影点取自可拍区域） */
  nearCount: number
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
  private readonly index: CameraSpatialEngine

  /**
   * 逐点位判定明细的开关。
   * 只在排查命中口径时打开——正常规划时密城区一次规划能刷几十行，
   * 把真正有用的候选日志挤掉。
   */
  /** 明细日志开关：命中点位每个打一行（含单/双向、偏移、夹角、是否扇形内）。
   *  默认关闭；排查"某点位凭什么算/不算"时由开发者手动打开。 */
  static verboseEval: boolean = false

  /**
   * 命中口径分布（诊断，全进程累计、不清零）：会被拍到的点位里，
   * 单向扇形命中与双向/拍向缺失圆命中各多少，以及扇形命中的偏移范围。
   * 跑完一条路线看一行日志就知道"改扇形到底挡掉了多少"，不用逐点位翻 trace。
   */
  static sectorHits: number = 0
  static circleHits: number = 0
  static sectorMinOffsetM: number = -1
  static sectorMaxOffsetM: number = -1

  /** 命中口径分布的一行摘要（写进规划日志，便于前后版本对比） */
  static zoneStatsText(): string {
    if (RouteEvaluationEngine.sectorHits + RouteEvaluationEngine.circleHits === 0) {
      return 'zone: no hit'
    }
    const range: string = RouteEvaluationEngine.sectorHits > 0
      ? RouteEvaluationEngine.sectorMinOffsetM.toFixed(1) + '~'
        + RouteEvaluationEngine.sectorMaxOffsetM.toFixed(1) + 'm' : '-'
    return 'zone: sector=' + RouteEvaluationEngine.sectorHits + '(' + range + ')'
      + ' circle=' + RouteEvaluationEngine.circleHits
  }

  /** 明细日志（hilog 由本文件独立打，避免上层为了排查去改日志开关） */
  static traceEval(msg: string): void {
    if (!RouteEvaluationEngine.verboseEval) {
      return
    }
    hilog.info(0x0100, 'RouteEval', '%{public}s', msg)
  }

  constructor(index: CameraSpatialEngine) {
    this.index = index
  }

  /**
   * 评估一条路线：一趟几何遍历同时得到全部指标。
   *
   * 【为什么用包围盒 + 网格两道粗筛】
   * 折线包围盒按 EVAL_CLEAR_MAX_RADIUS_M 外扩后仍在外面的点位，
   * 任何距离口径都不可能命中，先在网格上按盒查一次就能整批跳过；
   * 剩下的点位再逐个做全折线投影。
   * 两道筛选都只剔除"绝不可能命中"的点位，不筛临界点位。
   */
  evaluate(polyline: Array<mapCommon.LatLng>): RouteEvaluation {
    const result: RouteEvaluation = {
      hitCount: 0, nearCount: 0, clearM: Number.MAX_VALUE, riskCost: 0,
      lengthM: 0, hitIds: [], hitPositions: []
    }
    if (polyline.length < 2) {
      return result
    }
    result.lengthM = RouteEvaluationEngine.polylineLengthM(polyline)
    const bbox: EvalBBox | null = RouteEvaluationEngine.bboxOf(polyline)
    if (bbox === null) {
      return result
    }
    // 长距离路线（外地→北京）必须先把折线裁到"靠近池内点位的有效段"——
    // 否则 844km 折线 + 6347 个点位 = 千万级同步投影，主线程冻结被看门狗强杀
    // （实测 5s+，触发 THREAD_BLOCK_6S）。裁剪后再抽稀，双管齐下把单次评估的
    // 折线点数压到 1500 以内。整条路线都不在池子附近时按"无命中"直接返回。
    const clipped: Array<mapCommon.LatLng> = clipPolylineToPoolBox(
      polyline, this.index, EVAL_POLYLINE_POOL_CLIP_RADIUS_M)
    if (clipped.length < 2) {
      return result
    }
    const dLat: number = EVAL_CLEAR_MAX_RADIUS_M / (DEG_TO_RAD * EARTH_RADIUS_M)
    const cosLat: number = Math.cos(Math.min(Math.abs(bbox.minLat), Math.abs(bbox.maxLat)) * DEG_TO_RAD)
    const dLon: number = EVAL_CLEAR_MAX_RADIUS_M / (Math.max(0.1, cosLat) * DEG_TO_RAD * EARTH_RADIUS_M)
    // queryBox 只按盒筛，不做距离计算；距离留给后面的投影步骤（一次算准，不重复扫折线）。
    // 【必须先查再抽稀】抽稀点数要按候选点位数量反推（见 EVAL_PROJECTION_BUDGET），
    // 所以这里把盒查提到抽稀之前——它只依赖包围盒，不依赖折线采样密度。
    const inBox = this.index.queryBox(bbox.minLat - dLat, bbox.maxLat + dLat,
      bbox.minLon - dLon, bbox.maxLon + dLon, true)
    // 抽稀点数：长距离封顶与"按点位数量反推的预算上限"取小，再兜一个下限
    const capPts: number = result.lengthM > EVAL_LONG_HAUL_LENGTH_M
      ? EVAL_POLYLINE_LONG_HAUL_POINTS : EVAL_POLYLINE_MAX_POINTS
    const budgetPts: number = inBox.length > 0
      ? Math.floor(EVAL_PROJECTION_BUDGET / inBox.length) : EVAL_POLYLINE_MAX_POINTS
    const maxPts: number = Math.max(EVAL_POLYLINE_MIN_POINTS, Math.min(capPts, budgetPts))
    const projLine: Array<mapCommon.LatLng> = decimatePolyline(clipped, maxPts)
    for (let i = 0; i < inBox.length; i++) {
      const cam = inBox[i]
      const dirText: string = cam.candidate.data.captureDirection === undefined
        ? '(none)' : cam.candidate.data.captureDirection
      // 传入拍向：投影点取"可拍区域内离镜头最近的点"，而不是纯几何最近点
      const proj: PolylineProjection | null = RouteEvaluationEngine.projectOntoPolyline(
        cam.position, projLine, cam.candidate.data.captureDirection)
      if (proj === null) {
        continue
      }
      if (proj.offsetM > EVAL_CLEAR_MAX_RADIUS_M) {
        continue
      }
      if (proj.offsetM <= EVAL_CAMERA_THRESHOLD_M) {
        result.nearCount++
      }
      // 镜头→车 的方位（用于位置关）：投影点相对摄像头的位置
      const camToCarE: number = (proj.point.longitude - cam.position.longitude)
        * Math.cos(proj.point.latitude * DEG_TO_RAD)
      const camToCarN: number = proj.point.latitude - cam.position.latitude
      const camToCarLen: number = Math.sqrt(camToCarE * camToCarE + camToCarN * camToCarN)
      const facing: boolean = CameraDirectionEngine.isCaptured(
        cam.candidate.data.captureDirection, proj.dirEast, proj.dirNorth,
        camToCarLen > 0 ? camToCarE / camToCarLen : 0,
        camToCarLen > 0 ? camToCarN / camToCarLen : 0,
        proj.offsetM, EVAL_CAMERA_THRESHOLD_M)
      if (facing) {
        // 分桶用 hasCaptureSector（含双向双扇形）：双向点位现在也走扇形分支，
        // 按 circleHits 记会让"整圆还剩多少"这个诊断数字虚高。
        if (CameraDirectionEngine.hasCaptureSector(cam.candidate.data.captureDirection)) {
          RouteEvaluationEngine.sectorHits++
          if (RouteEvaluationEngine.sectorMinOffsetM < 0
            || proj.offsetM < RouteEvaluationEngine.sectorMinOffsetM) {
            RouteEvaluationEngine.sectorMinOffsetM = proj.offsetM
          }
          if (proj.offsetM > RouteEvaluationEngine.sectorMaxOffsetM) {
            RouteEvaluationEngine.sectorMaxOffsetM = proj.offsetM
          }
        } else {
          RouteEvaluationEngine.circleHits++
        }
      }
      // 逐点位明细：新旧引擎同为 MISMATCH 时，只有这行能看出是哪一步判反了。
      // 只打命中点位与判定口径内的点位（再多没有意义，且会淹没日志）。
      if (facing || proj.offsetM <= EVAL_CAMERA_THRESHOLD_M) {
        const vecs: Array<Array<number>> = CameraDirectionEngine.parseCaptureVectors(dirText)
        let vecText: string = 'CIRCLE'
        if (vecs.length > 0) {
          vecText = ''
          for (let vi = 0; vi < vecs.length; vi++) {
            vecText += (vi === 0 ? '' : '|') + '(' + vecs[vi][0].toFixed(2)
              + ',' + vecs[vi][1].toFixed(2) + ')'
          }
        }
        RouteEvaluationEngine.traceEval('near cam ' + cam.candidate.data.id
          + ' dir=' + dirText + ' offset=' + proj.offsetM.toFixed(1) + 'm'
          + ' walk=(' + proj.dirEast.toFixed(2) + ',' + proj.dirNorth.toFixed(2) + ')'
          + ' camVec=' + vecText
          + ' facing=' + facing + (facing ? ' <<< HIT' : ''))
      }
      if (!facing) {
        continue
      }
      if (proj.offsetM < result.clearM) {
        result.clearM = Math.min(proj.offsetM, EVAL_CLEAR_MAX_RADIUS_M)
      }
      // 连续风险代价：只在可拍区域内累加——区域外的点位不该影响"这条路线好不好"。
      // 深度按可拍半径（统一 12 米）折算，贴得越近罚得越重。
      result.hitCount++
      result.hitIds.push(cam.candidate.data.id)
      result.hitPositions.push(cam.position)
      const reachM: number = CameraDirectionEngine.captureReachM(
        cam.candidate.data.captureDirection, EVAL_CAMERA_THRESHOLD_M)
      const depth: number = 1 - Math.min(proj.offsetM, reachM) / reachM
      result.riskCost += depth * depth * 100
    }
    return result
  }

  /**
   * 路线净空（米）：离最近"会被拍到"点位的距离。
   * 独立入口供上层文案与模式偏好使用（不重复算一遍全长）。
   */
  clearanceOf(polyline: Array<mapCommon.LatLng>): number {
    return this.evaluate(polyline).clearM
  }

  /** 会被拍到的点位数（判定成败的唯一口径） */
  hitCountOf(polyline: Array<mapCommon.LatLng>): number {
    return this.evaluate(polyline).hitCount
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
