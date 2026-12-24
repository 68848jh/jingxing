/**
 * 京行 - 应用内路线规划服务
 *
 * 基于 Map Kit navi（路径规划）命名空间做驾车路线规划，
 * 并把规划路线与本应用内置的摄像头点位数据集做空间比对，
 * 提示"这条路线会途经哪些拍摄点"。
 *
 * 【能力边界，如实声明】
 * - 本服务只做"规划 + 展示比对"，不做 turn-by-turn 行车引导；
 *   实际导航由花瓣地图完成（MapPage 的拉起逻辑）。
 * - 起终点坐标必须已经是底图坐标系（WGS84 先经 MapEngine.alignPointToMap
 *   对齐），navi 接口没有坐标系声明参数，传错坐标系会产生数百米偏移。
 * - 途经比对是"路线折线附近阈值范围内"的近似判断，不是车道级结论；
 *   阈值取 ROUTE_CAMERA_THRESHOLD_M（派生自 CameraDirectionEngine.CAPTURE_REACH_M），
 *   提示性质，不构成执法结论。
 * - 摄像头数据集是 WGS84，比对前同样先对齐到底图坐标系（MapEngine 负责），
 *   两边坐标系一致后才做距离计算，不允许拿未对齐坐标硬比。
 */

import { common } from '@kit.AbilityKit'
import { mapCommon, navi } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { diagEvent } from '../utils/DiagnosticLog'
import { CameraSpatialEngine } from './CameraSpatialEngine'
import { CameraDirectionEngine } from './CameraDirectionEngine'
import { CameraPointStatus, MapMarkerData, shouldAvoidCamera } from '../models/MapDataSource'
import { RouteModeSpec, routePlanModeService, routeModeSpec } from './RoutePlanModeService'
import {
  EVAL_CAMERA_THRESHOLD_M,
  RouteEvaluation,
  RouteEvaluationEngine
} from './RouteEvaluationEngine'
import {
  RoutePruneResult,
  RoutePruneVerdict,
  RouteValidationEngine,
  RouteValidationResult
} from './RouteValidationEngine'
import {
  checkRouteWarp,
  GraphCandidate,
  RouteWarpCheckResult,
  SmartRoutePlanningEngine
} from './SmartRoutePlanningEngine'
import {
  analyzeRiskClusters, describeClusters, RiskCluster, sortClustersByWeight
} from './RiskAnalyzer'
import {
  azimuthLabel, BearingPlan, ClusterBearing, planClusterBearings, vectorOfAzimuth
} from './CameraClusterGeometry'
import {
  distanceBetweenM,
  planErrorMessage,
  pointAtArclenOnPolyline,
  pointToSegmentDistanceM,
  PolylineArclenPoint,
  snapToPolyline
} from './RouteGeometry'
import { yieldToUi, yieldToUiIfDue } from '../utils/CoopYield'
import { RoadDiscoveryStat, WalkRoadDiscovery } from './WalkRoadDiscovery'
import {
  LearnedRoute,
  LearningProfile,
  LearningSegmentData,
  LearningSuccessInput,
  routeLearningService
} from './RouteLearningService'

const DOMAIN: number = 0x0100
const TAG: string = 'RouteService'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

function loge(msg: string): void {
  hilog.error(DOMAIN, TAG, '%{public}s', msg)
}

/** 把任意值安全转成可打印字符串，永远不抛异常 */
function sv(value: Object): string {
  if (value === undefined) {
    return 'undef'
  }
  if (value === null) {
    return 'null'
  }
  return String(value)
}

/** 同顺序途经点逐点相距不足 30 米时视为同一请求，避免吸附抖动重复消耗 navi 预算。 */
const WAYPOINT_REQUEST_DUP_M: number = 30

function isWaypointRequestTried(waypoints: Array<mapCommon.LatLng>,
  tried: Array<Array<mapCommon.LatLng>>): boolean {
  for (let i = 0; i < tried.length; i++) {
    const previous: Array<mapCommon.LatLng> = tried[i]
    if (previous.length !== waypoints.length) {
      continue
    }
    let same: boolean = true
    for (let p = 0; p < waypoints.length; p++) {
      if (distanceBetweenM(previous[p], waypoints[p]) > WAYPOINT_REQUEST_DUP_M) {
        same = false
        break
      }
    }
    if (same) {
      return true
    }
  }
  return false
}

/** 地球近似半径（米），用于平面近似距离计算 */
const EARTH_RADIUS_M: number = 6371000
/** 弧度换算 */
const DEG_TO_RAD: number = Math.PI / 180

/** 途经摄像头判定阈值（米）：路线折线该范围内的点位计为"途经"。
 *  实测城区 300 米走廊把路口外两三百米的点位也计入，严重虚高；
 *  先收到 150 米，再收到 40，现在是 12（见 ROUTE_CAMERA_THRESHOLD_M）。 */
/**
 * 「会不会被拍到」的判定口径（米）：路线与设备的横向距离上限。
 *
 * 【这个值只在这里定义一次】历史上清单按它取点、判定按另一套算，出现"卡片 3 个、红圈 0 个"。
 * 现在判定（CameraDirectionEngine.captureReachM）、清单（matchCamerasOnRoute）、
 * 红圈（collectFailedClusters）全部用同一个 12。
 *
 * 【为什么是 12】见 CameraDirectionEngine.CAPTURE_REACH_M 的注释（18 → 12 的几何依据：
 * 城区同一条路的车行道覆盖范围就有 ±22 米，18 米把每条车道都罩住，只能整条街绕出去）。
 * 还要再过朝向与主辅路两道关，见 isDirectionRelevant / sameCarriageway。
 */
export const ROUTE_CAMERA_THRESHOLD_M: number = CameraDirectionEngine.captureReachM(undefined, 0)

/** 判定"两条 navi 方案其实是同一条路"的里程差阈值（相对值）。
 *  navi 对同一终点常给出"最后一段进出辅路不同"的近似方案，里程差通常 <1%；
 *  取 3% 既能合并这类近似方案，又不会把"绕行 1 公里的另一条路"误合并。 */
const NEAR_SAME_LEN_RATIO: number = 0.03
/** 判定"同一条路"的时长差阈值（秒）。里程接近但走的是完全不同走廊时
 *  （高速 vs 市区小路），时长通常差几分钟以上，用 90 秒拦住误合并。 */
const NEAR_SAME_DURATION_S: number = 90

// ==============================
// 自动规避参数（全部为提示性质的近似策略，不是执法结论）
// ==============================
/** 自动绕行分级预算：短中距离默认执行并保留原有搜索能力；
 *  复杂路线先出基础路线，用户手动尝试时才限制为一次图搜索、一次 navi、一个途经点。 */
export const AUTO_DETOUR_MAX_DISTANCE_M: number = 30000
const AUTO_DETOUR_MAX_HITS: number = 20
const AUTO_DETOUR_MAX_GRAPH_NODES: number = 2000
const AUTO_DETOUR_MAX_GRAPH_EDGES: number = 6000

/** 途经摄像头比对时折线点数的软上限：超过则按等距抽样降到该值。
 *  外地→北京这种长距离折线动辄上万点，每个点位全折线投影就是 O(N) 主线程
 *  同步计算（数千点位 × 数万折线点 = 千万级），真机会被看门狗强杀。
 *  1500 个抽样点对应每公里 1~2 个点，对十几米级判定圈的命中精度损失可忽略
 *  （点位判定按"距折线最近距离"算，折线形状在抽样间隔内近似直线）。 */
const MATCH_POLYLINE_MAX_POINTS: number = 1500

/** 长距离比对折线点数的硬上限（>50km 路线用）：6347 池子 × 1500 折线点
 *  仍是百万级投影 = 主线程数秒冻结。长距离路线对判定口径不敏感
 *  （折线段在公里级近似直线），压到 300 点把单次比对压回亚秒级。 */
const MATCH_POLYLINE_LONG_HAUL_POINTS: number = 300

/** 触发激进抽稀的路线长度阈值（米） */
const MATCH_LONG_HAUL_LENGTH_M: number = 50000

/** 长距离比对的折线"有效段"裁剪半径（米）。
 *  折线上距任何池内点位都超过该值的折线段对结果不可能有贡献（判定口径 + 余量），
 *  直接剔除。10 公里阈值是经过权衡的：足够小能把 844km 折线裁到只剩北京周边段，
 *  足够大不会误裁"经过摄像头城市边缘"的折线。 */
const MATCH_POLYLINE_POOL_CLIP_RADIUS_M: number = 10000

/** 折线抽稀：按**累积弧长**均匀采样，把点数压到 maxPoints 以内。
 *
 *  【为什么不用"按索引等距"】索引等距是每 k 个顶点取一个，采样密度跟着
 *  **原始顶点的疏密**走：navi 在直道上顶点稀（几百米一个）、在路口和弯道
 *  顶点密（几米一个）。结果是直道被抽得很空、弯道保留过密，而直道上被抽掉的
 *  那两个点之间如果夹着一个路口，直线连过去就**切角**——判定"车有没有经过
 *  路口摄像头"时，切掉的那一小块恰好是命中区。
 *
 *  按弧长采样后，相邻保留点的间距恒定（totalLen / (maxPoints-1)），
 *  弯道与直道密度一致，切角误差不随顶点疏密变化。
 *
 *  采样点用线性插值落在原线段上（不是原始顶点），几何上仍在折线上，
 *  所以"点到折线距离"的语义不变。首尾点始终保留，保证覆盖完整行程。
 */
function decimatePolyline(polyline: Array<mapCommon.LatLng>,
  maxPoints: number): Array<mapCommon.LatLng> {
  if (polyline.length <= maxPoints) {
    return polyline
  }
  if (maxPoints < 2) {
    return [polyline[0], polyline[polyline.length - 1]]
  }
  // 单次遍历累出总长与每个顶点的累积弧长，后面采样只做查表 + 插值
  const cum: Array<number> = [0]
  let totalLenM: number = 0
  for (let i = 1; i < polyline.length; i++) {
    totalLenM += distanceBetweenM(polyline[i - 1], polyline[i])
    cum.push(totalLenM)
  }
  if (!(totalLenM > 0)) {
    // 退化折线（所有点重合）：只留首尾，别在这里除零
    return [polyline[0], polyline[polyline.length - 1]]
  }
  const out: Array<mapCommon.LatLng> = [polyline[0]]
  const stepM: number = totalLenM / (maxPoints - 1)
  let cursor: number = 1
  for (let k = 1; k < maxPoints - 1; k++) {
    const targetM: number = stepM * k
    // cursor 只前进不回退：整轮采样是 O(顶点数 + maxPoints)
    while (cursor < cum.length - 1 && cum[cursor] < targetM) {
      cursor++
    }
    const prevM: number = cum[cursor - 1]
    const nextM: number = cum[cursor]
    const spanM: number = nextM - prevM
    const t: number = spanM > 0 ? (targetM - prevM) / spanM : 0
    const a: mapCommon.LatLng = polyline[cursor - 1]
    const b: mapCommon.LatLng = polyline[cursor]
    out.push({
      latitude: a.latitude + (b.latitude - a.latitude) * t,
      longitude: a.longitude + (b.longitude - a.longitude) * t
    })
  }
  out.push(polyline[polyline.length - 1])
  return out
}

/** 按点位池反剪折线：只保留"距池内某点不超过 radiusM"的折线点，其余剔除。
 *  外地→北京这种长距离路线，绝大部分折线段在外地，那里根本没有池内点位——
 *  不裁掉的话，比对循环对每个池内点位都要扫一遍完整折线（千万次级同步计算）。
 *  池子为空时原样返回，不裁；折线点数 < 100 时原样返回，本来也不多。 */
function clipPolylineToPool(polyline: Array<mapCommon.LatLng>,
  pool: Array<CameraCandidate>, radiusM: number): Array<mapCommon.LatLng> {
  if (polyline.length < 100 || pool.length === 0) {
    return polyline
  }
  // 池子的包围盒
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
    if (p.latitude < minLat) { minLat = p.latitude }
    if (p.latitude > maxLat) { maxLat = p.latitude }
    if (p.longitude < minLon) { minLon = p.longitude }
    if (p.longitude > maxLon) { maxLon = p.longitude }
  }
  if (valid === 0) {
    return polyline
  }
  // 池子包围盒按 radiusM 外扩，再用它反剪折线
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
  // 裁剪后必须有至少 2 个点才能继续比对；否则视为"路线不经过任何点位覆盖区"
  return out.length >= 2 ? out : []
}

/**
 * 折线的分块包围盒索引（点位比对用的粗筛结构）。
 *
 * 【为什么需要】比对是"每个点位 × 折线每一段"的二维乘积：一条 38km 的城区路线
 * 抽稀后仍有 1500 个点，池子 6300 个点位里有两三千个落在这条路线的包围盒内，
 * 单次比对就是 300 万次线段投影。一次规划要跑十来次比对，主线程连续占用 6 秒，
 * 看门狗直接判 THREAD_BLOCK_6S（2026-12-04 上架自检就是这条）。
 *
 * 【怎么省】把折线按弧长切成若干块，每块记一个包围盒。点位先跟"块包围盒"比一次
 * （4 次比较），距离超过判定半径的块整块跳过——城区路线上一个点位通常只挨着
 * 一两块，真正参与投影的线段从 1500 段降到几十段。粗筛是**保守**的：
 * 只有"整块都在半径外"才跳过，临界点位一个都不会漏。
 */
interface PolylineChunks {
  /** 已抽稀的折线（与 cum 同源） */
  line: Array<mapCommon.LatLng>
  /** cum[i] = 第 i 个顶点处的累计弧长（米），命中点弧长直接查表 */
  cum: Array<number>
  /** 每块的起始顶点下标（含） */
  starts: Array<number>
  /** 每块的结束顶点下标（含），最后一段是 line[ends] 到 line[ends+1] */
  ends: Array<number>
  minLat: Array<number>
  maxLat: Array<number>
  minLon: Array<number>
  maxLon: Array<number>
}

/** 单块的线段数：块越碎，块级粗筛越狠，但块数与内存也线性上升。
 *  64 段在 1500 点的折线上是 24 块、单块约 1.6km，足够把"离路线很远"的点位整块排除。 */
const LINE_CHUNK_SEGMENTS: number = 64
/** 分块上限：块数过多时块级循环本身就成了开销 */
const LINE_CHUNK_MAX: number = 48

/** 按弧长把折线切块并算好累计弧长。折线少于 2 个点时返回空块表，调用方按"无命中"处理。 */
function buildPolylineChunks(line: Array<mapCommon.LatLng>): PolylineChunks {
  const cum: Array<number> = []
  const starts: Array<number> = []
  const ends: Array<number> = []
  const minLat: Array<number> = []
  const maxLat: Array<number> = []
  const minLon: Array<number> = []
  const maxLon: Array<number> = []
  const chunks: PolylineChunks = {
    line: line, cum: cum, starts: starts, ends: ends,
    minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon
  }
  if (line.length < 2) {
    return chunks
  }
  let total: number = 0
  cum.push(0)
  for (let i = 1; i < line.length; i++) {
    total += distanceBetweenM(line[i - 1], line[i])
    cum.push(total)
  }
  const segCount: number = line.length - 1
  const chunkCount: number = Math.min(LINE_CHUNK_MAX,
    Math.max(1, Math.ceil(segCount / LINE_CHUNK_SEGMENTS)))
  for (let c = 0; c < chunkCount; c++) {
    const from: number = Math.floor(segCount * c / chunkCount)
    const to: number = c === chunkCount - 1
      ? segCount : Math.floor(segCount * (c + 1) / chunkCount)
    starts.push(from)
    ends.push(to)
    let la: number = Number.MAX_VALUE
    let lb: number = -Number.MAX_VALUE
    let oa: number = Number.MAX_VALUE
    let ob: number = -Number.MAX_VALUE
    for (let i = from; i <= to; i++) {
      const p: mapCommon.LatLng = line[i]
      if (p.latitude < la) {
        la = p.latitude
      }
      if (p.latitude > lb) {
        lb = p.latitude
      }
      if (p.longitude < oa) {
        oa = p.longitude
      }
      if (p.longitude > ob) {
        ob = p.longitude
      }
    }
    minLat.push(la)
    maxLat.push(lb)
    minLon.push(oa)
    maxLon.push(ob)
  }
  return chunks
}

// 沿线聚类间距已改为动态阈值，见 RiskAnalyzer（原来固定 2500 米）。
// 固定值的教训：1200 会拆成 3 簇把路线推进支路网，2500 又密疏不分——
// 现在按每簇自身的间距中位数推阈值，密处早拆、疏处晚拆。
/** 绕行途经点上限（navi 最多支持 5 个途经点）。
 *  导出供页面复用：手动长按添加途经点与自动规避共用同一个 navi 上限，
 *  两处写死同一个数字迟早对不上（面板显示"最多 5 个"、实际 navi 只收 4 个）。 */
export const AVOID_WAYPOINT_LIMIT: number = 5
/** 手动避让点上限（长按地图「设为避让点」）。
 *  避让点不占 navi 途经点名额（它只进比对池参与规避，不传给 navi 算路），
 *  上限纯粹是面板列表与地图标记的展示 sanity，与途经点同值保持口径统一。
 *  导出供页面复用：卡片预检、面板列表、添加提示三处都要报同一个数。 */
export const AVOID_POINT_LIMIT: number = 5
/** 自动规避候选评估阈值（米）：比交付判据宽 20 米，
 *  让"临界点位"的减少也算作改善（面板仍按交付判据展示途经点位）。
 *  注意：这只是"搜索时往哪找"的宽松口径，不能用它判成功——
 *  AVOID_SCORE_THRESHOLD_M 内还剩点位的路线，在界面上会被红圈标出，
 *  用户看到的就是"没避开"。
 *  成功/失败一律按 ROUTE_CAMERA_THRESHOLD_M 判，见 countRemainingActiveOnRoute。 */
const AVOID_SCORE_THRESHOLD_M: number = ROUTE_CAMERA_THRESHOLD_M + 20
/** 候选在拍点位数与"当前最优"持平时的胜出条件：时长不超最优时长 × 该系数 + 120 秒。
 *  基准方案在首次评估时登记（时长平手即被替换），因此这里只用于规避候选之间比较。 */
const AVOID_TIE_DURATION_FACTOR: number = 1.3
/** 路线净空（整条路线到最近点位的最小距离）的计算上限（米）。
 *  必须 ≥ 所有模式的 minClearM（最高为安全模式 120）与 waypointClearM（最高 300），
 *  否则"净空够不够"算不出来。净空超出该值一律按该值封顶：
 *  所有模式的判定阈值都不超过 600，再远的距离对成败判定没有意义，
 *  封顶还能让包围盒粗筛把"远处点位"整段跳过。 */
const AVOID_CLEAR_MAX_RADIUS_M: number = 350
/**
 * 横向偏移（米）超过它，就判定设备立在主路旁边的平行车道（辅路）上，
 * 即"车在哪条车道"的分界（见 sameCarriageway 判据 ②）。
 *
 * 【为什么不写死，必须从判定口径派生】这个判据只在**已经过了可拍区域判定**的
 * 命中点里起作用，所以它的可用上限被判定口径卡死：单向扇形半径 CAPTURE_REACH_M、
 * 半角 35°，能进扇形的横向偏移最多 CAPTURE_REACH_M×sin35°≈0.574×口径。
 * 阈值一旦 ≥ 这个上限，分支就**一次都进不去**，等于死代码——
 * 历史上写过 19（口径 18 时）和 10（口径缩到 12 后又超了），都是这个坑。
 *
 * 取口径的 0.6 倍：略高于单向扇形的横向上限（0.574），
 * 使"能把扇形照得住的最外侧位置"仍算同一车道（保守、不放过），
 * 再往外（对向车道、辅路）才判另一条车道。
 */
const CARRIAGEWAY_SIDE_WIDTH_M: number =
  CameraDirectionEngine.captureReachM(undefined, 0) * 0.6
/**
 * 途经点被 navi 采纳的容差（米）：返回折线到途经点的最近距离超过它，
 * 就判"这个途经点被静默忽略了"（见 planDrivingRoute 里的回传校验）。
 *
 * 【取 25】navi 的途经点是"经过这附近"，会吸附到最近的可行驶路径上；
 * 正常吸附量级在 10 米以内（路宽 + 折线抽稀误差）。
 * 我们的贴边探针最远摆在 22 米、近距档 70 米——一旦 snap 回主路，
 * 距离就会跳到几十上百米，25 米能干净地把"正常吸附"和"完全没去"分开。
 */
const WAYPOINT_ACCEPT_M: number = 25
/** 起终点附近"优先不用"的半径（米）：太近会被 navi 判起终点过近（1002602006）。
 *  注意这是优先级而非硬门槛——非近端一个途经点都布不上时，仍会用它兜底
 *  （城区从家门口出来的头几百米往往正是最容易撞点位的一段）。
 *  导出供页面复用：手动添加途经点时同样用它预判"离起终点太近会被 navi 拒"。 */
export const AVOID_MIN_END_DIST_M: number = 800
/** 短行程下"近端保护区"的实际下限（米）。
 *  800 米是 navi"起终点过近"的经验门槛，但它是按长行程总结的：起终点只隔 500 米时，
 *  整条路线上任何一点都落在 800 米内，布点集被压空——日志里成片的
 *  "only near-end candidate available" / "all offsets inside 800m" 就是这个原因。
 *  实际半径改为按起终点直线距离收缩：min(AVOID_MIN_END_DIST_M, 直距 × 该系数)，再用
 *  AVOID_END_GUARD_MIN_M 兜底（再近 navi 会直接拒单）。
 *  只作用于自动规避内部，不改导出常量：页面手动加点的 800 米预检属于交互口径，
 *  用户手动点的位置是他自己的选择，不该跟着行程长短变。 */
const AVOID_END_GUARD_RATIO: number = 0.35
/** 自适应近端半径的绝对下限（米）：留足 navi 不报"起终点过近"的余量 */
const AVOID_END_GUARD_MIN_M: number = 220
/** 途经点最小间距（米）：原先与 AVOID_MIN_END_DIST_M 共用 800，城区密集点位下
 *  同簇相邻途经点、簇间途经点极易被全量过滤，等于主动放弃绕行；拆开放宽到 300。
 *  导出供页面复用：手动添加的途经点之间也按同一间距预检，
 *  与自动规避布点保持一致，避免"手动点能加、自动布点被过滤"的双标。 */
export const AVOID_MIN_WAYPOINT_GAP_M: number = 300
/** 途经点"脱离影响圈"的最小净空（米）：途经点距最近在拍点位至少这么远，
 *  才不会把 navi 拽回原路。
 *
 *  为什么是 200 而不是模式的 waypointClearM（450/300/260）：
 *  模式净空是"希望绕多远"的偏好，用它当"选哪一档偏移"的门槛会把偏移量顶大——
 *  1377 米的行程为了凑 450 米净空，途经点被推到 643 米外，路线直接绕小区一圈。
 *  途经点只要干净到不落进判定圈就能起作用，绕不绕得开由重规划结果验证。 */
const WPT_ESCAPE_M: number = 200
/**
 * 锚点纵向调整的边界（米）。
 *
 * 摄像头贴近终点（remain < endGuard*2）时不能前移越过它——越过后 navi 必须掉头
 * 南下回终点，掉头那段就是原路，必过摄像头。此时改为后退，让车在摄像头之前拐出去。
 * 后退量取 remain*0.5，并用这两个值夹住：太小等于没退（仍贴在摄像头判定圈内），
 * 太大退回到路线中段，绕行段白拉长。实测案例 remain=179m → 退 90m 正好落在判定圈外。
 */
const AVOID_ANCHOR_BACK_MAX_M: number = 260
const AVOID_ANCHOR_BACK_MIN_M: number = 40
/**
 * 双子点（单点位贴线场景）参数。
 *
 * AVOID_TWIN_NEAR_M：命中点到路线的横向偏移小于此值，才认为"贴线"——
 *   这类点位单靠"绕出去一个点"永远绕不开（车走这条路就贴身），必须用
 *   前后两个锚点夹出一段平行通道。
 * AVOID_TWIN_ANCHOR_GAP_M：前后锚点相对摄像头沿路的前后距离。
 *   取 320m：既要长到 navi 无法在两点之间折回原路，又不能长到跨过路口
 *   找不到同侧平行道路。城区平行道路的连通路口间距通常 300~500 米。
 */
const AVOID_TWIN_NEAR_M: number = 30
const AVOID_TWIN_ANCHOR_GAP_M: number = 320
/** 绕行迭代轮数上限：第 1 轮"鼓包"式（每簇单点/小跨度铺开），第 2 轮"平行走廊"式 */
const AVOID_MAX_ROUNDS: number = 2
/**
 * 收尾轮次数：以"当前最好路线"为参考重新聚类后再布点的轮数。
 *
 * 取 2（第 1 轮鼓包、第 2 轮平行走廊），与主循环同形态。
 * 主循环只围绕基准路线布点，绕出来后失败点位会漂移到基准簇覆盖不到的地方，
 * 这时必须以新路线为参考重新聚类，否则一直在解决"已经解决掉的点位"。
 */
/** 终点贴身点位的判定半径（米）：距终点小于它的点位视为"端点段" */
const UNROUTE_END_NEAR_M: number = 250
/** 终点贴身点位的横向容差（米）：距路面小于它说明摄像头压在必经之路旁 */
const UNROUTE_OFFSET_M: number = 25
/** 终点贴身点位须落在路线最后多少比例内（0.25 = 末四分之一段） */
const UNROUTE_END_TAIL_RATIO: number = 0.25
/** navi 补路的规划预算（次重规划）。
 *
 *  【为什么从 18 降到 8】新架构里图搜索承担了主要工作量——它在已知路网上
 *  一次能评估几十条走法，几十毫秒出结果，几乎不花时间。
 *  navi 补路只在"图上确实没有那条绕行通道"时才需要跑（局部图的覆盖范围
 *  等于跑过哪些路线，育知路那种"向南经同成街"的路从没被返回过就搜不出来）。
 *  8 次预算 × 2~4 秒仍要十几秒，够覆盖典型 case，又不会让用户干等到超时。 */
const AVOID_LEGACY_MAX_PLANS: number = 8
/**
 * 方向探测的独立预算（次重规划）。
 *
 * 【为什么独立】探测和按簇布点共用预算时，只要预判分不出侧，探测循环就会把
 * 预算烧光，按簇布点一次都跑不到——而按簇布点才是唯一真能推离路线的手段。
 * 所以两者分开记账：探测只"问路"，布点才"绕路"。
 *
 * 【为什么从 2 提到 8】探针目标在 `planClusterBearings` 里是**按轮展开**的：
 * 第 0 轮 = 每个簇的贴边档，第 1 轮 = 每个簇的第二档，依此类推。
 * 所以"预算 = N"等价于"能覆盖前 N 个簇的贴边档"。取 2 时只问得到 2 个簇，
 * 而城区长距离 OD 典型有 5~8 个簇——实测一条 28.6km 的路线生成 84 个目标、
 * 6 个簇，预算 2 只探到 #1/#2，第 3~6 个簇一次都没问过，而卡住交付的
 * 往往正是后面那些簇。
 *
 * 取 8 = 6 个簇的贴边档全覆盖 + 2 个簇的第二档。但**真正起作用的不是这个上限**，
 * 而是探测循环里的"连续无收益早停"（PROBE_STALE_LIMIT）：有解的 OD 会一直探到
 * 命中数下降为止，无解的 OD 三次就收手。上限只是防止异常情况跑飞。
 * 另外"路名一变就停"的剪枝仍在（同簇同侧探出隔壁那条路后，更远的档直接跳过）。
 */
const AVOID_PROBE_MAX_PLANS: number = 8

/**
 * 探测早停：连续多少次探测都没让命中数下降就收手。
 *
 * 【为什么需要】固定预算换不来解：实测 28.6km 那条 OD 探 8 次全是 hits 17~24
 * （基准 15），15.5km 那条探 24 次也没清零。预算加多少都只是让用户多等。
 * 而能探出解的时候，第一次就会让命中数下降。
 *
 * 取 3：前两次恰好都撞在远档上、第三次才探到隔壁路的情况存在，留一次容错。
 */
const PROBE_STALE_LIMIT: number = 3

/**
 * 步行横向通道兜底开关。
 *
 * 【它做什么】图搜索和探针都找不到解时，基于当前最优路线重新计算剩余簇，
 * 问一次步行路线并取横向通道当强制途经点。接受改善后累计通道点，
 * 下一簇在最新路线上继续找解，而不是每簇都从原始路线独立重试。
 *
 * 【为什么不把几何并进图】步行折线里混着步行街、过街天桥、公园内部道路，
 * 并进图 A* 会拼出"开车走天桥"。当途经点则完全交给 navi 判断可驾性，
 * 不需要给边打置信度，也不需要"低置信边回 navi 复核"那套机制。
 *
 * 【为什么值得开】实测（docs/design/路网几何实测.md 第十一节）8 条通道里
 * 2 条车真能开，可驾的那两条驾车里程恰好等于步行里程（1.00x），
 * 且该簇命中数直接清零（6→0）；不可驾的要绕 2.5~7.7 倍。
 */
const WALK_CORRIDOR_ENABLED: boolean = true
/** 最多对几个簇试通道：每簇 1 次步行 + 1 次算路，取 2 是为了给失败路径留时间余量 */
const WALK_CORRIDOR_MAX_CLUSTERS: number = 2
/**
 * 探测窗口的半宽（米）：以簇中心为中点，取前后各这么长的一段。
 *
 * 【为什么不用"整簇跨度 + 余量"】实测簇跨度差异极大（c6599 是 4.9km，
 * c16250 是 8.4km），按跨度取段会让两个簇的探测长度差一倍，结果没法比。
 * 而且跨度大的簇点位本来就分散，问"整簇能不能绕"没有意义——
 * 要看的是"簇中心附近有没有可拐进去的横向通道"。
 */
const WALK_CORRIDOR_WINDOW_M: number = 1500

/**
 * 值得当通道试的最短长度（米）。
 *
 * 取 120：比这更短的"偏移"多半是绕一个隔离带、过一个人行横道，
 * 本来就不需要车去走；拿它当途经点只会让 navi 在小区门口掉头。
 */
const WALK_CORRIDOR_MIN_LEN_M: number = 120

/**
 * 是否开启"双引擎交叉校验"（新评估引擎 vs 旧的 evaluateAvoidMetrics）。
 *
 * 【默认关闭】这是一次**额外的全量比对**：基准路线上的每个池内点位都要再扫一遍
 * 折线，等于把最贵的那个循环跑第二遍。它唯一的价值是发现"两套引擎结论不一致"，
 * 属于排查期手段，不是运行时需要的能力。
 *
 * 排查"判定命中但界面没画红圈"这类问题时改成 true 重新打包，
 * 日志里会出现 `legacy hits=` 和 `<<< MISMATCH` 标记，以及逐点位的分叉追踪。
 */
const ENABLE_DUAL_ENGINE_CROSSCHECK: boolean = false

/**
 * 步行通道的预算：同一轮规划里最多花这么多毫秒。
 *
 * 【为什么必须有】一套起终点会依次试最多 3 套基准方案（MapPage 的 baseOrder 循环），
 * 每套失败都会走到这一级。不设预算就是 3 × (2 次步行 + 2 次算路) ≈ 多等 15 秒，
 * 而失败路径本来就要 24 秒。实测三轮共享 6 秒预算即可覆盖首套基准的两个簇。
 */
const WALK_CORRIDOR_BUDGET_MS: number = 6000
/**
 * 判断"还是同一轮规划"的时间窗（毫秒）。
 *
 * 三套基准方案是连续尝试的，间隔只有几秒；用户隔一会儿再规划就该重新给预算。
 * 用时间窗而不是显式 reset，是因为这一层拿不到"规划开始/结束"的通知，
 * 加一个全局状态去 reset 反而会漏。
 */
const WALK_CORRIDOR_BURST_MS: number = 30000

/**
 * 步行通道预算：一次用户点击内共享，跨规划请求隔离。
 *
 * 【为什么不再用模块级变量】原先用两个模块级 let 记预算，靠 30 秒时间窗猜
 * "是不是同一轮规划"。问题是这个状态是**进程级**的：用户连点两次、或页面重入
 * 导致两个规划并发时，两个请求会互相清预算、互相累加——
 * 上一轮没花完的钱被下一轮吃掉，或者刚攒的预算被对方清零。
 *
 * 现在改成由调用方持有对象：同一次点击发起的多个基准方案（baseOrder 循环）
 * 共用一个对象，新的规划请求新建一个，天然隔离，不需要时间窗去猜。
 */
export class AvoidRound {
  readonly fills: Map<string, RoutePlanResult> = new Map<string, RoutePlanResult>()
  fillReuse: number = 0
  evaluator?: RouteEvaluationEngine
  index?: CameraSpatialEngine
  summaries?: Map<RoutePlanItem, RouteCameraSummary>
  /** 本轮已为步行通道花掉的毫秒数 */
  spentMs: number = 0
  /** 上次进入通道探测的时刻；距此超过 WALK_CORRIDOR_BURST_MS 视为新一轮 */
  lastAt: number = 0
}


/**
 * 自动档什么时候收手：剩余命中**又多又散**——点位数 ≥ `AVOID_SPREAD_HITS`
 * 且分布在 ≥ `AVOID_SPREAD_CLUSTERS` 个簇。
 *
 * 【判据为什么不是里程】里程只是"横跨点位多"的表象，两者并不同向：8km 的路线
 * 可能只有 1 个簇（那还有救，通道兜底正是为它准备的）；4km 的路线也可能横跨 3 个簇。
 * 按里程卡会把前者一起误杀。而且同一套起终点在不同时段命中的点位数本来就不同
 * （高峰限行点位参与/不参与运算），固定的里程阈值给不出对应的预算。
 *
 * 【两个条件缺一不可】
 *   · 只散不多（2 处、2 个簇）：两个动作就清完了，全量预算给得起，也可能真清干净；
 *   · 只多不散（8 处挤在一个簇）：一次布点最多 5 个途经点、同簇可连片覆盖，
 *     仍然有救，不该砍预算。
 * 两个都成立才是"每个动作只能啃掉一个簇、剩下的还在"，继续加预算边际收益趋近于零。
 *
 * 【取值来源】`AVOID_SPREAD_HITS = 8` 就是 navi 补路的总额度（`AVOID_LEGACY_MAX_PLANS`）：
 * 剩余点位数已经不少于"每个动作各清一个点"所需的动作数时，等于要求每次都满命中、
 * 且路上一个新点位都不许碰。实测支持这条线：剩余 10~13 处的两条 OD（15.5km / 20.7km）
 * 各试 3 套基准 × 8 次补路 × 2 轮，一次都没换来干净路线，一次失败花 20 秒；
 * 剩余 6 处以下的（7.8km / 8.6km）反而能降到 1~2 处。
 *
 * 【精简到什么程度】1 套基准（MapPage 侧限制）+ 2 次 navi 补路 + 不做方位探测 +
 * 不试步行通道。图搜索照常跑——它是几十毫秒的本地计算，是唯一不花网络时间的希望。
 *
 * 【完整预算没有取消】失败横幅上仍有"尝试自动绕行"入口，用户主动点时按
 * manualDetour 走全量预算。自动档求快，手动档求成功率。
 */
const AVOID_SPREAD_HITS: number = 8
const AVOID_SPREAD_CLUSTERS: number = 2
/** 精简预算下允许的 navi 补路次数：两簇各一次，再多就是重复试同一个位置 */
const AVOID_SPREAD_MAX_PLANS: number = 2
/**
 * 定向禁行重搜允许的最大点位数。
 *
 * 【为什么设上限】定向禁行是"把这几个点位设成禁区，再在图上搜一次"。
 * 禁 2~3 个点位时，路网还有充足腾挪空间，通常只多走一两百米就能绕过去；
 * 但禁 10 个以上就接近"全局硬禁"——城区路边到处是点位，禁得越多越接近无解，
 * 搜出来的要么是空结果、要么是一条绕出几公里的畸形路线，白白多花一次图搜索。
 * 取 6：覆盖"一条普通城区路线上剩几个点位没避开"的典型规模。
 */
const AVOID_TARGETED_BAN_MAX: number = 6
/**
 * 定向禁行重搜的候选数（Yen 的 K）。
 *
 * 取 2：这一搜的目标很明确——绕开点名的那几个点位。第一条候选通常就够了，
 * 多取一条是为了兜住"第一条是畸变路线被过滤掉"的情况。再往上加只是白评估。
 */
const AVOID_TARGETED_BAN_K: number = 2
/**
 * 定向禁行重搜结果的里程容忍度。
 *
 * 【为什么需要】禁行只是"把那几个点位设成禁区"，A* 仍按总代价选最便宜的路。
 * 如果这几个点位恰好压在唯一的通道上（比如必经的桥），搜出来的"干净路线"
 * 可能是绕出好几公里的另一条走廊。用户要的是"别被拍"，不是"绕半个城"——
 * 里程暴涨的干净路线比"经过 1 个点位"更糟。
 * 判据取两者中较小者：短路线按比例（多走 40% 以内），长路线按绝对值（多走 3km 以内）。
 * 短路线多走 40% 通常就是一两个路口；长路线 40% 会是十几公里，显然不能接受。
 */
const AVOID_TARGETED_MAX_EXTRA_RATIO: number = 0.4
const AVOID_TARGETED_MAX_EXTRA_M: number = 3000
/**
 * 普通候选（探针/布点轮）的里程预算：比基准路线最多多走多少。
 *
 * 【为什么必须有这条】原来候选是否"更好"只看命中数：少一台就换，多绕三公里也换。
 * 城区探针很容易问出 3~4 公里的候选（基准只有 2.3 公里），只要它恰好命中更少，
 * 交付出去就是"整条街绕出去"——实测回龙观那条 OD 上探针给出的正是 3247m / 4119m。
 * 用户明确否掉了这个方向：能避开就行，不是越绕越好。
 *
 * 比定向禁行那一轮（40% / 3000m）更严，因为这一轮问的是"贴着走的下一条路"，
 * 正常只该多走几十米。真正的远距离绕行留给后面定向禁行那一轮去权衡。
 */
const AVOID_NEAR_MAX_EXTRA_RATIO: number = 0.25
const AVOID_NEAR_MAX_EXTRA_M: number = 800
/**
 * 里程预算的绝对下限（米）。
 *
 * 【为什么要有下限】短途（几百米）按比例算出来的额度太小，
 * 500 米的路只给 125 米，等于"任何绕行都不许"，会误杀真正需要过桥/过街的方案。
 */
const AVOID_NEAR_MIN_EXTRA_M: number = 200
/**
 * 绕远档的里程上限（相对基准路线）。
 *
 * 【两档交付】常规预算内（AVOID_NEAR_MAX_EXTRA_*）避开的路线是默认方案；预算内没找到、
 * 但多走不超过该比例的，作为"绕远全避开"交付——它同样算已避开，只是绕得多。
 * 命中没清零的路线不属于任何一档（部分避开 = 规避失败）。
 *
 * 【为什么从 0.5 提到 1.0】里程不该决定"给不给"，只该决定"默认选哪条 + 怎么标注"。
 * 0.5 时一条已经全程避开的路线会因为多走 60% 被判失败，对外说"绕不开"——
 * 而实际是"能绕，只是要多走一段"，用户没法自己权衡。短途尤其吃亏：
 * 1 公里的行程绕远档只给 500m，而 A* 把躲一个点位定价成 1500m（COST_PER_CAMERA_HIT），
 * 连一次定价都买不起，于是短途几乎必然报失败。
 * 现在改成：算得出来就交付，面板如实写"多绕约 X%"，走不走由用户自己判断。
 * 真正的硬闸只剩畸变（checkRouteWarp）、固定途经点没经过、命中没清零，都与里程无关。
 *
 * 【上限仍然保留】不是替用户省钱，是挡 A* 的极端解：1500 的定价意味着
 * "躲 20 个点位值绕 30 公里"，那种解不该被自动选中。1.0 = 最多多走一倍。
 */
const AVOID_FAR_MAX_EXTRA_RATIO: number = 1.0

/**
 * 候选不够时"换算路策略"补种的策略位（navi.RouteParams.avoids）。
 *
 * 【4 = 最短距离】默认策略是最快，navi 会把你往主干道上引；换成最短距离，
 * 它会给出抄近路的走法——小巷、辅路、穿村路，正是"能从点位旁边挪开"的那类路。
 * 【16 = 避开拥堵】换的是走廊而不是车道，用来在主干道之外多拿一条完全不同的候选。
 *
 * 本地路网图只能用 navi 返回过的折线建（RoadNetworkEngine），所以这两个策略
 * 拿回来的折线等于"给图里补上了小路"。没有这一步，算法连小路的选项都没有。
 */
export const AVOID_VARIANT_POLICIES: Array<Array<number>> = [[4], [16]]
/** 补种候选的条数上限：再多只会让方案列表变长，不会提高命中率 */
const AVOID_VARIANT_MAX_ROUTES: number = 4
/**
 * 中间断言允许的命中数余量：候选命中数 ≤ 基准命中数 + 该余量才保留。
 *
 * 取 0：新候选的命中数不能比当前最好结果更差。放宽成 +1 会让
 * "比最好结果还多一个点位"的路线进入候选集，它不可能被后续布点救成更优，
 * 只会挤占 bestRoute 的位置、并触发一次无意义的图重搜。
 * 命中数持平的候选则由 RoutePrunePolicy.minClearM 决定是否值得留。
 */
const PRUNE_HIT_SLACK: number = 0
/**
 * 命中数持平时要求的最小净空（米）：低于它判为"弱候选"直接丢弃。
 *
 * 【必须从判定口径派生，不能写死】"净空够不够"的唯一标准是"车会不会进可拍区域"，
 * 也就是 CAPTURE_REACH_M=12。所以门槛只能是"判定口径 + 一点余量"，
 * 写死一个与口径无关的数就会两边打架：
 *   写 100 → 城区候选净空全是 4 米，全部剪光，bestRoute 永远停在基准图；
 *   写死 20（上一版，当时口径还是 18）→ 只比口径高 2 米，而贴边档探针本来只把
 *     路线外挪到 15~22 米，一半候选净空落在 18~20 之间被白白剪掉——"探了辅路却没用上"。
 * 取 reach + 4：明确"已经出圈"再算改善，又不至于把贴着辅路走的解剪掉。
 * 断言的职责是剪掉"比现状更烂的"，不是筛掉"不够好"的。
 */
const PRUNE_MIN_CLEAR_M: number =
  CameraDirectionEngine.captureReachM(undefined, 0) + 4
/** 束搜索在"条件变差但整体远离点位"时的容忍度。
 *  总软代价 = 剩余点位数 × AVOID_SOFT_PENALTY_PER_POINT + 每点惩罚和，
 *  只有总代价严格下降才被接受。相邻点位距离越近，惩罚越大，
 *  这样即使剩余点数一时没降，算法也能感知"正在往远处挪"，而不是原地打转。 */
const AVOID_SOFT_PENALTY_PER_POINT: number = 400
/** 单点距路线的惩罚上限（米）：避免一个极远点位把总代价拉爆、掩盖其它点位 */
const AVOID_SOFT_PENALTY_CAP_M: number = 200
/** 平行走廊模式的途经点沿簇跨度铺开间距（米） */
const AVOID_GROUP_SPACING_M: number = 2000
/** 单簇铺开间距的自适应下限（米）：AVOID_GROUP_SPACING_M=2000 是按"几公里长的簇"设计的，
 *  而城区短行程实测簇跨度只有 60~430 米（日志 421m / 407m / 73m / 59m），
 *  按 2000 除下来永远是 1 个途经点——navi 只被要求"经过这一个点"，
 *  该点前后的路段照旧沿着原路线走，于是路线整体贴线（实测 clear=1~4m），
 *  永远达不到模式的 minClearM。改为把跨度切成不超过该长度的等分，
 *  让整段被压到同一侧走廊上，而不是一个点出去又回来。 */
const AVOID_GROUP_SPACING_MIN_M: number = 260
/** 平行走廊模式单簇最多铺开的途经点数（navi 途经点总上限 5） */
const AVOID_MAX_WAYPOINTS_PER_GROUP: number = 4
/** 偏移方向扫描角度（度，相对"正垂直偏移"，正值为朝行进方向倾斜，负值为朝来路方向倾斜）：
 *  城区里垂直方向常常落在小区内部/公园/水面上，navi 落地时只能用小路接，反而更慢更密；
 *  原来只补试一个 36.87° 斜向，角度不合适就整侧放弃——"明明能避开却报失败"的主因之一。
 *  这里按 0° → 25° → 45° → 70° 逐级倾斜扫描（越往后越接近沿路方向），
 *  第一个净空达标的方向即采用；都不达标时取净空最大的方向。
 *
 *  【为什么还要往后方倾斜（负角度）】某些点位的绕法要求"先退回去再横穿"，而不是
 *  "往前走一点再横穿"：实测育知路 → 育知西路那条能避开的路线是
 *  「育知路向南 → 同成街向西 → 育知西路向北」，起点就在摄像头南侧，
 *  必须先往南（＝往行进反方向）退出去，再往西。只试正角度永远造不出这种走向。
 *  负角度只是"多给一个方向"，是否真的更好仍由净空与重规划结果判定。 */
const AVOID_SWEEP_ANGLES_BUMP: number[] = [0, 25, 45, 70, -35, -60]
/** 走廊模式角度档：走廊要"平行"才有意义，倾斜角度不必太大 */
const AVOID_SWEEP_ANGLES_SPREAD: number[] = [0, 25, 45, -35]
/**
 * 探针吸附预筛：吸附点距基准路线小于该值 → 又吸回要离开的那条路，问了也白问。
 *
 * 取 25，与 WAYPOINT_ACCEPT_M 同源：那是"途经点算不算真的经过"的口径，
 * 比它更近就说明探针落在原路上。
 */
const PROBE_SNAP_SAME_ROAD_M: number = 25
/**
 * 探针吸附预筛：吸附位移超过该值 → 探针指向的是空地，附近没有可走的路。
 *
 * 取 400 是因为簇探针本身就摆在距点位 PROBE_SIDE_M=240 米处，正常吸附位移
 * 就在 240 米上下；超过 400 意味着连"吸回原路"都不够解释，只能是空指向。
 * 阈值放宽不放严：筛错了比不筛更糟（丢掉一个本来能探出新路的点）。
 */
const PROBE_SNAP_MAX_M: number = 400
/**
 * 探针吸附预筛：与已保留探针的吸附点相距小于该值 → 视为同一个位置，丢弃。
 *
 * 【为什么要去重】探针目标是"按轮展开"的（每轮每簇一档，见 planClusterBearings），
 * 同一簇同侧的多档常常被吸附到同一处，问几遍 navi 得到的是同一个答案。
 * 实测 28.6km 那条 OD：#1 与 #16 都在南礼士路、只差 34m，两次返回的 hits 都是 24；
 * 15.5km 那条 #1/#10/#19/#22 四次落在 40.0154,116.349 同一处。
 * 探测预算全被重复消耗掉了。
 *
 * 【为什么不用 roadId 去重】试过，不行：navi 的 roadId 是**路段级**而不是道路级，
 * 同一条路的相邻路段 roadId 不同。实测 #1 与 #16 是同一条路的同一个位置，
 * roadId 却不相等，按 roadId 判重等于没判。距离才是这层判定的正确依据。
 *
 * 取 80：同簇不同档的吸附点实测相距 34~47 米，80 能吃掉；
 * 相邻两个簇的探针通常隔 200 米以上（簇本身就有间距），不会被误伤。
 */
const PROBE_SNAP_DUP_M: number = 80

// ==============================
// 失败红圈绘制参数（仅用于"哪里没避开"的视觉提示）
// ==============================
/**
 * 红圈半径下限（米）。
 *
 * 【为什么从 60 收到 22】原来半径按"该点位离路线多远 + 大余量"放大（下限 60、
 * 上限 160），一个 66 米开外的设备能画出 106 米的圈，把整条路线罩在里面——
 * 用户看到的就是"路线明明在圈里，凭什么说没避开"，观感自相矛盾。
 * 红圈是"哪个设备没避开"的定位提示，只该圈住设备本体，不该罩住路段。
 */
const AVOID_FAIL_CIRCLE_MIN_M: number = 22
/** 红圈半径上限（米）：单点圈不该大过这个值 */
const AVOID_FAIL_CIRCLE_MAX_M: number = 34
/** 红圈在该点位本体之外再留的余量（米） */
const AVOID_FAIL_CIRCLE_PAD_M: number = 8
/** 红圈总数上限：城区长路线可能有很多点位，圈太多反而糊成一片 */
const AVOID_FAIL_CLUSTER_LIMIT: number = 12
/**
 * 相邻失败点位的合并阈值（米）。
 *
 * 【为什么只并"贴着"的几个】同一路口的多向设备位置常常只差 20~60 米，
 * 中比例尺下这些圈/徽标几乎完全重合，叠出来是一团颜色而不是"几个失败点"。
 * 阈值刻意取小（45m）：它只吃掉"本来就是同一个位置"的重复，不做早期那种
 * 按弧长并簇（半径顶到 450 米、罩住对面无关设备）的合并。
 */
const AVOID_FAIL_MARK_MERGE_M: number = 45

/** 单条规划路线（已换算成本应用展示所需的字段） */
export interface RoutePlanItem {
  /** 全程距离（米），由 steps 距离求和 */
  distanceMeters: number
  /** 全程时长（秒），由 steps 时长求和 */
  durationSeconds: number
  /** 路线折线（底图坐标系，可直接上图） */
  polyline: Array<mapCommon.LatLng>
  /** 途经红绿灯数（来源未提供时为 -1） */
  trafficLightCount: number
  /** 目的地是否在限行区域 */
  destinationRestricted: boolean
  /** 路线阈值范围内途经摄像头总数（-1 = 尚未比对） */
  cameraCount: number
  /** 是否为自动规避路线（经绕行途经点重规划生成） */
  isAvoiding: boolean
  /** 曾交付过规避失败路线（历史字段，当前口径下不会为 true：失败路线不进列表） */
  avoidFailed: boolean
  /** 相对基准（最快）路线少途经的在拍点位数（仅规避路线有意义） */
  avoidedCount: number
  /** 这条路线自己还剩几处在拍点位（交付判据口径，0 = 真避开）。
   *  与 avoidedCount 不同：avoidsCount 是"比基准少了几处"，这里是"自己还剩几处"。
   *  只有 remainingActiveCameras === 0 才算规避成功。 */
  remainingActiveCameras: number
  /** 规避结果相对基准路线的里程/时长，仅用于结果解释。 */
  baselineDistanceMeters?: number
  baselineDurationSeconds?: number
  /** 已执行交付验证的方案保留结论，零点位不能覆盖其他交付失败。 */
  deliveryVerified?: boolean
  /** 分段路名与转向（按 navi 返回的 roads 顺序）。
   *  用途一：日志诊断"这条路线实际走了哪几条路"——同成街那种绕法能不能算出来，
   *          看路名序列一目了然，不必对着折线坐标猜。
   *  用途二：找路口。规避需要把车引到另一条路上，关键落点是"摄像头之前的那个路口"，
   *          而路口就在一段路的起点/终点处（road.startLocation/endLocation）。 */
  roadSegments?: Array<RouteSegment>
}

/** 一段路：路名 + 走向 + 该段起终点（路口位置） */
export interface RouteSegment {
  /** 路名（navi 未提供时为空串） */
  name: string
  /** 转向动作（如"直行""左转"，navi 未提供时为空串） */
  action: string
  /** 该段起点（上一个路口） */
  start: mapCommon.LatLng
  /** 该段终点（下一个路口） */
  end: mapCommon.LatLng
}

/** 规划结果 */
export interface RoutePlanResult {
  /** 服务是否成功返回（即使 0 条路线也算成功响应） */
  serviceOk: boolean
  /** 规划出的方案（serviceOk 且有可用方案时非空） */
  routes: Array<RoutePlanItem>
  /** 失败或空结果时给用户看的说明 */
  message: string
}

/** 比对出的途经摄像头 */
export interface MatchedCamera {
  /** 点位完整数据 */
  data: MapMarkerData
  /** 距路线折线的最近距离（米） */
  distanceMeters: number
  /** 对齐后的底图坐标（比对所用的坐标，规避算法复用） */
  alignedPosition: mapCommon.LatLng
}

/** 供比对用的摄像头候选（对齐后的底图坐标；对齐失败为 null，如实跳过） */
export interface CameraCandidate {
  data: MapMarkerData
  aligned: mapCommon.LatLng | null
}

/** 折线命中信息：最近点位置、从折线起点起的近似弧长（米）、命中段行进方向单位向量（东/北分量） */
export interface RouteHit {
  point: mapCommon.LatLng
  arclenM: number
  dirEast: number
  dirNorth: number
  /** 摄像头本体坐标（对齐后）：红圈半径要量到它，不能量折线上的投影点 */
  camera: mapCommon.LatLng
  /** 摄像头到路线的实际距离（米） */
  cameraOffsetM: number
  /** 摄像头抓拍方向（"北向南"/"东南向西北"/"双向"）；无法解析为 undefined */
  captureDirection: string | undefined
  /**
   * 命中点 → 摄像头本体 的单位向量（东/北分量）。
   * 仅用于诊断日志，不参与 CameraDirectionEngine 的方向命中判定。
   */
  toCamEast: number
  toCamNorth: number
}

/** 规避算法的绕行组：沿线相邻的在拍点位命中集合 + 组中心（弧长中位数元素）命中 */
interface AvoidGroup {
  hits: Array<RouteHit>
  center: RouteHit
}

/** 一次绕行策略（轮次 × 侧 × 偏移方向）生成的途经点及其"干净程度"。
 *  clearM 是这批途经点里最小的"距最近在拍点位"距离：它够大才说明绕行真的绕开了，
 *  光"生成出了途经点"不代表能躲开摄像头。 */
interface AvoidStrategy {
  /** 偏移方向（1 左 / -1 右） */
  side: number
  /** 是否为平行走廊形态 */
  spread: boolean
  /** 偏移方向相对"正垂直"的倾角（度，0 = 纯垂直，正值朝行进方向倾斜） */
  angleDeg: number
  waypoints: Array<mapCommon.LatLng>
  /** 途经点净空最小值（米）；无途经点为 0 */
  clearM: number
  /** 命中该路线的在拍簇总数（覆盖率分母） */
  groupTotal: number
  /** 真正生成了途经点的簇数（覆盖率分子） */
  groupCovered: number
}

/** 一次几何遍历同时得到的路线评估指标。
 *  原来对同一条折线要分三趟各扫一遍池子（交付口径剩余数、宽松口径数、净空距离），
 *  现在一趟全出，候选评估的几何开销降到约三分之一。 */
interface RouteAvoidMetrics {
  /** 交付口径：路线自身还剩几处相关在拍点位（唯一交付判据，与红圈/徽标同口径） */
  remaining: number
  /** 宽松口径（AVOID_SCORE_THRESHOLD_M）：搜索用相关在拍点位数（只决定"往哪找"，不判成败） */
  activeWide: number
  /** 路线净空（米）：离最近相关在拍点位的最小距离，封顶 AVOID_CLEAR_MAX_RADIUS_M；
   *  计算范围内没有相关点位时为 Number.MAX_VALUE */
  nearestClearM: number
  /** 连续软代价：每个相关点位按"离路线多近"累加惩罚，越近罚得越重。
   *  remaining 是整数计数，大量路线并列在同一个值上，搜索没有梯度；
   *  软代价提供"同一剩余点数下谁更远离"的连续信号，只用于束搜索排序，
   *  不参与成败判定（判成败仍只看 remaining 与 nearestClearM）。 */
  softCost: number
}

/** 折线的经纬度包围盒（点位粗筛用） */
interface PolylineBBox {
  minLat: number
  maxLat: number
  minLon: number
  maxLon: number
}

/** 近端途经点候选 + 预计算净空（排序比较器里不再反复全池扫描） */
interface NearEndCandidate {
  point: mapCommon.LatLng
  clearM: number
}

/** 串联绕行的单侧候选：点 + 预计算净空 + 侧向（净空好的先试） */
interface ChainSideCandidate {
  /** 该侧要追加的途经点（单点案例长度 1，整簇铺开时多个） */
  points: Array<mapCommon.LatLng>
  /** 这些途经点里最差的净空（米）：排序用，保证整体质量 */
  clearM: number
  side: number
}

/** 束搜索里的一个候选分支：路线 + 生成它的途经点 + 连续软代价。
 *  软代价用来在"剩余点数并列"时区分"谁更远离点位"，避免整数计数形成的平台。 */
interface AvoidBeamEntry {
  route: RoutePlanItem
  waypoints: Array<mapCommon.LatLng>
  remaining: number
  activeWide: number
  clearM: number
  softCost: number
}

/** 规避失败时仍无法避开的一个在拍点位（地图红圈标出"哪里失败"） */
export interface AvoidFailedCluster {
  /** 点位本体坐标（底图坐标系） */
  center: mapCommon.LatLng
  /** 圈内点位数：一个点位一个圈，恒为 1 */
  cameraCount: number
  /** 红圈半径（米）：该点位到路线的偏移 + 余量，上下限见 AVOID_FAIL_CIRCLE_* */
  radiusM: number
}

/** 自动规避结果的机器可读原因，页面文案只做展示层转换。 */
export enum RouteFailureReason {
  NONE = 'none',
  NO_SAFE_ROUTE = 'no_safe_route',
  REMAINING_CAMERA_RISK = 'remaining_camera_risk',
  WAYPOINT_REJECTED = 'waypoint_rejected',
  SEARCH_TRUNCATED = 'search_truncated',
  DEGRADED_COMPLEX_ROUTE = 'degraded_complex_route',
  INVALID_ROUTE = 'invalid_route'
}

/** 自动规避的最终交付结果：无论成败都给出可展示的结论 */
export interface AvoidPlanOutcome {
  /** 规避成功的路线；规避失败为 null（失败的绕线不进方案列表，只用红圈标出位置） */
  route: RoutePlanItem | null
  /**
   * 本轮真正被评估的那条路线（bestRoute）。
   * 失败时 route 为 null，上层要报"还有几处没避开"、要画红圈，必须用这条而不是
   * 自己另挑一条基准方案——failedClusters 就是按它算的，混用会圈到另一条路线的点位。
   * 恒非 null（基准路线本身也是候选）。
   */
  evaluatedRoute?: RoutePlanItem
  /** 是否真正避开 */
  success: boolean
  /** 基准（最快）路线在拍点位数 */
  baseActiveCount: number
  /** 最优尝试路线在拍点位数 */
  routeActiveCount: number
  /** 最优尝试用到的途经点 */
  waypoints: Array<mapCommon.LatLng>
  /** 基准路线上没避开的在拍点位簇（success 时为空；失败时供红圈标出"哪里没避开"） */
  failedClusters: Array<AvoidFailedCluster>
  /** 本次使用的规划模式值（safe / normal / aggressive） */
  mode: string
  /** 本次模式下路线离最近在拍点位的最小距离（米）：没达成 minClearM 就不算成功 */
  minClearM: number
  /** 本次模式要求的净空下限（米） */
  requiredClearM: number
  /** 最终验证结果（统一验收入口产出，上层据此判成败） */
  validation?: RouteValidationResult
  /** 为避免主线程冻结而未执行自动绕行的原因；有值时页面应如实展示基础方案 */
  degradedReason?: string
  /** 复杂路线是否允许用户主动发起一次受限绕行 */
  manualDetourAvailable?: boolean
  /** 是否为"绕远全避开"：全程避开，但多走的里程超出常规预算（上限见 AVOID_FAR_MAX_EXTRA_RATIO） */
  farDetour?: boolean
  /** 比基准路线多走的里程比例（0.5 = 多走一半）；farDetour 为 true 时有值 */
  extraRatio?: number
  /** 失败原因；成功结果为 NONE 或省略。 */
  failureReason?: RouteFailureReason
}

/**
 * 一条路线的点位结论（一次扫描产出，见 RouteService.summarizeRoute）。
 *
 * 页面"途经拍摄点"徽标、自动规避的精简预算判据、失败红圈三处要的都是同一批
 * 命中点位，只是聚合方式不同。分开调会把同一条路线扫三四遍——
 * 38km 路线 × 6300 点位一遍就是 500ms，叠加起来就是主线程 6 秒冻结。
 */
export interface RouteCameraSummary {
  /** 与 hits 同一次判定生成的清单，保留道路分段和点位状态口径。 */
  matchedCameras: Array<MatchedCamera>
  /** 会被拍到的在拍点位（按弧长升序）。同一条路线的红圈、徽标、精简预算都从它派生 */
  hits: Array<RouteHit>
  /** 会被拍到的在拍点位数（= hits.length，与 countRemainingActiveOnRoute 同口径） */
  count: number
  /** 命中点位分成的簇数（自动规避"精简预算"判据用） */
  clusterCount: number
  /** 折线总长（米），避免调用方再算一遍 */
  polylineLength: number
}

export class RouteService {
  // 仅缓存同一轮、同一有序途经点请求的成功结果。交付时会改写路线标记，需隔离副本。
  private async planFill(round: AvoidRound, context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, via: Array<mapCommon.LatLng>): Promise<RoutePlanResult> {
    const key: string = JSON.stringify([origin, destination].concat(via))
    const prior = round.fills.get(key)
    if (prior !== undefined) {
      round.fillReuse++
      return RouteService.copyFill(prior)
    }
    const result = await this.planDrivingRoute(context, origin, destination, via)
    if (result.serviceOk && result.routes.length > 0 && round.fills.size < 16) {
      round.fills.set(key, RouteService.copyFill(result))
    }
    return result
  }

  private static copyFill(plan: RoutePlanResult): RoutePlanResult {
    const routes: Array<RoutePlanItem> = []
    for (let i = 0; i < plan.routes.length; i++) {
      const r = plan.routes[i]
      routes.push({ distanceMeters: r.distanceMeters, durationSeconds: r.durationSeconds,
        polyline: r.polyline, roadSegments: r.roadSegments, trafficLightCount: r.trafficLightCount,
        destinationRestricted: r.destinationRestricted, cameraCount: r.cameraCount,
        isAvoiding: r.isAvoiding, avoidFailed: r.avoidFailed, avoidedCount: r.avoidedCount,
        remainingActiveCameras: r.remainingActiveCameras })
    }
    return { serviceOk: plan.serviceOk, message: plan.message, routes: routes }
  }

  /**
   * 驾车路线规划（起终点必须已是底图坐标系）。
   * 短中距离保留多方案，长距离只取单条基础方案，兼顾规避成功率与响应性。
   * 途经拍摄点按统一口径评估并在面板/红圈中展示；失败/空结果如实返回 message。
   */
  async planDrivingRoute(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, viaWaypoints?: Array<mapCommon.LatLng>,
    avoids?: Array<number>): Promise<RoutePlanResult> {
    const params: navi.DrivingRouteParams = {
      origins: [
        {
          latitude: origin.latitude,
          longitude: origin.longitude
        }
      ],
      destination: {
        latitude: destination.latitude,
        longitude: destination.longitude
      },
      language: 'zh_CN',
      // 短中距离保留多方案搜索能力，避免误伤原本能规避成功的路线；
      // 长距离只取基础方案，复杂绕行再由用户手动触发。
      alternatives: distanceBetweenM(origin, destination) <= AUTO_DETOUR_MAX_DISTANCE_M
    }
    // 算路策略位（navi.RouteParams.avoids）：0 最快 / 4 最短距离 / 16 避开拥堵 / 64 智能。
    // 不传 = 最快，返回的候选基本都是主干道；传 4 时 navi 会给出抄近路的走法，
    // 小巷、辅路这类"能绕开点位的小路"才会出现在折线里（见 planVariantRoutes）。
    if (avoids !== undefined && avoids.length > 0) {
      params.avoids = avoids
    }
    if (viaWaypoints !== undefined && viaWaypoints.length > 0) {
      params.waypoints = viaWaypoints
      params.isViaType = true
      // 途经点回传校验：navi 是否真的收到了这些点、规划出的路线是否真的经过了它们。
      // 曾经出现"布点净空 448m 但返回路线净空 0m 且长度与基准几乎相同"的情况——
      // 说明途经点被静默忽略，而日志里看不出来。这行把入参逐一打出来便于对照。
      let wptText: string = ''
      for (let w = 0; w < viaWaypoints.length; w++) {
        wptText += (w > 0 ? ' | ' : '') + viaWaypoints[w].latitude.toFixed(6)
          + ',' + viaWaypoints[w].longitude.toFixed(6)
      }
      logi('planDrivingRoute with ' + viaWaypoints.length + ' waypoint(s), isViaType=true: ' + wptText)
    }
    try {
      const result: navi.RouteResult = await navi.getDrivingRoutes(context, params)
      const items: Array<RoutePlanItem> = []
      // 长距离（外地→北京）或边界场景下，navi 可能返回 routes/steps 为 undefined
      // 的骨架响应；逐字段判空防止 TypeError 崩溃（catch 块只接 BusinessError，
      // JS 层的 TypeError 会冒泡到顶层变成闪退）。
      const routes: Array<navi.Route> = (result !== undefined && result !== null
        && result.routes !== undefined && result.routes !== null)
        ? result.routes : []
      for (let i = 0; i < routes.length; i++) {
        const route: navi.Route = routes[i]
        if (route === undefined || route === null) {
          logi('skip route ' + i + ': route is null')
          continue
        }
        const polyline: Array<mapCommon.LatLng> = route.overviewPolyline !== undefined
          && route.overviewPolyline !== null
          ? route.overviewPolyline : []
        if (polyline.length < 2) {
          // 没有折线的方案画不出来，跳过并如实记日志
          logi('skip route ' + i + ': no overviewPolyline')
          continue
        }
        // 【途经点回传校验】navi 对途经点的处理是"经过这附近的路"，
        // 遇到路网里没有对应几何的坐标（比如我们按法向算出来的 22 米点、
        // 或用户点在小路上的点），它会**静默吸附回最近的主路**，
        // 返回一条根本不经过该点的折线，接口却是 success。
        // 结果就是"加了途经点等于没加"——上面那行入参日志看不出任何异常。
        // 这里逐点算折线到途经点的最近距离，超过 WAYPOINT_ACCEPT_M 就明确报出来，
        // 免得再靠"净空没变"这种现象去反推。
        if (viaWaypoints !== undefined && viaWaypoints.length > 0) {
          let wptMissText: string = ''
          let missedCount: number = 0
          for (let w = 0; w < viaWaypoints.length; w++) {
            const near: RouteHit | null = RouteService.closestOnPolyline(
              viaWaypoints[w], polyline, viaWaypoints[w], undefined, undefined)
            const missM: number = near === null ? Number.MAX_VALUE : near.cameraOffsetM
            if (missM > WAYPOINT_ACCEPT_M) {
              missedCount++
              if (wptMissText.length === 0) {
                wptMissText = 'waypoint ' + w + ' off by ' + Math.round(missM) + 'm'
              }
            }
          }
          if (missedCount > 0) {
            logi('route ' + i + ' IGNORED ' + missedCount + '/' + viaWaypoints.length
              + ' waypoint(s): ' + wptMissText + ' (navi snapped back to nearest road)')
          }
        }
        let distanceMeters: number = 0
        let durationSeconds: number = 0
        // 分段路名：navi 的 steps[].roads[] 才有 roadName 与路口坐标，
        // 只解析 steps 求和距离/时长是不够的——绕行要"在正确路口拐弯"，
        // 必须知道每段走的是哪条路、段起终点（＝路口）在哪。
        const segments: Array<RouteSegment> = []
        const steps: Array<navi.RouteStep> = (route.steps !== undefined && route.steps !== null)
          ? route.steps : []
        for (let s = 0; s < steps.length; s++) {
          const step: navi.RouteStep = steps[s]
          if (step === undefined || step === null) {
            continue
          }
          distanceMeters += step.distance !== undefined ? step.distance : 0
          durationSeconds += step.duration !== undefined ? step.duration : 0
          if (step.roads === undefined || step.roads === null) {
            continue
          }
          for (let k = 0; k < step.roads.length; k++) {
            const rd: navi.RouteRoad = step.roads[k]
            if (rd === undefined || rd === null) {
              continue
            }
            const nm: string = rd.roadName !== undefined ? rd.roadName : ''
            const act: string = rd.action !== undefined ? rd.action : ''
            // 无名路段（匝道、内部道路）也保留：它的起终点仍是真实路口的锚点
            segments.push({
              name: nm, action: act,
              start: rd.startLocation, end: rd.endLocation
            })
          }
        }
        items.push({
          distanceMeters: distanceMeters,
          durationSeconds: durationSeconds,
          polyline: polyline,
          trafficLightCount: route.trafficLightCount !== undefined ? route.trafficLightCount : -1,
          destinationRestricted: route.isDestinationInRestrictedArea === true,
          cameraCount: -1,
          isAvoiding: false,
          avoidFailed: false,
          avoidedCount: 0,
          remainingActiveCameras: -1,
          roadSegments: segments
        })
        // 路名序列：诊断"到底走了哪几条路"。同成街那种绕法能不能被算出来，
        // 看这行比对着折线坐标猜要快得多。
        // 同时打出前 300 米的方向（南/北），用来判断"从起点出来到底往哪边走"——
        // 首段路名都是「育知路」时，仅看名字分不出是往北还是往南。
        let roadTrace: string = ''
        for (let k = 0; k < segments.length; k++) {
          if (segments[k].name.length === 0) {
            continue
          }
          if (roadTrace.length > 0) {
            roadTrace += ' > '
          }
          roadTrace += segments[k].name
        }
        let headDir: string = ''
        if (polyline.length >= 2) {
          const probeIdx: number = Math.min(polyline.length - 1, 12)
          const dnM: number = (polyline[probeIdx].latitude - polyline[0].latitude)
            * DEG_TO_RAD * EARTH_RADIUS_M
          const deM: number = (polyline[probeIdx].longitude - polyline[0].longitude)
            * Math.cos(polyline[0].latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
          const nsLabel: string = dnM > 40 ? '北' : (dnM < -40 ? '南' : '')
          const ewLabel: string = deM > 40 ? '东' : (deM < -40 ? '西' : '')
          headDir = ', 首段朝' + nsLabel + ewLabel
            + '(N' + Math.round(dnM) + ',E' + Math.round(deM) + ')'
        }
        logi('route[' + i + '] roads: ' + Math.round(distanceMeters) + 'm, '
          + (roadTrace.length > 0 ? roadTrace : '(无名)') + headDir)
      }
      // navi 常对同一个终点给出"最后一段进出辅路 / 终点吸附点不同"的近似方案：
      // 里程、时长几乎一致，全览视图下两条线基本重合，并排两张卡用户完全看不出区别，
      // 反而以为是重复 bug。这里按"里程差 ≤3% 且时长差 ≤90 秒"判定为同一方案，
      // 只保留先出现的那条（navi 按最优排序，第一条即最快）。
      //
      // 【为什么不按折线几何判重】两条近似方案的折线点数往往不同（吸附点差几百米），
      // 逐点比对成本高且阈值难调；里程+时长在"几乎重合"的情况下必然同时接近，
      // 用它做粗判足够，也不会误合并"里程接近但走的是完全不同走廊"的方案
      // （那种情况时长通常差很多，会被第二道条件拦住）。
      const deduped: Array<RoutePlanItem> = []
      for (let i = 0; i < items.length; i++) {
        let isDup: boolean = false
        for (let j = 0; j < deduped.length; j++) {
          if (RouteService.isNearSameRoute(items[i], deduped[j])) {
            isDup = true
            break
          }
        }
        if (isDup) {
          logi('dedupe route ' + i + ': ' + Math.round(items[i].distanceMeters) + 'm/'
            + Math.round(items[i].durationSeconds) + 's is near-same as an earlier one')
          continue
        }
        deduped.push(items[i])
      }
      logi('planDrivingRoute ok: ' + deduped.length + ' route(s)'
        + (deduped.length !== items.length ? ' (deduped ' + items.length + ')' : ''))
      return {
        serviceOk: true,
        routes: deduped,
        message: deduped.length > 0 ? '' : '两地之间没有规划出可用的驾车路线'
      }
    } catch (err) {
      // 异常兜底：navi 返回结构异常（routes/steps 缺字段）时是 TypeError，
      // 不是 BusinessError，直接访问 e.code/e.message 会拿到 undefined。
      // 用 String(err) 全量打印，既覆盖 BusinessError 也覆盖 TypeError/RangeError。
      const errText: string = String(err)
      loge('getDrivingRoutes failed: ' + errText)
      const e = err as BusinessError
      const isBiz: boolean = e !== null && typeof e === 'object'
        && typeof e.code === 'number' && typeof e.message === 'string'
      return {
        serviceOk: false,
        routes: [],
        message: isBiz ? planErrorMessage(e) : '路径规划异常（' + errText + '）'
      }
    }
  }

  /**
   * 换算路策略再要一批候选路线（只用于"默认策略拿不到干净路线"时补种子）。
   *
   * 【为什么必须这么做】本地路网图是用"navi 返回过的折线"反向建的（见 RoadNetworkEngine），
   * **navi 没走过的路，图上就不存在**。而默认策略（avoids 不传 = 最快）返回的候选
   * 基本都走主干道——小巷、辅路这些"能绕开点位的路"根本进不了图，
   * 于是"钻小路躲摄像头"这件事算法连选项都没有，不是它不愿意选。
   *
   * 换一次「最短距离」（avoids=[4]）navi 就会给出抄近路的走法，那些折线进了图，
   * 图搜索才第一次拥有"小路"这个选项。多策略并发请求，总耗时约等于一次算路。
   *
   * @param policies 策略位数组的数组，例如 [[4], [64]]
   * @param viaWaypoints 用户固定途经点；换策略只是换偏好，不能把这些点丢掉
   */
  async planVariantRoutes(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, policies: Array<Array<number>>,
    viaWaypoints?: Array<mapCommon.LatLng>): Promise<Array<RoutePlanItem>> {
    if (policies.length === 0) {
      return []
    }
    const t0: number = Date.now()
    const tasks: Array<Promise<RoutePlanResult>> = []
    for (let i = 0; i < policies.length; i++) {
      tasks.push(this.planDrivingRoute(context, origin, destination, viaWaypoints, policies[i]))
    }
    const out: Array<RoutePlanItem> = []
    try {
      const results: Array<RoutePlanResult> = await Promise.all(tasks)
      for (let i = 0; i < results.length; i++) {
        const r: RoutePlanResult = results[i]
        if (!r.serviceOk) {
          logi('variant policy [' + policies[i].join(',') + '] failed: ' + r.message)
          continue
        }
        for (let k = 0; k < r.routes.length; k++) {
          out.push(r.routes[k])
        }
      }
    } catch (err) {
      loge('planVariantRoutes failed: ' + String(err))
      return []
    }
    logi('planVariantRoutes: policies=' + policies.length + ' routes=' + out.length
      + ', ' + (Date.now() - t0) + 'ms')
    return out
  }

  /**
   * 从补种候选里挑出"现有方案没有的新走廊"。
   *
   * 判重两道：①里程+时长近似（同一方案的细微差别）②折线签名相同（同一条线）。
   * 只留前 maxNew 条，按里程升序——短的那条更可能真的绕得回来。
   */
  static pickNewVariants(existing: Array<RoutePlanItem>,
    candidates: Array<RoutePlanItem>, maxNew: number): Array<RoutePlanItem> {
    const kept: Array<RoutePlanItem> = []
    const sigs: Array<string> = []
    for (let i = 0; i < existing.length; i++) {
      sigs.push(RouteService.polylineSigOf(existing[i].polyline))
    }
    for (let i = 0; i < candidates.length; i++) {
      const cand: RoutePlanItem = candidates[i]
      if (cand.polyline.length < 2) {
        continue
      }
      let dup: boolean = false
      const candSig: string = RouteService.polylineSigOf(cand.polyline)
      for (let j = 0; j < existing.length; j++) {
        if (RouteService.isNearSameRoute(cand, existing[j]) || candSig === sigs[j]) {
          dup = true
          break
        }
      }
      if (dup) {
        continue
      }
      for (let j = 0; j < kept.length; j++) {
        if (RouteService.isNearSameRoute(cand, kept[j])) {
          dup = true
          break
        }
      }
      if (dup) {
        continue
      }
      kept.push(cand)
    }
    kept.sort((a: RoutePlanItem, b: RoutePlanItem): number => a.distanceMeters - b.distanceMeters)
    return kept.length > maxNew ? kept.slice(0, maxNew) : kept
  }

  /** 补种候选的条数上限（对外只读，页面据此截断） */
  static variantMaxRoutes(): number {
    return AVOID_VARIANT_MAX_ROUTES
  }

  /**
   * 找出与路线相关、且落在该点位可拍区域内的摄像头点位。
   *
   * 【口径必须与判定一致】早先这里只做纯距离比对（`pointToPolylineDistanceM <= thresholdM`），
   * 不看拍向、不看镜头前方——于是出现"卡片说经过 3 台、红圈一个都没有"，
   * 用户看到的就是"路过摄像头却报成功"。现在走 closestOnPolyline + isDirectionRelevant，
   * 与红圈、徽标、交付判据同一个函数，三处数字不可能再对不上。
   *
   * 结果按距离升序；只返"会被拍到"的——与红圈/徽标/交付判据同一个判定入口。
   */
  static matchCamerasOnRoute(polyline: Array<mapCommon.LatLng>,
    candidates: Array<CameraCandidate>, thresholdM: number,
    roadSegments?: Array<RouteSegment>): Array<MatchedCamera> {
    const matched: Array<MatchedCamera> = []
    const route: RoutePlanItem = RouteService.wrapPolyline(polyline)
    route.roadSegments = roadSegments
    RouteService.collectHits(route, candidates, thresholdM, matched)
    matched.sort((x: MatchedCamera, y: MatchedCamera): number => x.distanceMeters - y.distanceMeters)
    return matched
  }


  /**
   * 自动规避在拍点位（新架构：图搜索优先 + navi 补路兜底）。
   *
   * 【这一版做了什么改变】
   * 旧方案是"布途经点 → 让 navi 重算 → 看结果"的黑盒试探，18 次预算也就探
   * 十几个点，而且每次重规划 2~4 秒。新方案先用本轮 navi 返回的折线建一张
   * 局部有向路网图，在图上跑 Yen K-最短路径直接搜索候选——一次能评估几十条
   * 走法，几十毫秒出结果。
   *
   * 三级递进（详见各段注释）：
   *   ① 图上搜索：局部路网上直接找"不经过摄像头"的走法；
   *   ② navi 补路：图上没有干净解时，布途经点让 navi 补出图上缺失的路，
   *      把返回的折线并入图后重搜；
   *   ③ 诚实失败：都不行就判失败，红圈标出仍会经过的点位。
   *
   * 【交付判据没有变，也不允许变】
   * 路线自己只剩 0 处"会被拍到"的点位（交付判据口径 + 拍向相关）才算成功。
   * 时长、净空都只是偏好：只要不经过摄像头就算成功，快慢只影响排序。
   * 唯一额外的硬条件仍是"里程畸变"——途经点落进小区院子导致路线穿院绕圈时，
   * 即使不经过摄像头也不交付（用户看到的是"为什么走到小区里"）。
   *
   * 固定途经点（用户长按添加）语义不变：每次重规划都带上，绕行布点只用剩余名额。
   */
  /** 历史成功路线转建图源；remaining=-1 表示尚未按本轮点位评估，绝不冒充干净候选。 */
  private static learnedToPlanItem(learned: LearnedRoute): RoutePlanItem {
    const segments: Array<RouteSegment> = []
    for (let i = 0; i < learned.segments.length; i++) {
      segments.push({
        name: learned.segments[i].name,
        action: '',
        start: learned.segments[i].start,
        end: learned.segments[i].end
      })
    }
    const lengthM: number = learned.distanceMeters > 0 ? learned.distanceMeters
      : RouteService.polylineLengthM(learned.polyline)
    return {
      distanceMeters: Math.round(lengthM),
      durationSeconds: learned.durationSeconds > 0 ? Math.round(learned.durationSeconds)
        : Math.round(lengthM / 8),
      polyline: learned.polyline,
      trafficLightCount: -1,
      destinationRestricted: false,
      cameraCount: -1,
      isAvoiding: true,
      avoidFailed: false,
      avoidedCount: 0,
      remainingActiveCameras: -1,
      roadSegments: segments
    }
  }

  async planCameraAvoidingRoute(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, base: RoutePlanItem,
    pool: Array<CameraCandidate>, mode?: string,
    fixedWaypoints?: Array<mapCommon.LatLng>,
    extraBases?: Array<RoutePlanItem>, manualDetour: boolean = false,
    reducedBudget?: boolean, round: AvoidRound = new AvoidRound()): Promise<AvoidPlanOutcome> {
    const t0: number = Date.now()
    const spec: RouteModeSpec = routeModeSpec(mode === undefined ? routePlanModeService.current() : mode)
    const fixed: Array<mapCommon.LatLng> = fixedWaypoints === undefined ? [] : fixedWaypoints
    // 入口无条件日志：新架构跑没跑、跑了多久，只看这一行。缺了它就无法区分
    // "方法没被调用"和"方法里提前返回"——本轮的排查就卡在这里。
    logi('=== smart avoid ENTER [' + spec.value + '] pool=' + pool.length
      + ' bases=' + (1 + (extraBases === undefined ? 0 : extraBases.length))
      + ' fixed=' + fixed.length + ', manual=' + manualDetour)
    // 固定途经点溯源：用户加了点但路线没走，hilog 又被系统日志挤出时，
    // 只能靠 diag 落盘的这一行判断"点到底传没传进来、基准路线有没有真经过它"。
    if (fixed.length > 0) {
      let fxText: string = ''
      for (let w = 0; w < fixed.length; w++) {
        fxText += (w > 0 ? ' | ' : '') + fixed[w].latitude.toFixed(6) + ',' + fixed[w].longitude.toFixed(6)
      }
      logi('fixed waypoint(s): ' + fxText)
      let baseMiss: number = 0
      for (let w = 0; w < fixed.length; w++) {
        const near: RouteHit | null = RouteService.closestOnPolyline(
          fixed[w], base.polyline, fixed[w], undefined, undefined)
        const missM: number = near === null ? Number.MAX_VALUE : near.cameraOffsetM
        if (missM > WAYPOINT_ACCEPT_M) {
          baseMiss++
          logi('base route IGNORED fixed waypoint ' + w + ' off by ' + Math.round(missM) + 'm'
            + ' (navi snapped back to nearest road)')
        }
      }
      if (baseMiss === 0) {
        logi('base route passed all ' + fixed.length + ' fixed waypoint(s)')
      }
    }

    // 基准评估：空间索引 + 评估引擎算一遍，成败口径与界面徽标/红圈同源。
    // 评估器/验证器只保存在本轮局部上下文：本服务是单例，两次并发规划若
    // 写入共享字段，前一轮会在 await 后用到后一轮的索引，结论与折线对不上。
    // 建索引 + 基准评估 + 交叉校验是连续三段同步计算，进门前先让一帧
    await yieldToUi('index+base-eval')
    const index: CameraSpatialEngine = round.index ?? new CameraSpatialEngine(pool)
    round.index = index
    const evaluator: RouteEvaluationEngine = round.evaluator ?? new RouteEvaluationEngine(
      (line: Array<mapCommon.LatLng>, roads?: Array<RouteSegment>,
        subset?: Array<CameraCandidate>): Array<MatchedCamera> =>
        RouteService.matchCamerasOnRoute(line, subset ?? pool, ROUTE_CAMERA_THRESHOLD_M, roads))
    round.evaluator = evaluator
    const validator: RouteValidationEngine = new RouteValidationEngine(evaluator, index)
    // 复用页面同一批点位的真实结果，长途也不再虚构一个命中作为占位。
    const baseEval = evaluator.evaluate(base.polyline, base.roadSegments, round.summaries?.get(base)?.matchedCameras)
    const baseLenM: number = baseEval.lengthM
    // 精简预算（见 AVOID_SPREAD_CLUSTERS）：页面侧算过就直接用，没算过这里补算。
    // manualDetour 一律按全量跑——用户已经明确点了"再试一次"，就该给全量预算。
    const reduced: boolean = !manualDetour && (reducedBudget !== undefined
      ? reducedBudget : RouteService.autoBudgetReduced(base, pool))
    // 默认关闭（见 ENABLE_DUAL_ENGINE_CROSSCHECK）：这是第二遍全量比对，
    // 只在排查两套引擎结论不一致时才值得付这份代价。
    const crosscheckOn: boolean = ENABLE_DUAL_ENGINE_CROSSCHECK
    if (crosscheckOn) {
      await yieldToUiIfDue('legacy-crosscheck')
    }
    const legacyHits: number = crosscheckOn
      ? RouteService.evaluateAvoidMetrics(base.polyline, pool, base.roadSegments).remaining
      : baseEval.hitCount
    logi('smart avoid base eval: hits=' + baseEval.hitCount
      + ', clear=' + Math.round(Math.min(baseEval.clearM, 99999)) + 'm, length='
      + Math.round(baseEval.lengthM) + 'm, ' + (Date.now() - t0) + 'ms'
      + (crosscheckOn ? ', legacy hits=' + legacyHits
        + (legacyHits !== baseEval.hitCount ? ' <<< MISMATCH' : '') : '')
      + (reduced ? ' [reduced budget: spread clusters]' : '')
      + ', evalReuse=' + evaluator.cacheHits())
    if (crosscheckOn && legacyHits !== baseEval.hitCount) {
      // 不一致时逐点位打印两套引擎的判定，定位是哪一步分叉
      RouteService.traceLegacyVerdicts(base.polyline, pool)
    }

    if (baseEval.hitCount === 0
      && RouteService.polylinePassesWaypoints(base.polyline, fixed)) {
      // 基准路线本来就干净且经过全部手动途经点：直接算达标，不绕任何路
      logi('smart avoid early return: base already clean (hits=0)')
      base.cameraCount = 0
      base.isAvoiding = true
      base.avoidFailed = false
      base.avoidedCount = 0
      base.remainingActiveCameras = 0
      return {
        route: base, evaluatedRoute: base, success: true, baseActiveCount: 0, routeActiveCount: 0,
        waypoints: [], failedClusters: [],
        mode: spec.value, minClearM: baseEval.clearM, requiredClearM: spec.minClearM,
        validation: validator.validate(base.polyline, false, base.roadSegments)
      }
    }

    // 复杂路线不默认自动绕行，但保留用户主动尝试的入口；短中距离正常进入。
    const autoAllowed: boolean = baseEval.lengthM <= AUTO_DETOUR_MAX_DISTANCE_M
      && baseEval.hitCount <= AUTO_DETOUR_MAX_HITS
    if (!manualDetour && !autoAllowed) {
      logi('smart avoid fallback: base has ' + baseEval.hitCount
        + ' hit(s), skip graph and navi detour')
      return {
        route: null, evaluatedRoute: base, success: false,
        baseActiveCount: baseEval.hitCount, routeActiveCount: baseEval.hitCount,
        waypoints: [], failedClusters: RouteService.collectFailedClusters(base, pool),
        mode: spec.value, minClearM: baseEval.clearM, requiredClearM: spec.minClearM,
        validation: validator.validate(base.polyline, false, base.roadSegments),
        degradedReason: '路线较复杂，已先展示基础路线，可手动尝试自动绕行',
        manualDetourAvailable: true,
        failureReason: RouteFailureReason.DEGRADED_COMPLEX_ROUTE
      }
    }

    // 用户经验只在这里注入：历史成功折线补图、路名/区域偏好参与搜索代价。
    // 它不会绕过评估与验收；即使历史路线曾经干净，本轮仍要按当前点位重新判定。
    await routeLearningService.prepare(context, origin, destination).catch((err: Object): void => {
      logw('route learning unavailable: ' + sv(err))
    })
    const learnedRoutes: Array<LearnedRoute> = routeLearningService.similarRoutes(origin, destination)
    const learningProfile: LearningProfile = routeLearningService.profileFor(origin, destination)
    // 人工确认可通行路段：与 OD 无关，只要落在本次走廊内就并入（只补候选，不改判定）
    const confirmedPatches: Array<LearnedRoute> =
      routeLearningService.confirmedPatches(origin, destination, learnedRoutes)

    // 本轮 navi 返回的全部路线（基准 + 备选）：建图的主要数据来源
    const seedRoutes: Array<RoutePlanItem> = [base]
    if (extraBases !== undefined) {
      for (let i = 0; i < extraBases.length; i++) {
        if (extraBases[i] !== base) {
          seedRoutes.push(extraBases[i])
        }
      }
    }
    // 相似 OD 的历史成功路线作为"只建图、不直接交付"的补充源。
    // 它补的正是旧算法最缺的那部分：navi 本轮没返回、但用户已经验证能走通的绕行通道。
    for (let i = 0; i < learnedRoutes.length; i++) {
      seedRoutes.push(RouteService.learnedToPlanItem(learnedRoutes[i]))
    }
    for (let i = 0; i < confirmedPatches.length; i++) {
      seedRoutes.push(RouteService.learnedToPlanItem(confirmedPatches[i]))
    }
    if (confirmedPatches.length > 0) {
      diagEvent(TAG, 'confirmed-patches', 'patches=' + confirmedPatches.length)
    }
    if (learnedRoutes.length > 0 || learningProfile.roadFactors.size > 0
      || learningProfile.riskAreas.length > 0) {
      logi('learning applied: similar=' + learnedRoutes.length
        + ', roadFactors=' + learningProfile.roadFactors.size
        + ', areas=' + learningProfile.riskAreas.length + ', ' + routeLearningService.statsText())
      diagEvent(TAG, 'learning-applied', 'similar=' + learnedRoutes.length
        + ' roads=' + learningProfile.roadFactors.size
        + ' areas=' + learningProfile.riskAreas.length + ' ' + routeLearningService.statsText())
    }
    // 建图是同步块（全部折线拆边 + 顶点吸附 + 邻接表），复杂路网要几十毫秒到上百毫秒，
    // 构造前先让一帧，别让它和前面的基准评估连成一大段无帧区间
    await yieldToUi('build-graph')
    const engine: SmartRoutePlanningEngine = new SmartRoutePlanningEngine(
      index, spec, origin, destination, seedRoutes, evaluator, learningProfile)
    engine.setBaseline(base)
    // ── 大图不再"整个放弃"，只降低预算 ────────────────────────────────
    //
    // 【旧行为的问题】图一旦超过 2000 顶点 / 6000 边就直接 return 一句
    // "路网较复杂，可手动尝试"，本地搜索一次都不跑。而顶点是"折线上的每个点位"
    // 按 12 米合并出来的，三条 navi 折线（各 600~1200 点）建图就有 1800~3600 顶点——
    // 也就是说**城区 15km 以上的路线基本全部命中这条门槛**，
    // 用户看到的永远是"和以前一样"，算法改进完全没机会生效。
    //
    // 【新行为】图大只是"搜不起 5 条候选 + 全局硬搜索"，不是"不能搜"：
    //   · k 从 5 降到 2（A* 次数减少一个量级）
    //   · 不做全局硬搜索（城区基本无解，却是最贵的一档）
    //   · 不进 navi 补路（8 次网络请求 × 2~4 秒，长路线上等不起）
    // 本地图搜索 + 定向禁行加起来通常几百毫秒，拿得到干净解就直接交付。
    // 阶段探针：规避流程里有三段连续同步计算（基准评估 / 建图 / 图搜索），
    // 长途路线任一段都可能超 6 秒被 AppFreeze 强杀。logi 是 info 级不落盘
    // （见 DiagnosticLog.write 的过滤），所以关键边界必须用 diagEvent 记，
    // 否则"卡在哪一段"只能靠猜。
    diagEvent(TAG, 'avoid-phase', 'base-eval hits=' + baseEval.hitCount
      + ' len=' + Math.round(baseEval.lengthM) + 'm'
      + ' reduced=' + reduced)
    const graphNodes: number = engine.graphNodeCount()
    const graphEdges: number = engine.graphEdgeCount()
    const graphHuge: boolean = graphNodes > AUTO_DETOUR_MAX_GRAPH_NODES
      || graphEdges > AUTO_DETOUR_MAX_GRAPH_EDGES
    const allowNaviDetour: boolean = manualDetour || !graphHuge
    if (!manualDetour && graphHuge) {
      logi('smart avoid: graph large (nodes=' + graphNodes + ', edges=' + graphEdges
        + '), reduced budget: k=2, no hard search, no navi detour')
    }

    // ── 第一级：图上搜索 ──────────────────────────────────────────────
    // 起终点挂图的最大距离：取 300 米。太严（<100）会因为图顶点稀疏而挂不上，
    // 太松（>800）会把起点错挂到隔一条街的路上，路线起点明显不对。
    //
    // 【k 的取值】图搜索是几十毫秒级的本地计算，一次 navi 请求要 2~4 秒，
    // 两者差两个数量级——所以宁可多搜几条候选。原来手动尝试时只给 1 条，
    // 恰好是反的：用户已经明确点了"再试试"，却把最有力的工具收起来了。
    const graphK: number = graphHuge ? 2 : (manualDetour ? 3 : 5)
    diagEvent(TAG, 'avoid-phase', 'graph-start nodes=' + graphNodes
      + ' edges=' + graphEdges + ' huge=' + graphHuge + ' k=' + graphK)
    let graphBest: GraphCandidate | null = await engine.planFromGraph(graphK, 300, !graphHuge)
    diagEvent(TAG, 'avoid-phase', 'graph-done found=' + (graphBest !== null))
    // 绕远档候选（全避开但超常规里程预算）：图搜索阶段与 navi 补路阶段共用
    let farRoute: RoutePlanItem | null = null
    let farClearM: number = 0
    const keepFar = (route: RoutePlanItem, lengthM: number, clearM: number, label: string): void => {
      if (!RouteService.polylinePassesWaypoints(route.polyline, fixed)) {
        logi('far detour rejected [' + spec.value + '] ' + label + ': fixed waypoint missed')
        return
      }
      if (farRoute !== null && farRoute.distanceMeters <= route.distanceMeters) {
        return
      }
      farRoute = route
      farClearM = clearM
      logi('far detour kept [' + spec.value + '] ' + label + ': ' + Math.round(lengthM) + 'm (base '
        + Math.round(baseLenM) + 'm, +' + Math.round((lengthM / baseLenM - 1) * 100) + '%)')
    }
    const farOutcome = (fr: RoutePlanItem): AvoidPlanOutcome => {
      const farLenM: number = RouteService.polylineLengthM(fr.polyline)
      RouteService.markDeliveredClean(fr, baseEval.hitCount)
      logi('avoid plan [' + spec.value + '] delivered as far detour: ' + Math.round(farLenM) + 'm')
      return {
        route: fr, evaluatedRoute: fr, success: true,
        baseActiveCount: baseEval.hitCount, routeActiveCount: 0,
        waypoints: [], failedClusters: [],
        mode: spec.value, minClearM: farClearM, requiredClearM: spec.minClearM,
        validation: validator.validate(fr.polyline, false, fr.roadSegments),
        farDetour: true,
        extraRatio: baseLenM > 0 ? farLenM / baseLenM - 1 : 0
      }
    }
    // ── 加强一：定向禁行重搜 ─────────────────────────────────────────
    // 第一级没搜出干净解时，先别急着去花 navi 的预算：把这条候选上
    // **真正还没避开的几个点位**单独设成禁区，在图上再搜一次。
    // 这比"全局硬禁"精确得多——全局硬禁在城区几乎必然无解（路边到处是点位），
    // 而只禁三五个点位时路网还有腾挪空间，通常只多走一两百米。
    if (graphBest !== null && graphBest.evaluation.hitCount > 0) {
      const current: GraphCandidate = graphBest
      const bannedIds: Array<string> = current.evaluation.hitIds
      if (bannedIds.length <= AVOID_TARGETED_BAN_MAX) {
        const targeted: GraphCandidate | null =
          await engine.planAvoidingCameras(bannedIds, AVOID_TARGETED_BAN_K, 300)
        if (targeted === null) {
          logi('avoid plan [' + spec.value + '] targeted ban search: no usable candidate'
            + ' (banned ' + bannedIds.length + ')')
        } else {
          const accepted: boolean = RouteService.betterTargeted(current, targeted)
          logi('avoid plan [' + spec.value + '] targeted ban search: hits '
            + current.evaluation.hitCount + ' -> ' + targeted.evaluation.hitCount
            + ', ' + Math.round(current.evaluation.lengthM) + 'm -> '
            + Math.round(targeted.evaluation.lengthM) + 'm'
            + ' (banned ' + bannedIds.length + ': ' + bannedIds.join(',') + ')'
            + (accepted ? ' <<< ADOPTED' : ' (not adopted)'))
          if (accepted) {
            graphBest = targeted
          } else if (targeted.evaluation.hitCount === 0
            && RouteService.isFarDetour(targeted.evaluation.lengthM, baseLenM)) {
            // 绕远档：全避开了但超出常规里程预算，先留着，常规档找不到再交付
            keepFar(engine.toPlanItem(targeted, base), targeted.evaluation.lengthM,
              targeted.evaluation.clearM, 'targeted ban')
          }
        }
      } else {
        logi('avoid plan [' + spec.value + '] targeted ban skipped: '
          + bannedIds.length + ' > ' + AVOID_TARGETED_BAN_MAX + ' hit(s)')
      }
    }
    let safeGraphBest: GraphCandidate | null = null
    if (graphBest !== null) {
      // 畸变候选在 planFromGraph 内部已经过滤掉了（见 pickBest），但图搜索只约束起终点，
      // 不知道手动途经点；拼出来的线即使干净，漏掉固定途经点也不能交付。
      const graphItem: RoutePlanItem = engine.toPlanItem(graphBest, base)
      const graphPassesFixed: boolean = RouteService.polylinePassesWaypoints(graphItem.polyline, fixed)
      if (graphBest.evaluation.hitCount === 0 && graphPassesFixed) {
        const delivered: RoutePlanItem = graphItem
        delivered.cameraCount = 0
        delivered.avoidedCount = baseEval.hitCount
        delivered.remainingActiveCameras = 0
        logi('avoid plan [' + spec.value + '] graph hit (clean): '
          + Math.round(graphBest.evaluation.lengthM) + 'm, clear='
          + Math.round(Math.min(graphBest.evaluation.clearM, 99999)) + 'm')
        return {
          route: delivered, evaluatedRoute: delivered, success: true,
          baseActiveCount: baseEval.hitCount, routeActiveCount: 0,
          waypoints: [], failedClusters: [],
          mode: spec.value, minClearM: graphBest.evaluation.clearM,
          requiredClearM: spec.minClearM,
          validation: validator.validate(delivered.polyline, graphBest.truncated, delivered.roadSegments)
        }
      } else if (graphPassesFixed) {
        safeGraphBest = graphBest
        logi('avoid plan [' + spec.value + '] graph best not clean: hits='
          + graphBest.evaluation.hitCount + ' (base ' + baseEval.hitCount
          + '), fall through to navi detour')
      } else {
        logi('avoid plan [' + spec.value + '] graph candidate dropped: fixed waypoint missed')
      }
    }

    // 大图：本地图搜索（含定向禁行）已经跑完，到此为止，不花 navi 的预算。
    // 交付物仍然是 null（没避干净就不交付），但 evaluatedRoute 换成图搜索得到的最好候选，
    // 红圈因此落在"真正评估过的那条线"上，而不是原始基准路线。
    if (!allowNaviDetour) {
      if (farRoute !== null) {
        return farOutcome(farRoute)
      }
      const evalRoute: RoutePlanItem = safeGraphBest !== null
        ? engine.toPlanItem(safeGraphBest, base) : base
      const remainHits: number = safeGraphBest !== null
        ? safeGraphBest.evaluation.hitCount : baseEval.hitCount
      logi('smart avoid fallback: graph large, stop after local search (best hits='
        + remainHits + '), skip navi detour')
      return {
        route: null, evaluatedRoute: evalRoute, success: false,
        baseActiveCount: baseEval.hitCount, routeActiveCount: remainHits,
        waypoints: [], failedClusters: RouteService.collectFailedClusters(evalRoute, pool),
        mode: spec.value, minClearM: safeGraphBest !== null ? safeGraphBest.evaluation.clearM : baseEval.clearM,
        requiredClearM: spec.minClearM,
        validation: validator.validate(evalRoute.polyline, engine.wasSearchTruncated(), evalRoute.roadSegments),
        degradedReason: '路网较复杂，已先展示基础路线，可手动尝试自动绕行',
        manualDetourAvailable: true,
        failureReason: RouteFailureReason.DEGRADED_COMPLEX_ROUTE
      }
    }

    // ── 第二级：navi 补路 + 重搜 ──────────────────────────────────────
    // 图上没有干净解，多半是"绕行通道"没被任何已有折线覆盖（图不完整）。
    // 这时只能让 navi 去跑那条路：布途经点 → 重规划 → 把新折线并入图。
    logi('smart avoid -> stage 2 (navi detour), graphBest='
      + (safeGraphBest === null ? 'null' : 'hits ' + safeGraphBest.evaluation.hitCount))
    const naviOutcome: AvoidPlanOutcome = await this.legacyAvoidPlan(
      context, origin, destination, base, pool, spec, fixed, extraBases, engine,
      baseEval, safeGraphBest, evaluator, validator, manualDetour, reduced, round, index)

    // navi 补路阶段已经会自己保留绕远档并在最后交付（见 legacyAvoidPlan）；
    // 只有它没给出可用结论时，才退回图搜索阶段留下的那条
    if (!naviOutcome.success && farRoute !== null) {
      return farOutcome(farRoute)
    }

    // ── 第三级：步行通道兜底 ──────────────────────────────────────────
    // 图搜索、探针、定向禁行都无解时，最后一个方向：步行路线能走通的横向通道
    // （胡同、支路），当强制途经点让 navi 算一次完整路线。几何不入图，
    // 所以不需要给边打置信度，也不需要"低置信边回 navi 复核"那套机制。
    // 只有它也没有改善时，才如实报失败。
    //
    // 精简预算跳过：多而散的命中先控制耗时；用户点「尝试自动绕行」后，
    // P0 会按当前最优路线重算剩余簇，并累计已接受通道，多簇改善可以串联。
    let outcome: AvoidPlanOutcome = naviOutcome
    if (WALK_CORRIDOR_ENABLED && !reduced && !naviOutcome.success) {
      const alt: AvoidPlanOutcome | null = await this.walkCorridorAttempt(
        context, origin, destination, base, pool, spec, fixed,
        extraBases === undefined ? [] : extraBases, naviOutcome, evaluator, validator, round)
      if (alt !== null) {
        outcome = alt
      }
    }

    // 结论行同时落一条诊断事件：模拟器上 0x0100 域的 hilog 偶尔整段抓不到，
    // 落盘文件（diag/app.log）才是可靠证据。
    logi('avoid plan [' + spec.value + '] done: success=' + outcome.success
      + ', base=' + baseEval.hitCount + ' -> ' + outcome.routeActiveCount
      + ', ' + (Date.now() - t0) + 'ms, ' + engine.stageReport())
    diagEvent(TAG, 'avoid-plan-done', 'mode=' + spec.value
      + ' success=' + outcome.success + ' base=' + baseEval.hitCount
      + ' -> ' + outcome.routeActiveCount + ' ms=' + (Date.now() - t0))
    return outcome
  }

  /**
   * 第四级兜底：把步行路线探出来的横向通道当强制途经点，让 navi 算一次完整路线。
   *
   * 【为什么放在所有手段之后】每簇 1 次步行 + 1 次算路，代价 2~4 秒。
   * 只有在图搜索、探针、定向禁行全都无解时才值得花这笔钱——那时用户拿到的
   * 是"规避失败"，多等几秒换一条干净路线是划算的。
   *
   * 【为什么不先单独验可驾性】验一次也要一次算路，不如直接算完整路线：
   * 通道走不通时 navi 只能绕大圈，算出来的路线既不会更干净、也过不了里程预算，
   * `deliveryImproves` 本来就挡得住，等于免费拿到判定。
   *
   * 【为什么几何不入图】步行折线里混着步行街、过街天桥、公园内部道路。
   * 当途经点则完全由 navi 判断可驾性，不需要给边打置信度、
   * 也不需要"低置信边回 navi 复核"那套机制。
   *
   * @returns 命中清零时返回成功的结论，否则 null（原结论原样保留）
   */
  private async walkCorridorAttempt(context: common.Context,
    origin: mapCommon.LatLng, destination: mapCommon.LatLng,
    base: RoutePlanItem, pool: Array<CameraCandidate>, spec: RouteModeSpec,
    fixed: Array<mapCommon.LatLng>, extraBases: Array<RoutePlanItem>,
    prev: AvoidPlanOutcome, evaluator: RouteEvaluationEngine,
    validator: RouteValidationEngine, budget: AvoidRound): Promise<AvoidPlanOutcome | null> {
    // 以"当前最好的那条线"为基准：失败时 evaluatedRoute 才是真正评估过的那条。
    // P0：每接受一条改善路线，就把它作为下一轮剩余点位分析与通道累计的新基准。
    let line: RoutePlanItem = prev.evaluatedRoute === undefined ? base : prev.evaluatedRoute
    const initialHits: Array<RouteHit> = RouteService.activeHitsOnRoute(line, pool)
    if (initialHits.length === 0) {
      return null
    }
    // 预算：同一轮规划里几套基准方案共享，别每套都从头花一遍
    const startedAt: number = Date.now()
    if (startedAt - budget.lastAt > WALK_CORRIDOR_BURST_MS) {
      budget.spentMs = 0
    }
    budget.lastAt = startedAt
    if (budget.spentMs >= WALK_CORRIDOR_BUDGET_MS) {
      logi('walk corridor: budget ' + budget.spentMs + 'ms already used this round, skip')
      return null
    }
    // 参照折线组 = 本轮 navi 给过的全部驾车折线：只拿基准一条当参照，
    // 会把"步行走了另一条主干道"当成新通道。接受改善后也会把新线追加进来。
    const refs: Array<Array<mapCommon.LatLng>> = [base.polyline]
    for (let k = 0; k < extraBases.length; k++) {
      const alt: RoutePlanItem = extraBases[k]
      if (alt !== base && alt.polyline.length >= 2) {
        refs.push(alt.polyline)
      }
    }
    const baseLenM: number = RouteService.polylineLengthM(base.polyline)
    let bestRemaining: number = prev.routeActiveCount
    let bestClear: number = prev.minClearM
    let bestRoute: RoutePlanItem | null = null
    const bestWaypoints: Array<mapCommon.LatLng> = []
    /** 只防止"同一条线、同一批剩余点位"原地重试；路线改善后按新剩余簇重新决策 */
    const attemptedClusters: Set<string> = new Set<string>()

    // 预算记账放在循环头尾：簇内有多处 continue，逐点累加一定会漏
    let clusterAt: number = 0
    for (let attempt = 0; attempt < WALK_CORRIDOR_MAX_CLUSTERS; attempt++) {
      if (clusterAt > 0) {
        budget.spentMs += Date.now() - clusterAt
        clusterAt = 0
      }
      if (budget.spentMs >= WALK_CORRIDOR_BUDGET_MS) {
        logi('walk corridor: budget exhausted, attempt=' + attempt + ', skip')
        break
      }
      if (fixed.length + bestWaypoints.length >= AVOID_WAYPOINT_LIMIT) {
        logi('walk corridor: waypoint limit reached (' + AVOID_WAYPOINT_LIMIT + '), stop')
        break
      }
      // 每轮从当前最优路线重新算剩余簇：上一簇的改善必须参与下一簇决策
      const remainHits: Array<RouteHit> = RouteService.activeHitsOnRoute(line, pool)
      if (remainHits.length === 0) {
        break
      }
      const clusters: Array<RiskCluster> = sortClustersByWeight(analyzeRiskClusters(remainHits))
      let clusterIndex: number = -1
      for (let j = 0; j < clusters.length; j++) {
        if (!attemptedClusters.has(RouteService.walkClusterKey(clusters[j]))) {
          clusterIndex = j
          break
        }
      }
      if (clusterIndex < 0) {
        logi('walk corridor: all remaining clusters already attempted on this route')
        break
      }
      clusterAt = Date.now()
      const c: RiskCluster = clusters[clusterIndex]
      attemptedClusters.add(RouteService.walkClusterKey(c))
      // 固定窗口：以簇中心为中点，避免簇跨度差异让探测长度差一倍
      const midM: number = (c.startArclenM + c.endArclenM) / 2
      const fromPt: PolylineArclenPoint | null = pointAtArclenOnPolyline(
        line.polyline, Math.max(0, midM - WALK_CORRIDOR_WINDOW_M))
      const toPt: PolylineArclenPoint | null = pointAtArclenOnPolyline(
        line.polyline, midM + WALK_CORRIDOR_WINDOW_M)
      if (fromPt === null || toPt === null) {
        continue
      }
      // 整条折线上千个点，逐点量到 3 条参照是百万次距离计算，主线程扛不住
      const nearRefs: Array<Array<mapCommon.LatLng>> =
        RouteService.clipRefsToWindow(refs, fromPt.point, toPt.point)
      const centerPt: PolylineArclenPoint | null = pointAtArclenOnPolyline(line.polyline, midM)
      if (centerPt === null) {
        continue
      }
      await yieldToUiIfDue('walk-corridor-probe')
      // 目标点 = 簇中心：窗口 3km 长，步行折线在窗口另一头的偏离离簇可能有一公里，
      // 拿它当途经点等于让用户绕到别处去，所以按"离簇最近"挑通道
      const stat: RoadDiscoveryStat = await WalkRoadDiscovery.probeWalk(
        context, fromPt.point, toPt.point, nearRefs, centerPt.point,
        WALK_CORRIDOR_MIN_LEN_M)
      // c.id 本身已带 'c' 前缀（RiskAnalyzer 里 id: 'c' + 弧长）
      logi('walk corridor ' + c.id + ' (' + c.hitCount + ' hit): '
        + WalkRoadDiscovery.brief(stat))
      if (stat.devMid === null || stat.devLenM < WALK_CORRIDOR_MIN_LEN_M) {
        // 没有成段的偏移，或只是一次几十米的小绕行——不值得让 navi 跑一趟
        diagEvent(TAG, 'walk-corridor', c.id + ' (' + c.hitCount + ' hit) no corridor: '
          + WalkRoadDiscovery.brief(stat))
        continue
      }
      await yieldToUiIfDue('walk-corridor-plan')
      // 累计已经接受的自动通道点：第二簇是在第一簇改善后的可行域里继续找解
      const plan: RoutePlanResult = await this.planFill(budget, context, origin, destination,
          fixed.concat(bestWaypoints).concat([stat.devMid]))
      if (!plan.serviceOk || plan.routes.length === 0) {
        logi('walk corridor ' + c.id + ': plan failed (' + plan.message + ')')
        diagEvent(TAG, 'walk-corridor', c.id + ' cor=' + Math.round(stat.devLenM)
          + 'm plan failed: ' + plan.message)
        continue
      }
      // 一次步行探测最多接受一条路线；多次改善比较只更新本轮临时最优，避免重复累计途经点
      let attemptRoute: RoutePlanItem | null = null
      let attemptRemaining: number = bestRemaining
      let attemptClear: number = bestClear
      for (let r = 0; r < plan.routes.length; r++) {
        const cand: RoutePlanItem = plan.routes[r]
        const warp: RouteWarpCheckResult = checkRouteWarp(cand.polyline, origin, destination)
        if (warp.warped) {
          logi('walk corridor ' + c.id + ' route[' + r + ']: warped ('
            + warp.reason + '), skip')
          continue
        }
        const ev: RouteEvaluation = evaluator.evaluate(cand.polyline, cand.roadSegments)
        // 车有没有真的拐进那条通道：途经点偏移恒为 0（navi 原样插入坐标），
        // 只能量返回折线相对参照组的偏离；两边都要裁到同一窗口内才可比
        const devM: number = WalkRoadDiscovery.maxDeviation(
          RouteService.clipPolylineToWindow(cand.polyline, fromPt.point, toPt.point),
          nearRefs)
        // 【里程比例只记录不拦】绕行可能比基准短很多（实测 68%）：基准是"最快"，
        // 走高速绕一圈里程更长；被途经点逼到地面道路反而更短。所以不能拿"太短"
        // 当拒绝理由——真正该防的是折线没走到终点，那由 checkRouteWarp 的
        // 端点偏移（>500m）兜住。
        const lenRatio: number = baseLenM > 0 ? ev.lengthM / baseLenM : 1
        const adopt: boolean = RouteService.deliveryImproves(
          ev, attemptRemaining, attemptClear, baseLenM)
        logi('walk corridor ' + c.id + ' route[' + r + ']: ' + Math.round(ev.lengthM)
          + 'm (' + (lenRatio * 100).toFixed(0) + '% of base) hits=' + ev.hitCount
          + ' clear=' + Math.round(Math.min(ev.clearM, 99999))
          + 'm dev=' + Math.round(devM) + 'm'
          + (devM < 30 ? ' [navi 没走这条通道]' : '')
          + (adopt ? ' <<< ADOPTED' : ''))
        // hilog 在模拟器上抓不稳，落盘一条：通道验证只有这里能看到结果
        diagEvent(TAG, 'walk-corridor', c.id + ' cor=' + Math.round(stat.devLenM)
          + 'm plan=' + Math.round(ev.lengthM) + 'm(' + (lenRatio * 100).toFixed(0)
          + '%) hits=' + ev.hitCount + ' dev=' + Math.round(devM) + 'm'
          + (adopt ? ' ADOPTED' : ''))
        if (adopt) {
          attemptRemaining = ev.hitCount
          attemptClear = ev.clearM
          attemptRoute = cand
        }
      }
      if (attemptRoute !== null) {
        bestRemaining = attemptRemaining
        bestClear = attemptClear
        bestRoute = attemptRoute
        bestWaypoints.push(stat.devMid)
        line = attemptRoute
        refs.push(attemptRoute.polyline)
        logi('walk corridor ' + c.id + ': accepted, remaining=' + bestRemaining
          + ', cumulative via=' + bestWaypoints.length)
        diagEvent(TAG, 'walk-corridor-progress', c.id + ' remaining=' + bestRemaining
          + ' via=' + bestWaypoints.length)
      }
      if (bestRemaining === 0) {
        break
      }
    }
    if (clusterAt > 0) {
      budget.spentMs += Date.now() - clusterAt
    }

    // 只交付"清零"的结果。没清零的候选虽然命中更少，但红圈是按 evaluatedRoute 算的，
    // 换成一条用户没看到的线只会让红圈落在别处——比"没改善"更容易被当成 bug。
    if (bestRoute === null || bestRemaining > 0) {
      return null
    }
    // 先过最终验收和固定途经点校验，再标成功、写学习库，避免沉淀实际未交付的路线
    const validation = validator.validate(bestRoute.polyline, false, bestRoute.roadSegments)
    if (!validation.passed || (fixed.length > 0
      && !RouteService.polylinePassesWaypoints(bestRoute.polyline, fixed))) {
      diagEvent(TAG, 'walk-corridor-rejected', 'validation=' + validation.passed
        + ', fixed=' + fixed.length)
      return null
    }
    RouteService.markDeliveredClean(bestRoute, prev.baseActiveCount)
    // P1：自动步行通道同样是已验证经验；落学习库后，下次相似 OD 直接补图，不再重复探测
    try {
      await this.recordWalkCorridorLearning(context, origin, destination, base, bestRoute,
        bestWaypoints, initialHits, prev.baseActiveCount)
    } catch (err) {
      logw('walk corridor learning failed: ' + sv(err))
    }
    logi('avoid plan [' + spec.value + '] delivered by walk corridor: '
      + Math.round(RouteService.polylineLengthM(bestRoute.polyline)) + 'm'
      + ' (base ' + Math.round(baseLenM) + 'm)')
    return {
      route: bestRoute, evaluatedRoute: bestRoute, success: true,
      baseActiveCount: prev.baseActiveCount, routeActiveCount: 0,
      waypoints: bestWaypoints, failedClusters: [],
      mode: spec.value, minClearM: bestClear, requiredClearM: spec.minClearM,
      validation: validation
    }
  }

  /** 把自动步行兜底成功转成学习案例；显式组装字段，避开 ArkTS 的结构化类型限制 */
  private async recordWalkCorridorLearning(context: common.Context,
    origin: mapCommon.LatLng, destination: mapCommon.LatLng,
    base: RoutePlanItem, route: RoutePlanItem, waypoints: Array<mapCommon.LatLng>,
    initialHits: Array<RouteHit>, baseCameraCount: number): Promise<void> {
    const baseRoads: Array<string> = []
    if (base.roadSegments !== undefined) {
      for (let i = 0; i < base.roadSegments.length; i++) {
        const name: string = base.roadSegments[i].name.trim()
        if (name.length > 0 && baseRoads.indexOf(name) < 0) {
          baseRoads.push(name)
        }
      }
    }
    const roads: Array<string> = []
    const segments: Array<LearningSegmentData> = []
    if (route.roadSegments !== undefined) {
      for (let i = 0; i < route.roadSegments.length; i++) {
        const name: string = route.roadSegments[i].name.trim()
        if (name.length > 0 && roads.indexOf(name) < 0) {
          roads.push(name)
        }
        segments.push({
          name: route.roadSegments[i].name,
          start: route.roadSegments[i].start,
          end: route.roadSegments[i].end
        })
      }
    }
    const avoided: Array<mapCommon.LatLng> = []
    for (let i = 0; i < initialHits.length; i++) {
      avoided.push(initialHits[i].camera)
    }
    const input: LearningSuccessInput = {
      source: 'walk_corridor',
      baseCameraCount: baseCameraCount,
      baseRoads: baseRoads,
      remainingActiveCameras: route.remainingActiveCameras,
      distanceMeters: route.distanceMeters,
      durationSeconds: route.durationSeconds,
      polyline: route.polyline,
      segments: segments,
      roads: roads,
      via: waypoints,
      avoided: avoided
    }
    const saved: boolean = await routeLearningService.recordSuccess(
      context, origin, destination, input)
    diagEvent(TAG, 'walk-corridor-learning', 'saved=' + saved + ', via=' + waypoints.length
      + ', avoided=' + avoided.length + ', ' + routeLearningService.statsText())
  }

  /** 簇去重键用点位身份而不是弧长 id：换了一条路线后弧长会变化，同一批摄像头仍是同一簇 */
  private static walkClusterKey(c: RiskCluster): string {
    const first: mapCommon.LatLng = c.hits[0].camera
    const last: mapCommon.LatLng = c.hits[c.hits.length - 1].camera
    return c.hits.length.toString() + ':'
      + first.latitude.toFixed(5) + ',' + first.longitude.toFixed(5) + ':'
      + last.latitude.toFixed(5) + ',' + last.longitude.toFixed(5)
  }

  /**
   * 只保留窗口包围盒内的顶点。
   *
   * 【为什么必须裁】要量的整条路线有 15km，而参照组只裁到窗口附近 3km。
   * 拿窗口外的折线点去和窗口内的参照比距离，算出来是"离参照几公里"——
   * 实测因此报出 dev=5276m，而那条路线只比基准长 700 米，明显是量错了。
   */
  private static clipPolylineToWindow(poly: Array<mapCommon.LatLng>,
    from: mapCommon.LatLng, to: mapCommon.LatLng): Array<mapCommon.LatLng> {
    const MARGIN: number = 0.03
    const minLat: number = Math.min(from.latitude, to.latitude) - MARGIN
    const maxLat: number = Math.max(from.latitude, to.latitude) + MARGIN
    const minLng: number = Math.min(from.longitude, to.longitude) - MARGIN
    const maxLng: number = Math.max(from.longitude, to.longitude) + MARGIN
    const kept: Array<mapCommon.LatLng> = []
    for (let i = 0; i < poly.length; i++) {
      const p: mapCommon.LatLng = poly[i]
      if (p.latitude >= minLat && p.latitude <= maxLat
        && p.longitude >= minLng && p.longitude <= maxLng) {
        kept.push(p)
      }
    }
    return kept
  }

  /**
   * 把参照折线裁到窗口附近：只留包围盒（外扩 REF_CLIP_MARGIN_DEG）内的顶点。
   *
   * 距离判定的目的是"这条步行路是不是图上已有的路"，而窗口外的部分
   * 永远不可能成为最近参照——不裁等于白算。
   */
  private static clipRefsToWindow(refs: Array<Array<mapCommon.LatLng>>,
    from: mapCommon.LatLng, to: mapCommon.LatLng): Array<Array<mapCommon.LatLng>> {
    const MARGIN: number = 0.03   // 约 3.3km，远大于窗口半宽 1.5km
    const minLat: number = Math.min(from.latitude, to.latitude) - MARGIN
    const maxLat: number = Math.max(from.latitude, to.latitude) + MARGIN
    const minLng: number = Math.min(from.longitude, to.longitude) - MARGIN
    const maxLng: number = Math.max(from.longitude, to.longitude) + MARGIN
    const out: Array<Array<mapCommon.LatLng>> = []
    for (let k = 0; k < refs.length; k++) {
      const line: Array<mapCommon.LatLng> = refs[k]
      const kept: Array<mapCommon.LatLng> = []
      for (let i = 0; i < line.length; i++) {
        const p: mapCommon.LatLng = line[i]
        if (p.latitude >= minLat && p.latitude <= maxLat
          && p.longitude >= minLng && p.longitude <= maxLng) {
          kept.push(p)
        }
      }
      if (kept.length >= 2) {
        out.push(kept)
      }
    }
    return out.length > 0 ? out : refs
  }

  /**
   * 中间断言：对一个**已经算好评估结果**的候选做"留不留"的判断。
   *
   * 【为什么不直接调 validator.assess】assess 会重新评估一遍折线，
   * 而调用点（navi 候选循环）刚刚为了打日志已经评估过了——重复评估
   * 一次整折线投影在长路线上是几毫秒到几十毫秒，每轮多算一次就是白花。
   * 这里复用已有的 ev，只做阈值判断；需要"评估 + 断言"合并时再调 assess。
   *
   * @param ev 候选的评估结果
   * @param bestRemaining 当前最好结果的命中数（作为容忍上限）
   */
  /** 命中数相同但剩余点位不同，说明绕行已推进到新位置，应留给下一轮继续处理 */
  private static changesRiskPlateau(ev: RouteEvaluation, bestRemaining: number,
    bestHitIds: Array<string>): boolean {
    if (ev.hitCount !== bestRemaining || ev.hitCount === 0
      || ev.hitIds.length !== bestHitIds.length) {
      return false
    }
    for (let i = 0; i < ev.hitIds.length; i++) {
      if (bestHitIds.indexOf(ev.hitIds[i]) < 0) {
        return true
      }
    }
    return false
  }

  /** 风险集合用于识别 refining 是否走回旧平台，顺序不影响集合身份 */
  private static riskPlateauKey(hitIds: Array<string>): string {
    return hitIds.slice().sort().join('|')
  }

  /**
   * 定向禁行重搜的结果值不值得替换当前候选。
   *
   * 两个条件同时成立才算：
   *   ① 命中点位确实更少——否则这次禁行没带来任何收益；
   *   ② 里程没有离谱地变长（见 AVOID_TARGETED_MAX_EXTRA_*）。
   * 第 ② 条不能省：禁掉点位之后，A* 只保证"绕开它们的代价最低"，
   * 如果那几个点位压在唯一通道上，它给出的可能是绕出好几公里的另一条走廊。
   * 交付那条路等于用"多绕三公里"换"少经过一台设备"，比不绕更糟。
   */
  private static betterTargeted(current: GraphCandidate, targeted: GraphCandidate): boolean {
    if (targeted.evaluation.hitCount >= current.evaluation.hitCount) {
      return false
    }
    const extraM: number = targeted.evaluation.lengthM - current.evaluation.lengthM
    const allowanceM: number = Math.min(
      current.evaluation.lengthM * AVOID_TARGETED_MAX_EXTRA_RATIO, AVOID_TARGETED_MAX_EXTRA_M)
    return extraM <= allowanceM
  }

  /**
   * 候选值不值得作为"交付路线"替换当前最好结果。
   *
   * 两个条件必须同时成立：
   *   ① 命中点位更少（或命中持平但净空更大）；
   *   ② 里程没有超出基准路线的预算（见 AVOID_NEAR_MAX_EXTRA_*）。
   *
   * 【为什么 ② 不能省】原来只看 ①：少一台就换，多绕三公里也换。
   * 城区探针很容易问出 3~4 公里的候选（基准 2.3 公里），只要它恰好命中更少，
   * 交付出去就是"整条街绕出去"。用户要的是"能避开就行"，不是"越绕越好"。
   *
   * 【为什么拿基准路线当锚点，而不是当前最好路线】用当前路线会逐轮放宽：
   * 每次 +25%，五轮下来翻一倍。基准路线长度是固定锚点，"总共多绕多少"才有上限。
   *
   * 注意：这个判据只管"交付不交付"，不管"进不进图"。
   * 超预算的候选照样要并进路网图——图搜索自己会按里程权衡，
   * 提前丢掉它等于把后面可能用到的边一起丢了。
   */
  private static deliveryImproves(ev: RouteEvaluation, bestRemaining: number,
    bestClear: number, baseLenM: number): boolean {
    const better: boolean = ev.hitCount < bestRemaining
      || (ev.hitCount === bestRemaining && ev.clearM > bestClear)
    if (!better) {
      return false
    }
    if (baseLenM <= 0) {
      return true
    }
    const allowanceM: number = Math.max(AVOID_NEAR_MIN_EXTRA_M,
      Math.min(baseLenM * AVOID_NEAR_MAX_EXTRA_RATIO, AVOID_NEAR_MAX_EXTRA_M))
    return ev.lengthM - baseLenM <= allowanceM
  }

  /** 绕远档额度：比基准路线最多多走多少（米）。基准长度未知时不设限。 */
  private static farExtraAllowanceM(baseLenM: number): number {
    return baseLenM > 0 ? baseLenM * AVOID_FAR_MAX_EXTRA_RATIO : Number.MAX_VALUE
  }

  /**
   * 是否够得上"绕远档"：只看里程上限。调用方已确认命中为 0——
   * 命中没清零的路线不属于任何一档。
   */
  private static isFarDetour(lengthM: number, baseLenM: number): boolean {
    return lengthM - baseLenM <= RouteService.farExtraAllowanceM(baseLenM)
  }

  /** 把一条候选路线标成"已避开的交付路线" */
  private static markDeliveredClean(route: RoutePlanItem, baseHits: number): void {
    route.cameraCount = 0
    route.isAvoiding = true
    route.avoidFailed = false
    route.avoidedCount = baseHits
    route.remainingActiveCameras = 0
  }

  private static judgeCandidate(ev: RouteEvaluation, bestRemaining: number): RoutePruneResult {
    if (ev.hitCount === 0) {
      return {
        verdict: RoutePruneVerdict.KEEP, keep: true, hitCount: 0, passed: true,
        evaluation: ev, reason: '已无剩余风险'
      }
    }
    const maxHits: number = bestRemaining + PRUNE_HIT_SLACK
    if (ev.hitCount > maxHits) {
      return {
        verdict: RoutePruneVerdict.PRUNE, keep: false, hitCount: ev.hitCount, passed: false,
        evaluation: null,
        reason: '命中 ' + ev.hitCount + ' > 上限 ' + maxHits + '，剪枝'
      }
    }
    // 命中数持平但贴脸：后续布点几乎救不回来，剪掉省一次重规划
    if (ev.hitCount === bestRemaining && ev.clearM < PRUNE_MIN_CLEAR_M) {
      return {
        verdict: RoutePruneVerdict.PRUNE, keep: false, hitCount: ev.hitCount, passed: false,
        evaluation: null,
        reason: '命中持平但净空 ' + Math.round(ev.clearM) + 'm < '
          + PRUNE_MIN_CLEAR_M + 'm，判为弱候选'
      }
    }
    return {
      verdict: RoutePruneVerdict.KEEP, keep: true, hitCount: ev.hitCount, passed: false,
      evaluation: ev,
      reason: '命中 ' + ev.hitCount + ' ≤ 上限 ' + maxHits + '，保留'
    }
  }

  /**
   * 旧引擎逐点位判定明细（仅在双引擎不一致时调用）。
   * 把判定圈内每个点位的 walk/toCam/拍向/判定结果打出来，
   * 与新引擎的 near cam 明细逐行对照，就能看出是哪一步算法分叉。
   */
  private static traceLegacyVerdicts(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>): void {
    const hits: Array<RouteHit> = RouteService.collectHits(
      RouteService.wrapPolyline(polyline), pool, ROUTE_CAMERA_THRESHOLD_M)
    logi('legacy: ' + hits.length + ' hit(s) within ' + ROUTE_CAMERA_THRESHOLD_M + 'm')
    for (let i = 0; i < hits.length; i++) {
      let dirText: string = '(none)'
      const d: string | undefined = hits[i].captureDirection
      if (d !== undefined) {
        dirText = d
      }
      logi('legacy hit ' + hits[i].camera.latitude.toFixed(6) + ','
        + hits[i].camera.longitude.toFixed(6)
        + ' dir=' + dirText
        + ' offset=' + hits[i].cameraOffsetM.toFixed(1) + 'm'
        + ' walk=(' + hits[i].dirEast.toFixed(2) + ',' + hits[i].dirNorth.toFixed(2) + ')'
        + ' toCam=(' + hits[i].toCamEast.toFixed(2) + ',' + hits[i].toCamNorth.toFixed(2) + ')')
    }
  }

  /**
   * 旧方案（布途经点 + navi 重规划）的保留版本：作为图搜索的补路阶段。
   *
   * 【为什么不全删掉】局部路网的覆盖范围等于"跑过哪些路线"。育知路那个 case
   * 之所以绕不开，很可能正是因为"向南经同成街绕"这条路从没被 navi 返回过，
   * 图里根本没有那条边——图搜索再正确也搜不出来。此时唯一的办法是让 navi
   * 去跑一次那条路。删掉它等于放弃"向 navi 要新路"的能力。
   *
   * 与旧版的差别：
   *   - 每次重规划返回的折线都会并进图（engine.addSourcesAndRebuild），
   *     并在并入后立刻重搜一次——navi 补出的一条新路，可能直接让图搜索出解；
   *   - 预算从 18 次收到 8 次：图搜索已经承担了主要工作量，
   *     navi 只在"图上确实没有那条路"时才需要跑。
   */
  private async legacyAvoidPlan(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, base: RoutePlanItem, pool: Array<CameraCandidate>,
    spec: RouteModeSpec, fixed: Array<mapCommon.LatLng>,
    extraBases: Array<RoutePlanItem> | undefined, engine: SmartRoutePlanningEngine,
    baseEval: RouteEvaluation, graphBest: GraphCandidate | null,
    evaluator: RouteEvaluationEngine, validator: RouteValidationEngine,
    manualDetour: boolean, reduced: boolean, session: AvoidRound,
    index: CameraSpatialEngine | null = null): Promise<AvoidPlanOutcome> {
    const poolSize: number = pool.length
    // 里程预算的锚点：所有"候选值不值得交付"的判断都以基准路线长度为参考
    // （见 deliveryImproves）。用基准而不是当前最好路线，是为了让"总共多绕多少"
    // 有绝对上限，而不是逐轮放宽。
    const baseLenM: number = baseEval.lengthM > 0
      ? baseEval.lengthM : RouteService.polylineLengthM(base.polyline)
    // 短中距离自动绕行保留原有成功率；只有用户手动尝试复杂路线时才限单次预算。
    const detourBudget: number = manualDetour
      ? Math.min(1, AVOID_WAYPOINT_LIMIT - fixed.length)
      : AVOID_WAYPOINT_LIMIT - fixed.length
    let bestRoute: RoutePlanItem = base
    let bestRemaining: number = baseEval.hitCount
    let bestClear: number = baseEval.clearM
    let bestHitIds: Array<string> = baseEval.hitIds.slice()
    let bestWaypoints: Array<mapCommon.LatLng> = []
    // 图搜索已经给出过一个候选（可能还有几个点位没避开）：把它作为起点，
    // 只要 navi 阶段拿不到更好的，就交付"图上那条最少经过的"——
    // 这比交付原始基准路线更有信息量，也让红圈落在真正评估过的路线上
    if (graphBest !== null) {
      bestRoute = engine.toPlanItem(graphBest, base)
      bestRemaining = graphBest.evaluation.hitCount
      bestClear = graphBest.evaluation.clearM
      bestHitIds = graphBest.evaluation.hitIds.slice()
    }
    // 交付最优与下一轮继续规避的参考路线分开：高净空旧风险可以更新前者，
    // 但不能把刚推进到的新风险平台覆盖掉；历史集合同时阻止 1807 <-> 3494 往返。
    let refineRoute: RoutePlanItem = bestRoute
    let refineHitIds: Array<string> = bestHitIds.slice()
    const refineRiskHistory: Set<string> = new Set<string>()
    refineRiskHistory.add(RouteService.riskPlateauKey(refineHitIds))
    // 绕远档候选：全程避开、但多走的里程超出常规预算（上限见 AVOID_FAR_MAX_EXTRA_RATIO）。
    // 不参与"当前最好"的比较——常规档找到之前搜索照常继续；只有最后没找到常规档才交付它。
    let farRoute: RoutePlanItem | null = null
    let farClearM: number = 0
    let farWaypoints: Array<mapCommon.LatLng> = []
    const keepFar = (ev: RouteEvaluation, route: RoutePlanItem,
      waypoints: Array<mapCommon.LatLng>, label: string): void => {
      if (!RouteService.polylinePassesWaypoints(route.polyline, fixed)) {
        logi('far detour rejected: ' + label + ' (fixed waypoint missed)')
        return
      }
      if (ev.hitCount !== 0 || !RouteService.isFarDetour(ev.lengthM, baseLenM)) {
        return
      }
      if (farRoute !== null && farRoute.distanceMeters <= route.distanceMeters) {
        return
      }
      farRoute = route
      farClearM = ev.clearM
      farWaypoints = waypoints
      logi('far detour kept: ' + label + ' ' + Math.round(ev.lengthM) + 'm (base '
        + Math.round(baseLenM) + 'm, +' + Math.round((ev.lengthM / baseLenM - 1) * 100) + '%)')
    }

    const knownRoads: Array<Array<mapCommon.LatLng>> = []
    knownRoads.push(base.polyline)
    if (extraBases !== undefined) {
      for (let i = 0; i < extraBases.length; i++) {
        if (extraBases[i] !== base) {
          knownRoads.push(extraBases[i].polyline)
        }
      }
    }
    const endGuardM: number = RouteService.endGuardRadiusM(origin, destination)
    const triedWaypointSets: Array<Array<mapCommon.LatLng>> = []
    let plans: number = 0
    // 精简预算（见 AVOID_SPREAD_CLUSTERS）：剩余命中跨了多个簇时，8 次 navi 补路
    // 要 20 秒以上，而每次补路都只能清掉其中一个簇，补到最后仍然是失败。
    const maxPlans: number = manualDetour ? 1
      : (reduced ? AVOID_SPREAD_MAX_PLANS : AVOID_LEGACY_MAX_PLANS)
    /**
     * 方向探测的独立预算。
     *
     * 【为什么必须独立】探测和按簇布点共用 maxPlans 时，只要预判分不出侧
     * （decided=0 → 退回 8 方位全扫），8 次预算在一次探测循环里就被烧光，
     * `plans < maxPlans` 让后面的按簇布点**一次都进不去**——而按簇布点
     * 才是唯一真正能把路线推离摄像头的手段。实测日志就是这个形态：
     * probe az 连打 8 次、legacy round / avoid build 各 0 次，结果"一个也没避开"。
     *
     * 探测只是"问路"，布点才是"绕路"，预算必须分开记。
     */
    const maxProbePlans: number = manualDetour ? 0
      : (reduced ? 0 : AVOID_PROBE_MAX_PLANS)
    let probes: number = 0
    /** 连续多少次探测没让命中数下降（用于早停，见探测循环里的说明） */
    let probeStale: number = 0
    const odM: number = distanceBetweenM(origin, destination)
    logi('legacy avoid START: bestRemaining=' + bestRemaining + ', budget=' + maxPlans
      + ', detourBudget=' + detourBudget + ', endGuard=' + Math.round(endGuardM)
      + 'm, od=' + Math.round(odM) + 'm')

    // ── 方向预判 → 定向探测 ──────────────────────────────────────
    // 在按簇布点之前，先弄清"摄像头在哪、该往哪侧绕"，再只往有依据的方位发探测。
    //
    // 【旧做法的问题】起点往 8 个方位（0/45/.../315°）各发一次 navi 请求，
    // 每次 2~4 秒，8 个方位扫完 AVOID_LEGACY_MAX_PLANS 预算就见底——
    // 后面真正该做的按簇布点一次都执行不到。而且盲扫不知道摄像头在哪一侧，
    // 常常在绕着摄像头的那一侧反复试错。
    //
    // 【新做法】先对每个簇做几何预判（簇中心 + 主方向 + 左右侧净空），
    // 只对"能分侧且明显能绕开"的簇，往它推荐侧的方位发探测点。
    // 探测结果仍然交给 navi 验证（我们只知道几何方向，不知道那里有没有路），
    // 但方位数量从 8 个降到 1~3 个，省下的预算留给按簇布点。
    //
    // 【为什么要探测而不是直接算】几何上算得出"左侧 240 米处净空 400 米"，
    // 但算不出"那里有没有一条能走的路"。navi 是唯一知道这件事的组件，
    // 所以预判只负责缩小搜索范围，不替代 navi 验证。
    let bearingPlan: BearingPlan | null = null
    if (bestRemaining > 0 && plans < maxPlans) {
      // activeHitsOnRoute 是整条折线 × 整个池子的同步比对，密集城区一次几十毫秒
      await yieldToUiIfDue('base-hits')
      const baseHits: Array<RouteHit> = RouteService.activeHitsOnRoute(base, pool)
      if (baseHits.length > 0) {
        const baseClusters: Array<RiskCluster> =
          sortClustersByWeight(analyzeRiskClusters(baseHits))
        // 周边活跃点位：净空必须对"所有点位"取最小距离，只看簇内会退化成恒等于
        // PROBE_SIDE_M 的自证循环（见 clearanceOfProbe 注释）。
        const poolCoords: Array<mapCommon.LatLng> = []
        for (let i = 0; i < pool.length; i++) {
          const ap: mapCommon.LatLng | null = pool[i].aligned
          if (ap !== null) {
            poolCoords.push(ap)
          }
        }
        bearingPlan = planClusterBearings(baseClusters, origin, destination, poolCoords)
        logi('cluster bearing plan: ' + bearingPlan.summary)
      }
    }
    if (bestRemaining > 0 && probes < maxProbePlans && bearingPlan !== null) {
      const scanRadiusM: number = 600
      // ── 探测目标：簇探针优先，起点盲扫兜底 ──────────────────────
      // ① 簇探针：距摄像头 PROBE_SIDE_M、垂直于行进方向。navi 会把它吸到那个位置最近
      //    的实际道路（小巷 / 辅路 / 平行街道），返回的折线带着那条路；折线并入本地
      //    路网图后，A* 才第一次拥有"小路"这个选项。这是唯一能把小路带进图的入口。
      // ② 起点沿方位 600 米：预判连探针都给不出来时的兜底。它的落点跟簇、跟横向通道
      //    都没关系，探到了也加不进有用的边——所以只当兜底，不当主力。
      const probePts: Array<mapCommon.LatLng> = []
      const probeTags: Array<string> = []
      // 「路名一变就停」的记账：同簇同侧探出隔壁那条路后就跳过更远的档
      let headCrossedCluster: number = -1
      let headCrossedSide: number = 0
      let headMainRoad: string = ''
      if (bearingPlan.probePoints.length > 0) {
        for (let i = 0; i < bearingPlan.probePoints.length; i++) {
          probePts.push(bearingPlan.probePoints[i])
          probeTags.push('簇探针#' + (i + 1))
        }
        logi('probe targets: ' + probePts.length + ' cluster probe(s)')      } else {
        let scanDirs: Array<number> = bearingPlan.probeAzimuths
        if (scanDirs.length === 0) {
          scanDirs = [0, 45, 90, 135, 180, 225, 270, 315]
          logi('bearing plan gave no probe target, fallback to full 8-direction scan (capped at '
            + maxProbePlans + ')')
        }
        for (let d = 0; d < scanDirs.length; d++) {
          const vec: Array<number> = vectorOfAzimuth(scanDirs[d])
          const probe: mapCommon.LatLng = RouteService.offsetLatLng(
            origin, vec[1] * scanRadiusM, vec[0] * scanRadiusM)
          // 兜底探测点要吸附到已知路网，避免落在小区院子里
          const snapped: mapCommon.LatLng | null = RouteService.snapToRoads(
            probe, knownRoads, origin)
          probePts.push(snapped === null ? probe : snapped)
          probeTags.push('az' + scanDirs[d] + '(' + azimuthLabel(scanDirs[d]) + ')')
        }
      }
      // ── 发请求前先筛掉"问了也白问"的探针 ──────────────────────────
      // 探测预算是 AVOID_PROBE_MAX_PLANS（远小于目标数），所以这里省的不是时间，
      // 而是别把名额浪费在"吸附回原路"的点上——让预算落到真有路可探的目标。
      // 吸附一次约 10ms（84 个并发约 950ms），比发一次 navi 算路便宜得多。
      const probeUsable: Array<boolean> = await RouteService.filterProbeTargets(
        context, probePts, probeTags, base.polyline)
      for (let d = 0; d < probePts.length && probes < maxProbePlans; d++) {
        // 吸附预筛已判定这个点问了也没用（见 filterProbeTargets）
        if (!probeUsable[d]) {
          continue
        }
        // 吸附/遍历已知折线是同步重活，每个探测点前都让一帧
        await yieldToUiIfDue('probe-snap')
        const probePt: mapCommon.LatLng = probePts[d]
        // 【路名一变就停】（与收尾补探同一口径）递进档同簇同侧一旦探出隔壁那条路，
        // 更远的档只会换来更长的绕行，直接跳过，把预算留给别的簇。
        const pCl: number = d < bearingPlan.probeClusterOf.length
          ? bearingPlan.probeClusterOf[d] : -1
        const pSide: number = d < bearingPlan.probeSideOf.length
          ? bearingPlan.probeSideOf[d] : 0
        if (pCl >= 0 && headCrossedCluster === pCl && headCrossedSide === pSide) {
          logi('probe ' + probeTags[d] + ': skip — cluster ' + pCl + '/' + pSide
            + ' already crossed, farther rungs waste budget')
          continue
        }
        if (isWaypointRequestTried([probePt], triedWaypointSets)) {
          continue
        }
        triedWaypointSets.push([probePt])
        probes++
        const plan: RoutePlanResult = await this.planFill(session, context, origin, destination,
          fixed.concat([probePt]))
        if (!plan.serviceOk || plan.routes.length === 0) {
          continue
        }
        const r0: RoutePlanItem = plan.routes[0]
        const r0Len: number = r0.distanceMeters > 0 ? r0.distanceMeters
          : RouteService.polylineLengthM(r0.polyline)
        const warpCheck: RouteWarpCheckResult = checkRouteWarp(r0.polyline, origin, destination)
        if (warpCheck.warped) {
          logi('probe ' + probeTags[d] + ': warped '
            + warpCheck.reason + ' len='
            + Math.round(warpCheck.routeLengthM) + 'm ratio=' + warpCheck.lengthRatio.toFixed(2) + ', skip')
          continue
        }
        // 首段方向：相对起点的位移，判断 navi 到底往哪走了
        const firstN: number = (r0.polyline[Math.min(12, r0.polyline.length - 1)].latitude
          - r0.polyline[0].latitude) * DEG_TO_RAD * EARTH_RADIUS_M
        const firstE: number = (r0.polyline[Math.min(12, r0.polyline.length - 1)].longitude
          - r0.polyline[0].longitude)
          * Math.cos(r0.polyline[0].latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
        const dirLabel: string = (firstN > 40 ? '北' : (firstN < -40 ? '南' : ''))
          + (firstE > 40 ? '东' : (firstE < -40 ? '西' : ''))
        // 【这一档探到的是不是隔壁那条路】判据同收尾补探：途经点没被吸附 + 路名与主路不同。
        // 主路名取基准路线在同一位置的路名（只在第一次需要时算一次，基准不会变）。
        const headProbeRoad: string = RouteService.routeRoadNameAt(r0.roadSegments, probePt)
        if (headMainRoad.length === 0) {
          headMainRoad = RouteService.routeRoadNameAt(base.roadSegments, probePt)
        }
        const headProbeHit: RouteHit | null = RouteService.closestOnPolyline(
          probePt, r0.polyline, probePt, undefined, undefined)
        const headGapM: number = headProbeHit === null ? Number.MAX_VALUE : headProbeHit.cameraOffsetM
        const headSnapped: boolean = headGapM > WAYPOINT_ACCEPT_M
        const headCrossed: boolean = !headSnapped && headProbeRoad.length > 0
          && headMainRoad.length > 0 && headProbeRoad !== headMainRoad
        // 探测折线无条件进图：探测的目的是"让图知道有这条路"，不是"立刻选它"。
        // 贴边/递进探针问 navi"旁边那条辅路能不能走"，navi 返回的折线就是答案——
        // 即使它命中数没改善（绕不开全部点位），A* 后续拼路时仍可能用到其中一段。
        // 原来只把"被采纳"或"朝南"的候选进图，其余扔进 keepFar 当废稿，
        // 等于花 2~4 秒问来的答案从没进过图，A* 永远不知道有小路。
        // 翘曲候选已在上面被 skip，走到这里的折线都过了一遍 sanity check。
        engine.addSourcesAndRebuild([r0])
        const ev: RouteEvaluation = evaluator.evaluate(r0.polyline, r0.roadSegments)
        // 中间断言：探测出来的候选如果比当前最好结果更差，立即剪掉。
        // 探测阶段每条候选都要花一次 navi 请求，剪枝省下的是最有价值的那部分预算。
        const riskChanged: boolean = RouteService.changesRiskPlateau(ev, bestRemaining, refineHitIds)
        const riskKey: string = RouteService.riskPlateauKey(ev.hitIds)
        const refineAdvanced: boolean = riskChanged && !refineRiskHistory.has(riskKey)
        const hitImproved: boolean = ev.hitCount < bestRemaining
        // 交付判据带里程预算：命中更少但多绕太远的不换（见 deliveryImproves）
        const deliveryBetter: boolean = RouteService.deliveryImproves(
          ev, bestRemaining, bestClear, baseLenM)
        const refineBetter: boolean = hitImproved || refineAdvanced
          || (deliveryBetter && riskKey === RouteService.riskPlateauKey(refineHitIds))
        const verdict: RoutePruneResult = RouteService.judgeCandidate(ev, bestRemaining)
        logi('probe ' + probeTags[d] + '@' + probePt.latitude.toFixed(5) + ','
          + probePt.longitude.toFixed(5) + ': ' + Math.round(r0Len) + 'm'
          + ', head=' + dirLabel + '(N' + Math.round(firstN) + ',E' + Math.round(firstE) + ')'
          + ', hits=' + ev.hitCount + ', clear='
          + Math.round(Math.min(ev.clearM, 99999)) + 'm'
          + ' [' + verdict.reason + ']'
          + (riskChanged ? ' [refine risk: ' + refineHitIds.join(',')
            + ' -> ' + ev.hitIds.join(',') + (refineAdvanced ? ', new' : ', already tried') + ']' : '')
          + ' [road@probe=' + (headProbeRoad.length === 0 ? '?' : headProbeRoad.slice(0, 14))
          + (headSnapped ? ' SNAPPED' : (headCrossed ? ' CROSSED' : '')) + ']'
          + (hitImproved ? ' <<< BETTER' : ''))
        // ── 按边际收益早停 ────────────────────────────────────────
        // 固定预算是在瞎猜：实测 28.6km 那条 OD 探 8 次全是 hits 17~24（基准 15），
        // 15.5km 那条探 24 次也没清零——预算加多少都换不来解，只是让用户多等。
        // 反过来，能探出解的时候第一次就会让命中数下降。
        // 所以判据改成"连续几次探测都没让命中数下降就收手"：有解的 OD 会一直探到
        // 改善为止（上限仍是 AVOID_PROBE_MAX_PLANS），无解的 OD 三次就停。
        // 阈值取 3 而不是 2：前两次恰好都撞在远档上、第三次才探到隔壁路的情况存在，
        // 留一次容错。
        if (hitImproved) {
          probeStale = 0
        } else {
          probeStale++
        }
        if (probeStale >= PROBE_STALE_LIMIT) {
          logi('probe early stop: ' + probeStale + ' consecutive probe(s) with no gain, '
            + 'remaining ' + (probePts.length - d - 1) + ' target(s) skipped')
          break
        }
        if (!verdict.keep && !refineAdvanced) {
          continue
        }
        if (deliveryBetter) {
          bestRemaining = ev.hitCount
          bestClear = ev.clearM
          bestHitIds = ev.hitIds.slice()
          bestRoute = r0
          bestWaypoints = [probePt]
          // 采纳了才记"这一侧已换路"：被否掉的候选不能用来证明"隔壁没路"。
          if (headCrossed && pCl >= 0) {
            headCrossedCluster = pCl
            headCrossedSide = pSide
            logi('probe ' + probeTags[d] + ': cluster ' + pCl + '/' + pSide
              + ' crossed to "' + headProbeRoad.slice(0, 14) + '" — farther rungs skipped')
          }
        } else {
          keepFar(ev, r0, [probePt], 'probe ' + probeTags[d])
        }
        if (refineBetter) {
          refineRoute = r0
          refineHitIds = ev.hitIds.slice()
          refineRiskHistory.add(riskKey)
        }
        // （进图已挪到评估前，所有探测折线无条件进图，见上方注释）
        if (bestRemaining === 0) {
          break
        }
      }
    }

    // 两轮形态 × 左右两侧，每侧取净空最好的角度档
    //
    // 【侧别顺序按预判排】预判给出了明确推荐侧时，先试推荐侧：
    // 每侧要扫 4~6 个角度档且每档都重规划，先试错侧会白烧 2~4 次预算。
    // 预判分不出侧（0）时保持原来的"左先右后"顺序，不做无依据的猜测。
    const sideOrder: Array<number> = [1, -1]
    if (bearingPlan !== null) {
      let leftVotes: number = 0
      let rightVotes: number = 0
      for (let i = 0; i < bearingPlan.bearings.length; i++) {
        const cb: ClusterBearing = bearingPlan.bearings[i]
        if (cb.preferredSide > 0) {
          leftVotes += cb.viable ? 2 : 1
        } else if (cb.preferredSide < 0) {
          rightVotes += cb.viable ? 2 : 1
        }
      }
      if (rightVotes > leftVotes) {
        sideOrder[0] = -1
        sideOrder[1] = 1
      }
      logi('legacy side order: ' + (sideOrder[0] > 0 ? 'L first' : 'R first')
        + ' (bearing votes L=' + leftVotes + ' R=' + rightVotes + ')')
    }
    let switchToFinal: boolean = false
    // 第二轮是"铺开档"（AVOID_SWEEP_ANGLES_SPREAD），长途 OD 不跑：预算只有 2 次，
    // 跑第二轮的代价是挤掉第一轮里更有希望的方位。
    const maxRounds: number = reduced ? 1 : AVOID_MAX_ROUNDS
    for (let round = 1; round <= maxRounds && !switchToFinal; round++) {
      if (bestRemaining === 0 || plans >= maxPlans) {
        break
      }
      const spread: boolean = round === 2
      for (let side = 0; side < sideOrder.length && !switchToFinal; side++) {
        if (bestRemaining === 0 || plans >= maxPlans) {
          break
        }
        const sideValue: number = sideOrder[side]
        const anglesDeg: Array<number> = spread ? AVOID_SWEEP_ANGLES_SPREAD : AVOID_SWEEP_ANGLES_BUMP
        let strategy: AvoidStrategy | null = null
        for (let a = 0; a < anglesDeg.length; a++) {
          // buildDetourWaypoints 每个角度档都要在折线上做偏移扫描 + 净空复算，
          // 单档几十毫秒；每侧 4~6 档 × 2 侧 × 2 轮连着跑，中间不让帧就冻住
          await yieldToUiIfDue('detour-angles')
          const s: AvoidStrategy = RouteService.buildDetourWaypoints(
            base, pool, origin, destination, sideValue, fixed, spread, anglesDeg[a], spec,
            endGuardM, knownRoads, false, false, index)
          if (s.waypoints.length === 0) {
            logi('legacy round ' + round + ' side ' + (sideValue > 0 ? 'L' : 'R')
              + ' angle ' + anglesDeg[a] + ': no waypoint')
            continue
          }
          if (strategy === null || s.clearM > strategy.clearM) {
            strategy = s
          }
          if (s.clearM >= WPT_ESCAPE_M) {
            break
          }
        }
        if (strategy === null || strategy.waypoints.length > detourBudget) {
          logi('legacy round ' + round + ' side ' + (sideValue > 0 ? 'L' : 'R')
            + ': strategy=' + (strategy === null ? 'null'
              : 'wpt=' + strategy.waypoints.length + '/budget ' + detourBudget))
          continue
        }
        if (isWaypointRequestTried(strategy.waypoints, triedWaypointSets)) {
          logi('legacy round ' + round + ' side ' + (sideValue > 0 ? 'L' : 'R')
            + ': waypoint set already tried')
          continue
        }
        triedWaypointSets.push(strategy.waypoints.slice())
        plans++
        const plan: RoutePlanResult = await this.planFill(session, context, origin, destination,
          fixed.concat(strategy.waypoints))
        if (!plan.serviceOk || plan.routes.length === 0) {
          continue
        }
        RouteService.collectRoads(knownRoads, plan.routes)
        // 新折线并入图：navi 补出的这条路可能就是图上缺的那条绕行通道。
        // 但只收"不畸变"的——被途经点拽进小区院子的折线没有路网价值，
        // 并入图只会让后续重搜在错误的路线上白费几秒。
        const freshRoutes: Array<RoutePlanItem> = []
        for (let r = 0; r < plan.routes.length; r++) {
          const cand: RoutePlanItem = plan.routes[r]
          const lengthM: number = cand.distanceMeters > 0 ? cand.distanceMeters
            : RouteService.polylineLengthM(cand.polyline)
          const warpCheck: RouteWarpCheckResult = checkRouteWarp(cand.polyline, origin, destination)
          if (warpCheck.warped) {
            logi('legacy navi route[' + r + '] rejected as warped: ' + warpCheck.reason
              + ' len=' + Math.round(warpCheck.routeLengthM)
              + 'm ratio=' + warpCheck.lengthRatio.toFixed(2) + ', skip graph rebuild')
            continue
          }
          freshRoutes.push(cand)
          const ev: RouteEvaluation = evaluator.evaluate(cand.polyline, cand.roadSegments)
          // 中间断言：命中的轨迹还没被评估过就先判一次——
          // freshRoutes 已经收下（并入图有价值，与它能不能交付无关），
          // 但"值不值得作为交付候选 / 值不值得再重搜一次"由断言决定。
          // 这里不再重复评估，直接把已有的 ev 交给断言判断阈值。
          const riskChanged: boolean = RouteService.changesRiskPlateau(ev, bestRemaining, refineHitIds)
          const riskKey: string = RouteService.riskPlateauKey(ev.hitIds)
          const refineAdvanced: boolean = riskChanged && !refineRiskHistory.has(riskKey)
          const hitImproved: boolean = ev.hitCount < bestRemaining
          const deliveryBetter: boolean = RouteService.deliveryImproves(
            ev, bestRemaining, bestClear, baseLenM)
          const refineBetter: boolean = hitImproved || refineAdvanced
            || (deliveryBetter && riskKey === RouteService.riskPlateauKey(refineHitIds))
          const verdict: RoutePruneResult = RouteService.judgeCandidate(ev, bestRemaining)
          if (refineAdvanced || hitImproved) {
            // 命中下降或风险平台变化都应立即转向最新路线收尾，避免基础轮耗尽预算。
            switchToFinal = true
          }
          logi('legacy navi route[' + r + ']: ' + Math.round(lengthM) + 'm, hits='
            + ev.hitCount + ', clear=' + Math.round(Math.min(ev.clearM, 99999)) + 'm'
            + ' [' + verdict.reason + ']'
            + (riskChanged ? ' [refine risk: ' + refineHitIds.join(',')
              + ' -> ' + ev.hitIds.join(',') + (refineAdvanced ? ', new' : ', already tried') + ']' : ''))
          if (!verdict.keep && !refineAdvanced) {
            continue
          }
          if (deliveryBetter) {
            bestRemaining = ev.hitCount
            bestClear = ev.clearM
            bestHitIds = ev.hitIds.slice()
            bestRoute = cand
            bestWaypoints = strategy.waypoints.slice()
          } else {
            keepFar(ev, cand, strategy.waypoints.slice(), 'waypoint plan')
          }
          if (refineBetter) {
            refineRoute = cand
            refineHitIds = ev.hitIds.slice()
            refineRiskHistory.add(riskKey)
          }
        }
        // 新道路是否直接变优与“组合后能否避开”是两件事：只要图实际变化就重搜
        const graphChanged: boolean = freshRoutes.length > 0 && engine.addSourcesAndRebuild(freshRoutes)
        if (graphChanged && bestRemaining > 0) {
          const re: GraphCandidate | null = await engine.planFromGraph(2, 300)
          // 畸变候选已在 planFromGraph 内部过滤（见 SmartRoutePlanningEngine.pickBest）
          if (re !== null) {
            const ev: RouteEvaluation = re.evaluation
            const riskChanged: boolean = RouteService.changesRiskPlateau(ev, bestRemaining, refineHitIds)
            const riskKey: string = RouteService.riskPlateauKey(ev.hitIds)
            const refineAdvanced: boolean = riskChanged && !refineRiskHistory.has(riskKey)
            const hitImproved: boolean = ev.hitCount < bestRemaining
            const deliveryBetter: boolean = RouteService.deliveryImproves(
              ev, bestRemaining, bestClear, baseLenM)
            const refineBetter: boolean = hitImproved || refineAdvanced
              || (deliveryBetter && riskKey === RouteService.riskPlateauKey(refineHitIds))
            logi('graph re-search after navi fill: hits=' + ev.hitCount
              + ', clear=' + Math.round(Math.min(ev.clearM, 99999)) + 'm'
              + ', risk=' + ev.hitIds.join(',') + ', delivery=' + deliveryBetter
              + ', refine=' + refineBetter + (riskChanged && !refineAdvanced ? ' (old platform)' : ''))
            if (deliveryBetter) {
              bestRemaining = ev.hitCount
              bestClear = ev.clearM
              bestHitIds = ev.hitIds.slice()
              bestRoute = engine.toPlanItem(re, base)
              bestWaypoints = []
            } else {
              keepFar(ev, engine.toPlanItem(re, base), [], 'graph re-search')
            }
            if (refineBetter) {
              refineRoute = engine.toPlanItem(re, base)
              refineHitIds = ev.hitIds.slice()
              refineRiskHistory.add(riskKey)
            }
          }
        }
        if (bestRemaining === 0) {
          break
        }
        if (switchToFinal) {
          logi('legacy -> final early: new risk=' + refineHitIds.join(',')
            + ', plans=' + plans + '/' + maxPlans)
          break
        }
      }
    }

    // ── 收尾轮：针对"当前 refining 参考路线"上真正剩下的点位再绕一次 ──────────
    //
    // 【为什么必须有这一轮】前两轮都是围绕**基准路线**的簇布点，但每轮
    // 拿到的候选常常"绕出去了又绕回来"——失败点位已不在基准簇覆盖范围内
    // （路线变了，命中位置也跟着变）。收尾轮以 refineRoute 为参考重新聚类，
    // 只针对**真正没绕开的那些点位**布点，不再对已解决的簇反复试。
    //
    // 【预算从哪来】主补路和收尾共用 maxPlans；发现新风险平台会提前切入收尾。
    // 收尾只受同一预算约束，每次都用最新 refineRoute 重新布点，风险从 A 变为 B 后，
    // 下一次请求直接处理 B，不再继续消耗在已经解决的 A 上。
    if (bestRemaining > 0 && plans < maxPlans) {
      const remainHits: Array<RouteHit> = RouteService.activeHitsOnRoute(refineRoute, pool)
      if (remainHits.length > 0) {
        const remainClusters: Array<RiskCluster> =
          sortClustersByWeight(analyzeRiskClusters(remainHits))
        logi('final round: ' + remainClusters.length + ' remaining cluster(s) on refine route'
          + ' (hits=' + remainHits.length + ', budget left=' + (maxPlans - plans) + ')'
          + ', risk=' + refineHitIds.join(',') + ', ' + describeClusters(remainClusters))
        let finalPlans: number = 0
        for (let round = 1; round <= maxPlans && plans < maxPlans; round++) {
          const spread: boolean = round >= 2
          logi('final round ' + round + ' target: risk=' + refineHitIds.join(',')
            + ', plans=' + plans + '/' + maxPlans)
          for (let side = 0; side < sideOrder.length && plans < maxPlans; side++) {
            const sideValue: number = sideOrder[side]
            const anglesDeg: Array<number> = spread
              ? AVOID_SWEEP_ANGLES_SPREAD : AVOID_SWEEP_ANGLES_BUMP
            let strategy: AvoidStrategy | null = null
            for (let a = 0; a < anglesDeg.length; a++) {
              // 与 legacy 轮同样：每个角度档都是一次折线偏移 + 净空复算的同步块
              await yieldToUiIfDue('final-detour-angles')
              // 关键差别：参考路线传 refineRoute，不能被交付最优的旧风险路线覆盖
              const s: AvoidStrategy = RouteService.buildDetourWaypoints(
                refineRoute, pool, origin, destination, sideValue, fixed, spread,
                anglesDeg[a], spec, endGuardM, knownRoads, true, spread, index)
              if (s.waypoints.length === 0) {
                continue
              }
              // 在角度扫描内部排除近重复请求，让下一轮预算落到不同通道，而不是直接跳过本侧。
              if (isWaypointRequestTried(s.waypoints, triedWaypointSets)) {
                logi('final round ' + round + ' side ' + (sideValue > 0 ? 'L' : 'R')
                  + ' angle ' + anglesDeg[a] + ': near duplicate, try next angle')
                continue
              }
              if (strategy === null || s.clearM > strategy.clearM) {
                strategy = s
              }
              if (s.clearM >= WPT_ESCAPE_M) {
                break
              }
            }
            if (strategy === null || strategy.waypoints.length > detourBudget) {
              continue
            }
            if (isWaypointRequestTried(strategy.waypoints, triedWaypointSets)) {
              logi('final round ' + round + ' side ' + (sideValue > 0 ? 'L' : 'R')
                + ': waypoint set already tried')
              continue
            }
            triedWaypointSets.push(strategy.waypoints.slice())
            plans++
            finalPlans++
            const plan: RoutePlanResult = await this.planFill(session, context, origin, destination,
          fixed.concat(strategy.waypoints))
            if (!plan.serviceOk || plan.routes.length === 0) {
              continue
            }
            RouteService.collectRoads(knownRoads, plan.routes)
            const fresh: Array<RoutePlanItem> = []
            for (let r = 0; r < plan.routes.length; r++) {
              const cand: RoutePlanItem = plan.routes[r]
              const warpCheck: RouteWarpCheckResult =
                checkRouteWarp(cand.polyline, origin, destination)
              if (warpCheck.warped) {
                continue
              }
              fresh.push(cand)
              const ev: RouteEvaluation = evaluator.evaluate(cand.polyline, cand.roadSegments)
              const riskChanged: boolean = RouteService.changesRiskPlateau(
                ev, bestRemaining, refineHitIds)
              const riskKey: string = RouteService.riskPlateauKey(ev.hitIds)
              const refineAdvanced: boolean = riskChanged && !refineRiskHistory.has(riskKey)
              const hitImproved: boolean = ev.hitCount < bestRemaining
              const deliveryBetter: boolean = RouteService.deliveryImproves(
                ev, bestRemaining, bestClear, baseLenM)
              const refineBetter: boolean = hitImproved || refineAdvanced
                || (deliveryBetter && riskKey === RouteService.riskPlateauKey(refineHitIds))
              logi('final round ' + round + ' side ' + (sideValue > 0 ? 'L' : 'R')
                + ' route[' + r + ']: hits=' + ev.hitCount
                + ', clear=' + Math.round(Math.min(ev.clearM, 99999)) + 'm'
                + (riskChanged ? ', refine risk=' + refineHitIds.join(',') + '->' + ev.hitIds.join(',')
                  + (refineAdvanced ? ' (new)' : ' (already tried)') : ''))
              if (deliveryBetter) {
                bestRemaining = ev.hitCount
                bestClear = ev.clearM
                bestHitIds = ev.hitIds.slice()
                bestRoute = cand
                bestWaypoints = strategy.waypoints.slice()
              } else {
                keepFar(ev, cand, strategy.waypoints.slice(), 'final round plan')
              }
              if (refineBetter) {
                refineRoute = cand
                refineHitIds = ev.hitIds.slice()
                refineRiskHistory.add(riskKey)
              }
            }
            const graphChanged: boolean = fresh.length > 0 && engine.addSourcesAndRebuild(fresh)
            if (graphChanged && bestRemaining > 0) {
              const re: GraphCandidate | null = await engine.planFromGraph(2, 300)
              // 畸变候选已在 planFromGraph 内部过滤（见 SmartRoutePlanningEngine.pickBest）
              if (re !== null) {
                const ev: RouteEvaluation = re.evaluation
                const riskChanged: boolean = RouteService.changesRiskPlateau(ev, bestRemaining, refineHitIds)
                const riskKey: string = RouteService.riskPlateauKey(ev.hitIds)
                const refineAdvanced: boolean = riskChanged && !refineRiskHistory.has(riskKey)
                const hitImproved: boolean = ev.hitCount < bestRemaining
                const deliveryBetter: boolean = RouteService.deliveryImproves(
                  ev, bestRemaining, bestClear, baseLenM)
                const refineBetter: boolean = hitImproved || refineAdvanced
                  || (deliveryBetter && riskKey === RouteService.riskPlateauKey(refineHitIds))
                logi('graph re-search after final fill: hits=' + ev.hitCount
                  + ', clear=' + Math.round(Math.min(ev.clearM, 99999)) + 'm'
                  + ', risk=' + ev.hitIds.join(',') + ', delivery=' + deliveryBetter
                  + ', refine=' + refineBetter + (riskChanged && !refineAdvanced ? ' (old platform)' : ''))
                if (deliveryBetter) {
                  bestRemaining = ev.hitCount
                  bestClear = ev.clearM
                  bestHitIds = ev.hitIds.slice()
                  bestRoute = engine.toPlanItem(re, base)
                  bestWaypoints = []
                } else {
                  keepFar(ev, engine.toPlanItem(re, base), [], 'graph re-search after final fill')
                }
                if (refineBetter) {
                  refineRoute = engine.toPlanItem(re, base)
                  refineHitIds = ev.hitIds.slice()
                  refineRiskHistory.add(riskKey)
                }
              }
            }
            if (bestRemaining === 0) {
              break
            }
          }
          if (bestRemaining === 0) {
            break
          }
        }
        logi('final round done: ' + finalPlans + ' plan(s), remaining=' + bestRemaining)
      }
    }

    // ── 收尾补探：对"最终还剩下的点位"贴边问一次 navi ──────────────────────
    //
    // 【为什么必须单独一轮】开头的簇探针预算只有 2 次，会被"第一个挡路的簇"吃光，
    // 真正卡住交付的那台点位一次都没被问过。实测：基础路线 offset=1m 命中
    // json-cam-4757，两次探针全打在北边另一个簇上，最后仍以 4757 收场。
    //
    // 【为什么是贴边而不是绕远】点位常常就在路中线上（offset=1m），绕开它只需要
    // 走旁边那条辅路/巷子——几十米的事。240 米的探针会得到几公里的绕行，
    // 用户要的是"能避开就行"，不是"越绕越好"。所以这一轮只用近距档。
    //
    // 【预算给到 4 而不是 2】planClusterBearings 现在先给贴边档（22 米，主路旁那条
    // 辅路），每簇两侧各一个点。预算是 2 时会被第一簇两侧吃光，万一辅路不在这一簇
    // 对应的路段上，这一轮就白跑了。给 4 能覆盖"贴边档两侧 + 下一簇贴边档"，
    // 仍是纯本地几何 + 最多 4 次 navi，代价可控。
    if (bestRemaining > 0) {
      await yieldToUiIfDue('final-near-probe')
      const remHits: Array<RouteHit> =
        RouteService.activeHitsOnRoute(bestRoute, pool)
      if (remHits.length > 0) {
        const remOthers: Array<mapCommon.LatLng> = []
        for (let i = 0; i < pool.length; i++) {
          const ap: mapCommon.LatLng | null = pool[i].aligned
          if (ap !== null) {
            remOthers.push(ap)
          }
        }
        const remPlan: BearingPlan = planClusterBearings(
          sortClustersByWeight(analyzeRiskClusters(remHits)), origin, destination, remOthers)
        logi('final near probe: ' + remPlan.probePoints.length + ' target(s) for '
          + remHits.length + ' remaining hit(s) [' + remPlan.summary + ']')
        let probed: number = 0
        const finProbeBudget: number = 4
        // 【路名一变就停】递进档（12/22/35/55/80/120 米）的判据不是距离，是"跨出这条路没有"。
        // 同一簇、同一侧：一旦有一档探出了与主路不同的路名，说明隔壁那条路已经找到了，
        // 更远的档只会给出更长的绕行（实测 22 米没出育知东路，先探 240 米反而得到几公里绕行）。
        // 所以记下"这个簇这一侧已经成功换路"，后续同簇同侧的更远档直接跳过。
        // 判据为空串时（图搜索候选没有分段信息）不能当成"换了路"，必须继续往外探。
        const mainRoadByIdx: Map<number, string> = new Map<number, string>()
        let crossedCluster: number = -1
        let crossedSide: number = 0
        for (let i = 0; i < remPlan.probePoints.length && probed < finProbeBudget; i++) {
          const pt: mapCommon.LatLng = remPlan.probePoints[i]
          const clIdx: number = remPlan.probeClusterOf === undefined
            ? -1 : remPlan.probeClusterOf[i]
          const sideFlag: number = remPlan.probeSideOf === undefined ? 0 : remPlan.probeSideOf[i]
          if (clIdx >= 0 && clIdx === crossedCluster && sideFlag === crossedSide) {
            logi('final near probe: skip ' + clIdx + '/' + sideFlag
              + ' — already crossed this road, farther rungs waste budget')
            continue
          }
          if (isWaypointRequestTried([pt], triedWaypointSets)) {
            continue
          }
          triedWaypointSets.push([pt])
          plans++
          const cand: RoutePlanResult = await this.planFill(session, context, origin, destination,
          fixed.concat([pt]))
          if (!cand.serviceOk || cand.routes.length === 0) {
            continue
          }
          probed++
          const c0: RoutePlanItem = cand.routes[0]
          // 辅路探针有没有被 navi 吸到辅路上：贴边档只有 22 米，若 navi 返回的折线
          // 仍原路从设备旁边走（净空还是几米），说明这条侧向上根本没有独立道路，
          // 该换另一侧，而不是加预算在这一侧重试。
          const probeRoadName: string = RouteService.routeRoadNameAt(c0.roadSegments, pt)
          // 【途经点生效校验】navi 对"路网上没有对应几何"的途经点是静默吸附的：
          // 接口 success、折线完整，但压根没经过我们摆的那个点（它被拉回最近的主路）。
          // 这一轮探针就白问了——不能当成"这条路探过了，不行"，否则会得出
          // "辅路走不通"的假结论，实际是"根本没去辅路"。
          const probeHit: RouteHit | null = RouteService.closestOnPolyline(
            pt, c0.polyline, pt, undefined, undefined)
          const probeGapM: number = probeHit === null ? Number.MAX_VALUE : probeHit.cameraOffsetM
          const probeIgnored: boolean = probeGapM > WAYPOINT_ACCEPT_M
          // 【这一档是不是真的换到了隔壁那条路】两个条件同时成立才算：
          //   ① 途经点没被 navi 吸附回主路（gap ≤ 容差）；② 探针处的路名与主路不同。
          // 主路名取自基准路线在同一位置的路名——它必须**每簇现取一次**，不能跨簇复用。
          let roadNote: string = ''
          let mainRoadName: string = ''
          if (clIdx >= 0) {
            const cached: string | undefined = mainRoadByIdx.get(clIdx)
            if (cached === undefined) {
              mainRoadName = bestRoute === null ? ''
                : RouteService.routeRoadNameAt(bestRoute.roadSegments, pt)
              mainRoadByIdx.set(clIdx, mainRoadName)
            } else {
              mainRoadName = cached
            }
          }
          let crossed: boolean = false
          if (probeIgnored) {
            roadNote = ' [waypoint snapped back, verdict void]'
          } else if (probeRoadName.length > 0 && mainRoadName.length > 0) {
            if (probeRoadName === mainRoadName) {
              roadNote = ' [same road as base, go farther]'
            } else {
              crossed = true
              roadNote = ' [==> crossed to "' + probeRoadName.slice(0, 14) + '"]'
            }
          }
          logi('final near probe #' + probed + ' cluster=' + clIdx + '/' + sideFlag
            + ' road@probe=' + (probeRoadName.length === 0 ? '?' : probeRoadName.slice(0, 18))
            + ' vs base=' + (mainRoadName.length === 0 ? '?' : mainRoadName.slice(0, 18))
            + ' gap=' + (probeIgnored ? '>' + WAYPOINT_ACCEPT_M + 'm IGNORED' : Math.round(probeGapM) + 'm')
            + roadNote)
          const warp: RouteWarpCheckResult = checkRouteWarp(c0.polyline, origin, destination)
          if (warp.warped) {
            logi('final near probe #' + probed + ': warped, skip')
            continue
          }
          // 折线先进图：这一轮问出来的那条"贴着的路"就是后面定向禁行的解空间
          engine.addSourcesAndRebuild([c0])
          const ev: RouteEvaluation = evaluator.evaluate(c0.polyline, c0.roadSegments)
          // 命中更少但多绕太远的不采纳：这一轮问的是"贴着走的下一条路"，
          // 正常只多几十米。实测基准 2285m，成功那条 2354m（+69m）；
          // 同一轮另一侧给出的 3103m 就该被挡住。
          const adopt: boolean = RouteService.deliveryImproves(
            ev, bestRemaining, bestClear, baseLenM)
          logi('final near probe #' + probed + '@' + pt.latitude.toFixed(5) + ','
            + pt.longitude.toFixed(5) + ': ' + Math.round(ev.lengthM) + 'm hits=' + ev.hitCount
            + ' clear=' + Math.round(Math.min(ev.clearM, 99999)) + 'm'
            + (probeIgnored ? ' [途经点被 navi 吸附回主路，这次没真正探到，结论不作数]' : '')
            + (adopt ? ' <<< BETTER'
              : (ev.hitCount < bestRemaining ? ' [命中更少但超里程预算，不采纳]' : '')))
          if (adopt) {
            bestRemaining = ev.hitCount
            bestClear = ev.clearM
            bestHitIds = ev.hitIds.slice()
            bestRoute = c0
            bestWaypoints = [pt]
            // 只有"这条候选被采纳"时才认定换路成功：没采纳的候选要么绕太远、要么没更好，
            // 用它去掐掉同簇更远的档，等于用一条被否掉的路证明"隔壁没路"。
            if (crossed && clIdx >= 0) {
              crossedCluster = clIdx
              crossedSide = sideFlag
              logi('final near probe: cluster ' + clIdx + '/' + sideFlag
                + ' crossed — farther rungs on this side will be skipped')
            }
          } else {
            keepFar(ev, c0, [pt], 'final near probe #' + probed)
          }
          if (bestRemaining === 0) {
            break
          }
        }
      }
    }

    // ── 最后一搏：把"真正剩下的那几个点位"设成禁区，在图上再搜一次 ────────────
    //
    // 【为什么放在 navi 之后而不是之前】前面所有轮次都在用"布途经点 → 让 navi 重算"
    // 的方式要新路，每次 2~4 秒；这里是一次纯本地的图搜索，几十毫秒。
    // 到这一步图已经被 navi 补过好几轮（新折线都并进去了），覆盖范围是全程最大的，
    // 定向禁行在这个图上最有可能一次搜出解——而且不花网络请求。
    //
    // 【为什么只禁 bestHitIds】这是"当前最好路线上真正剩下的点位"（交付口径 + 拍向）。
    // 禁掉它们再搜，等于直接问"有没有一条路能绕开这几台设备"；
    // 禁得越少，解空间越大，搜出来的路线越短。
    if (bestRemaining > 0 && bestHitIds.length > 0
      && bestHitIds.length <= AVOID_TARGETED_BAN_MAX) {
      await yieldToUiIfDue('targeted-ban-final')
      const targeted: GraphCandidate | null =
        await engine.planAvoidingCameras(bestHitIds, AVOID_TARGETED_BAN_K, 300)
      if (targeted === null) {
        logi('final targeted ban: no usable candidate (banned ' + bestHitIds.length + ': '
          + bestHitIds.join(',') + ')')
      } else {
        // 里程容忍度与第一级同一口径：只少经过一台设备却多绕三公里，不值得交付
        const bestLenM: number = RouteService.polylineLengthM(bestRoute.polyline)
        const extraM: number = targeted.evaluation.lengthM - bestLenM
        const allowanceM: number = Math.min(bestLenM * AVOID_TARGETED_MAX_EXTRA_RATIO,
          AVOID_TARGETED_MAX_EXTRA_M)
        const accepted: boolean = targeted.evaluation.hitCount === 0 && extraM <= allowanceM
        logi('final targeted ban: hits ' + bestRemaining + ' -> '
          + targeted.evaluation.hitCount + ', ' + Math.round(targeted.evaluation.lengthM) + 'm'
          + ' (+' + Math.round(extraM) + 'm / allowed ' + Math.round(allowanceM) + 'm)'
          + ' (banned ' + bestHitIds.length + ')'
          + (accepted ? ' <<< ADOPTED' : ' (not adopted)'))
        if (accepted) {
          bestRemaining = 0
          bestClear = targeted.evaluation.clearM
          bestHitIds = []
          bestRoute = engine.toPlanItem(targeted, base)
          bestWaypoints = []
        } else {
          keepFar(targeted.evaluation, engine.toPlanItem(targeted, base), [], 'final targeted ban')
        }
      }
    }


    const deliveredClear: number = bestClear
    const deliveredWarp: RouteWarpCheckResult = checkRouteWarp(bestRoute.polyline, origin, destination)
    // 常规档没找到、但留有一条"绕远全避开"的路线：交付它（同样算已避开）
    if (bestRemaining > 0 && farRoute !== null) {
      const farOnly: RoutePlanItem = farRoute
      const farWarp: RouteWarpCheckResult = checkRouteWarp(farOnly.polyline, origin, destination)
      if (!farWarp.warped && RouteService.polylinePassesWaypoints(farOnly.polyline, fixed)) {
        const farLenM: number = RouteService.polylineLengthM(farOnly.polyline)
        RouteService.markDeliveredClean(farOnly, baseEval.hitCount)
        logi('avoid plan [' + spec.value + '] delivered as far detour: ' + Math.round(farLenM)
          + 'm (base ' + Math.round(baseLenM) + 'm), navi plans=' + plans + '/' + maxPlans)
        return {
          route: farOnly,
          evaluatedRoute: farOnly,
          success: true,
          baseActiveCount: baseEval.hitCount,
          routeActiveCount: 0,
          waypoints: farWaypoints,
          failedClusters: [],
          mode: spec.value,
          minClearM: farClearM,
          requiredClearM: spec.minClearM,
          validation: validator.validate(farOnly.polyline, false, farOnly.roadSegments),
          farDetour: true,
          extraRatio: baseLenM > 0 ? farLenM / baseLenM - 1 : 0
        }
      }
    }
    const bestPassesFixed: boolean = RouteService.polylinePassesWaypoints(bestRoute.polyline, fixed)
    if (bestRoute === base || bestRemaining > 0 || deliveredWarp.warped || !bestPassesFixed) {
      logi('avoid plan [' + spec.value + '] failed: remaining ' + bestRemaining
        + ' (base ' + baseEval.hitCount + '), clear='
        + Math.round(Math.min(deliveredClear, 99999)) + 'm, navi plans=' + plans
        + '/' + maxPlans + ', pool=' + poolSize
        + (deliveredWarp.warped ? ', warped=' + deliveredWarp.reason : '')
        + (!bestPassesFixed ? ', fixed waypoint missed' : ''))
      // 失败归因：区分"还能绕"和"绕不了"，避免下次对着同一批点位反复空烧预算。
      RouteService.explainUnavoidable(bestRoute, pool, destination)
      return {
        route: null,
        evaluatedRoute: bestRoute,
        success: false,
        baseActiveCount: baseEval.hitCount,
        routeActiveCount: bestRemaining,
        waypoints: [],
        failedClusters: RouteService.collectFailedClusters(bestRoute, pool),
        mode: spec.value,
        minClearM: deliveredClear,
        requiredClearM: spec.minClearM,
        validation: validator.validate(bestRoute.polyline, engine.wasSearchTruncated(), bestRoute.roadSegments),
        // 长途 OD 是"自动档省时间"而不是"这条路不可能"：把完整预算留给用户主动点击
        manualDetourAvailable: reduced,
        failureReason: deliveredWarp.warped ? RouteFailureReason.INVALID_ROUTE
          : (!bestPassesFixed ? RouteFailureReason.WAYPOINT_REJECTED
            : (engine.wasSearchTruncated() ? RouteFailureReason.SEARCH_TRUNCATED
              : RouteFailureReason.REMAINING_CAMERA_RISK))
      }
    }
    bestRoute.cameraCount = 0
    bestRoute.isAvoiding = true
    bestRoute.avoidFailed = false
    bestRoute.avoidedCount = baseEval.hitCount
    bestRoute.remainingActiveCameras = 0
    return {
      route: bestRoute,
      evaluatedRoute: bestRoute,
      success: true,
      baseActiveCount: baseEval.hitCount,
      routeActiveCount: 0,
      waypoints: bestWaypoints,
      failedClusters: [],
      mode: spec.value,
      minClearM: deliveredClear,
      requiredClearM: spec.minClearM,
      validation: validator.validate(bestRoute.polyline, false, bestRoute.roadSegments)
    }
  }

  /**
   * 失败归因：把"绕不开"的原因说清楚，而不是只报一个 remaining 数字。
   *
   * 【为什么需要】实测城区有一类点位几何上就绕不开：摄像头紧贴终点所在那
   * 条路的边（offset 4 米级），而它距终点只剩不到 200 米。任何绕行方案最后
   * 都得回到这条路进终点，于是必然经过它。此时继续加轮次、加预算都是空烧，
   * 日志里应该明确写出"这是终点贴身点位，靠改路线解决不了"，而不是让后续
   * 排查误以为算法没努力。
   *
   * 判定三条件同时成立才算不可绕：
   *   ① 点位距终点直线距离 < UNROUTE_END_NEAR_M；
   *   ② 点位横向偏移 < UNROUTE_OFFSET_M（贴在路上，不在侧后方）；
   *   ③ 点位在路线上处于最后 UNROUTE_END_TAIL_RATIO 的比例内。
   */
  private static explainUnavoidable(route: RoutePlanItem,
    pool: Array<CameraCandidate>, destination: mapCommon.LatLng): void {
    const hits: Array<RouteHit> = RouteService.activeHitsOnRoute(route, pool)
    if (hits.length === 0) {
      return
    }
    const totalM: number = RouteService.polylineLengthM(route.polyline)
    let unavoidable: number = 0
    for (let i = 0; i < hits.length; i++) {
      const h: RouteHit = hits[i]
      const toDestM: number = distanceBetweenM(h.camera, destination)
      const inTail: boolean = totalM > 0 && h.arclenM >= totalM * (1 - UNROUTE_END_TAIL_RATIO)
      if (toDestM < UNROUTE_END_NEAR_M && h.cameraOffsetM < UNROUTE_OFFSET_M && inTail) {
        unavoidable++
        logi('unavoidable hit ' + (i + 1) + ': 距终点 ' + Math.round(toDestM)
          + 'm, 距路面 ' + Math.round(h.cameraOffsetM) + 'm, 位于末段 '
          + Math.round(totalM - h.arclenM) + 'm — 终点贴身点位，绕行无法生效')
      }
    }
    if (unavoidable > 0) {
      logi('FAILURE CAUSE: ' + unavoidable + '/' + hits.length
        + ' 处命中是终点/起点贴身点位（距端点 < ' + Math.round(UNROUTE_END_NEAR_M)
        + 'm 且距路面 < ' + Math.round(UNROUTE_OFFSET_M) + 'm），'
        + '继续增加绕行轮次无效，需移动起终点或在端点侧放宽判定')
    } else {
      logi('FAILURE CAUSE: ' + hits.length + ' 处命中均非端点贴身点位，'
        + '属于可绕但未找到通道——可加大 AVOID_LEGACY_MAX_PLANS 或补充路网')
    }
  }

  /**
   * 路线自身上还剩几处相关的在拍点位（交付判据口径）。
   * 这是唯一的交付判据：与界面"途经 N 点"徽标、失败红圈完全同口径。
   */
  static countRemainingActiveOnRoute(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>, roadSegments?: Array<RouteSegment>): number {
    return RouteService.matchCamerasOnRoute(polyline, pool, ROUTE_CAMERA_THRESHOLD_M, roadSegments).length
  }

  /**
   * 自动规避是否该按精简预算跑（判据见 AVOID_SPREAD_CLUSTERS）。
   *
   * 页面侧先问一次，用来决定"要不要换基准方案再试"——三条基准面对的是同一批簇，
   * 各跑一轮精简预算只是把失败时间乘三。传进 planCameraAvoidingRoute 后不再重算。
   *
   * 这里要跑一次完整的命中评估（几十到一百多毫秒）。调用方先用 `cameraCount`
   * 挡一道：路线本来就干净时不必付这笔钱。
   */
  static autoBudgetReduced(base: RoutePlanItem, pool: Array<CameraCandidate>): boolean {
    if (pool.length === 0 || base.polyline.length < 2) {
      return false
    }
    return RouteService.autoBudgetReducedFromHits(
      RouteService.activeHitsOnRoute(base, pool), base.polyline.length)
  }

  /**
   * 同上，但直接吃**已经算好的命中数组**。
   *
   * 【为什么要有这个重载】页面在"途经点位比对"那一步已经为每条方案跑过一次
   * summarizeRoute（命中数组就在手上），这里再全量扫一遍纯属重复计算。
   * 一次 38km 路线 × 6300 点位的全量比对在主线程要 500ms 上下，
   * 一次规划里省下的这几百毫秒，正是 2026-12-04 那次 THREAD_BLOCK_6S 的组成。
   */
  static autoBudgetReducedFromHits(hits: Array<RouteHit>, polylineLength: number): boolean {
    if (hits.length === 0) {
      return false
    }
    const clusters: number = analyzeRiskClusters(hits).length
    const reduced: boolean = hits.length >= AVOID_SPREAD_HITS && clusters >= AVOID_SPREAD_CLUSTERS
    // 这个判定决定要不要把预算砍掉 2/3，落一条诊断：模拟器上 0x0100 域 hilog 抓不到
    diagEvent(TAG, 'avoid-budget', 'hits=' + hits.length + ' clusters=' + clusters
      + ' reduced=' + reduced + ' len=' + Math.round(polylineLength) + 'm')
    return reduced
  }

  /**
   * 一次扫描产出"这条路线要用的全部点位结论"：命中点位、命中数、命中簇数。
   *
   * 【为什么合并】这几个值原先各自调用一次 activeHitsOnRoute / evaluateAvoidMetrics，
   * 同一条路线、同一个池子被完整扫了三遍。判定口径完全一致（都走 collectHits 的
   * 12 米 + 拍向 + 主辅路三关），差别只在聚合方式，所以一次扫描就能全给出来，
   * 结果与分别调用逐位相同。
   *
   * 红圈（failedClustersFromHits）不在这里算：它会给每个命中打一行诊断日志，
   * 三条候选各打一遍只是噪声，等真要画圈时再聚合。
   */
  static summarizeRoute(route: RoutePlanItem, pool: Array<CameraCandidate>): RouteCameraSummary {
    const matched: Array<MatchedCamera> = []
    const hits: Array<RouteHit> = RouteService.collectHits(route, pool, ROUTE_CAMERA_THRESHOLD_M, matched)
    matched.sort((x: MatchedCamera, y: MatchedCamera): number => x.distanceMeters - y.distanceMeters)
    return {
      matchedCameras: matched,
      hits: hits,
      count: hits.length,
      clusterCount: hits.length === 0 ? 0 : analyzeRiskClusters(hits).length,
      polylineLength: RouteService.polylineLengthM(route.polyline)
    }
  }


  /** 手动途经点是硬约束：只改变方向或仍吸附在主路上的折线都不算经过。 */
  static polylinePassesWaypoints(polyline: Array<mapCommon.LatLng>,
    waypoints: Array<mapCommon.LatLng>): boolean {
    for (let w = 0; w < waypoints.length; w++) {
      const near: RouteHit | null = RouteService.closestOnPolyline(
        waypoints[w], polyline, waypoints[w], undefined, undefined)
      const missM: number = near === null ? Number.MAX_VALUE : near.cameraOffsetM
      if (missM > WAYPOINT_ACCEPT_M) {
        return false
      }
    }
    return true
  }

  /** 滤掉静默忽略手动途经点的候选，避免它们进入方案列表或参与最终交付。 */
  static routesPassingWaypoints(routes: Array<RoutePlanItem>,
    waypoints: Array<mapCommon.LatLng>): Array<RoutePlanItem> {
    if (waypoints.length === 0) {
      return routes
    }
    const out: Array<RoutePlanItem> = []
    for (let i = 0; i < routes.length; i++) {
      if (RouteService.polylinePassesWaypoints(routes[i].polyline, waypoints)) {
        out.push(routes[i])
      }
    }
    return out
  }

  /**
   * 折线几何指纹：抽样若干顶点，按约 1 米精度拼串。
   * 用途是判断"两次规划是不是同一条路"——不同种子、不同偏移侧经常规划出
   * 完全相同的路线，不去重的话束搜索的宽度会被重复项占满，等于没做。
   * 抽样上限 24 个顶点：路线越长抽得越稀，只求区分不同路线，不求精确比对。
   */
  /** 折线总长（米）：沿顶点累加。用于算"某点之后还剩多少路" */
  private static polylineLengthM(polyline: Array<mapCommon.LatLng>): number {
    let total: number = 0
    for (let i = 0; i + 1 < polyline.length; i++) {
      total += distanceBetweenM(polyline[i], polyline[i + 1])
    }
    return total
  }

  /**
   * 两条 navi 方案是否"其实是同一条路"。
   *
   * 判据：里程相对差 ≤ NEAR_SAME_LEN_RATIO **且** 时长差 ≤ NEAR_SAME_DURATION_S。
   *
   * 典型场景：同一个终点，navi 给出"最后一段走主路"和"最后一段进辅路"两条，
   * 里程差几十米、时长差十几秒，全览视图下两条线基本重合。
   * 这种方案并排展示只会让人以为重复，合并掉即可。
   *
   * 不误合并的保障：里程接近但走完全不同走廊时（一条高速、一条市区小路），
   * 时长通常差几分钟，第二道条件会拦住。
   */
  static isNearSameRoute(a: RoutePlanItem, b: RoutePlanItem): boolean {
    if (a.distanceMeters <= 0 || b.distanceMeters <= 0) {
      return false
    }
    const longer: number = Math.max(a.distanceMeters, b.distanceMeters)
    const lenDiffRatio: number = Math.abs(a.distanceMeters - b.distanceMeters) / longer
    if (lenDiffRatio > NEAR_SAME_LEN_RATIO) {
      return false
    }
    return Math.abs(a.durationSeconds - b.durationSeconds) <= NEAR_SAME_DURATION_S
  }

  static polylineSigOf(polyline: Array<mapCommon.LatLng>): string {
    if (polyline.length === 0) {
      return ''
    }
    const step: number = Math.max(1, Math.floor(polyline.length / 24))
    let sig: string = polyline.length + ':'
    for (let i = 0; i < polyline.length; i += step) {
      sig += polyline[i].latitude.toFixed(5) + ',' + polyline[i].longitude.toFixed(5) + ';'
    }
    return sig
  }

  /**
   * 一趟几何遍历同时算出路线的三项评估指标（原来交付口径剩余、宽松口径数、
   * 净空三个口径各扫一遍池子，每个候选路线都要重复三遍全折线投影）：
   * - remaining：会被拍到的在拍点位数（交付判据，同红圈/徽标口径：单向扇形 / 双向圆）；
   * - activeWide：AVOID_SCORE_THRESHOLD_M 宽松口径相关在拍点位数（搜索时挑候选用，不判成败）；
   * - nearestClearM：路线净空，封顶 AVOID_CLEAR_MAX_RADIUS_M。
   *
   * 【为什么按方向过滤】与红圈、交付判据必须同一口径：只看距离不看拍向的话，
   * 背对镜头（拍不到）的点位仍会把结果判成"没避开"，出现"红圈没画却报失败"的自相矛盾。
   *
   * 【包围盒粗筛】折线包围盒按 AVOID_CLEAR_MAX_RADIUS_M 外扩后仍在外面的点位，
   * 三个口径都不可能命中，整段跳过——粗筛只剔除绝不可能命中的点位，不筛临界点位。
   */
  private static evaluateAvoidMetrics(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>,
    roadSegments?: Array<RouteSegment>): RouteAvoidMetrics {
    const metrics: RouteAvoidMetrics = {
      remaining: 0, activeWide: 0, nearestClearM: Number.MAX_VALUE, softCost: 0
    }
    if (polyline.length < 2) {
      return metrics
    }
    // 同 matchCamerasOnRoute：先按池子反剪，再抽稀。长距离路线（外地→北京）
    // 不裁的话，主线程同步投影被看门狗强杀（实测 5s+，触发 THREAD_BLOCK_6S）。
    const clipped: Array<mapCommon.LatLng> = clipPolylineToPool(
      polyline, pool, MATCH_POLYLINE_POOL_CLIP_RADIUS_M)
    if (clipped.length < 2) {
      // 整条路线都不在任何点位覆盖区附近：如实返回 0 命中
      return metrics
    }
    // 长距离激进抽稀：>50km 压到 300 点，否则池子 × 1500 仍是百万级投影
    const clippedLenM: number = RouteService.polylineLengthM(clipped)
    const maxPts: number = clippedLenM > MATCH_LONG_HAUL_LENGTH_M
      ? MATCH_POLYLINE_LONG_HAUL_POINTS : MATCH_POLYLINE_MAX_POINTS
    const line: Array<mapCommon.LatLng> = decimatePolyline(clipped, maxPts)
    const bbox: PolylineBBox | null = RouteService.bboxOf(line)
    // 分块粗筛（见 buildPolylineChunks）：单次比对不再对每个点位扫完整条折线
    const chunks: PolylineChunks = buildPolylineChunks(line)
    for (let i = 0; i < pool.length; i++) {
      const aligned: mapCommon.LatLng | null = pool[i].aligned
      if (aligned === null) {
        continue
      }
      const status: CameraPointStatus | undefined = pool[i].data.pointStatus
      if (!shouldAvoidCamera(status)) {
        continue
      }
      if (bbox !== null && !RouteService.withinExpandedBBox(aligned, bbox, AVOID_CLEAR_MAX_RADIUS_M)) {
        continue
      }
      // 一次投影同时得到"距离 + 行进方向"：三个指标全从它派生，不再各扫一遍。
      // 判定半径固定取交付口径：nearestClearM 只在通过方向关之后才更新，
      // 而方向关本身就是 12 米口径（见 inCaptureZone），半径外的点一概用不到。
      const hit: RouteHit | null = RouteService.closestOnPolylineWithin(
        aligned, chunks, ROUTE_CAMERA_THRESHOLD_M, pool[i].data.captureDirection)
      if (hit === null) {
        continue
      }
      // 最近点不在视野时，仍需检查线段内部进入视野的候选点。
      if (!RouteService.isDirectionRelevant(hit)) {
        continue
      }
      // 主路/辅路：设备在另一条平行车道上时不算命中（详见 sameCarriageway）。
      // 传摄像头本体坐标：几何判据要的是"设备横向偏移"，不是"投影点距设备多远"——
      // hit.point 是投影点，两者在压线场景下恰好相反（投影点 4m、设备可能偏离 20m）。
      // 只有调用方给了分段路名才生效路名判据——图搜索候选没有分段信息。
      if (!RouteService.sameCarriageway(roadSegments, hit.point, pool[i].data.title,
        hit.camera, hit.captureDirection)) {
        continue
      }
      if (hit.cameraOffsetM < metrics.nearestClearM) {
        metrics.nearestClearM = Math.min(hit.cameraOffsetM, AVOID_CLEAR_MAX_RADIUS_M)
      }
      // 过了方向关就是"会被拍到"（位置关已含在 isDirectionRelevant 里：单向扇形 / 双向圆）
      metrics.remaining++
      if (hit.cameraOffsetM <= AVOID_SCORE_THRESHOLD_M) {
        metrics.activeWide++
        // 软代价只在宽松口径内累加：这个距离段才是"绕得开但还不够远"的可优化区，
        // 远超 170 米的点位对当前搜索没有指引意义，累进来反而掩盖近处的进展
        const penaltyM: number = AVOID_SCORE_THRESHOLD_M - Math.min(hit.cameraOffsetM,
          AVOID_SCORE_THRESHOLD_M)
        metrics.softCost += Math.min(penaltyM, AVOID_SOFT_PENALTY_CAP_M)
      }
    }
    return metrics
  }

  /** 折线的经纬度包围盒（空折线为 null） */
  private static bboxOf(polyline: Array<mapCommon.LatLng>): PolylineBBox | null {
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

  /**
   * 包围盒按 radiusM（米）外扩后是否仍包含 p。
   * 经度方向余弦取盒沿 |纬度| 最小处（余弦最大 → 外扩最宽），宁可多算不漏算：
   * 粗筛只允许把"绝不可能命中"的点位跳过，不允许把临界点位筛掉。
   */
  private static withinExpandedBBox(p: mapCommon.LatLng, bbox: PolylineBBox,
    radiusM: number): boolean {
    const dLat: number = radiusM / (DEG_TO_RAD * EARTH_RADIUS_M)
    const minAbsLat: number = Math.min(Math.abs(bbox.minLat), Math.abs(bbox.maxLat))
    const cosLat: number = Math.cos(minAbsLat * DEG_TO_RAD)
    const dLon: number = radiusM / (cosLat * DEG_TO_RAD * EARTH_RADIUS_M)
    return p.latitude >= bbox.minLat - dLat && p.latitude <= bbox.maxLat + dLat
      && p.longitude >= bbox.minLon - dLon && p.longitude <= bbox.maxLon + dLon
  }

  /** 只关心折线、不关心路线属性的场景用：包一个占位 RoutePlanItem（字段不参与几何计算） */
  private static wrapPolyline(polyline: Array<mapCommon.LatLng>): RoutePlanItem {
    return {
      distanceMeters: 0, durationSeconds: 0, polyline: polyline, trafficLightCount: -1,
      destinationRestricted: false, cameraCount: -1, isAvoiding: false, avoidFailed: false,
      avoidedCount: 0, remainingActiveCameras: -1
    }
  }

  private static activeHitsOnRoute(route: RoutePlanItem,
    pool: Array<CameraCandidate>): Array<RouteHit> {
    return RouteService.collectHits(route, pool, ROUTE_CAMERA_THRESHOLD_M)
  }

  /**
   * 路线 radiusM 范围内、且与行进方向相关的在拍点位命中（弧长升序；不含停拍点位）。
   *
   * 【为什么看拍向】摄像头名里的"北向南"表示它抓拍朝南行驶的车。路线在该点若正朝东走、
   * 或朝北走（背对镜头），这台设备根本不会拍到，把它圈进红圈属于误报——
   * 用户看到的"跟路线没关系的点位也画红圈"就是这么来的。
   *
   * 判定口径（统一走 CameraDirectionEngine.isCaptured）：
   *   - 位置：单向点位是扇形（镜头前方 ≤ 判定口径、偏离拍向 ≤ 35°）；双向 / 拍向缺失是同半径圆；
   *   - 行进方向与拍向夹角 < 60° → 相关；
   *   - 垂直横穿、从镜头背后驶离 → 无关（这两类占路口设备的绝大多数误报）；
   *   - 拍向缺失（解析不出）在圆口径内算相关：宁可不漏；
   *   - "双向"不看方向，只看距离。
   * radiusM 是双向 / 拍向缺失点位的圆半径；单向点位的前向距离由引擎自己定，不在这里传。
   * 详见 isDirectionRelevant 的说明。
   */
  private static collectHits(route: RoutePlanItem, pool: Array<CameraCandidate>,
    radiusM: number, matched?: Array<MatchedCamera>): Array<RouteHit> {
    const hits: Array<RouteHit> = []
    if (route.polyline.length < 2) {
      return hits
    }
    let carriagewaySkipped: number = 0
    // 长距离路线（外地→北京）必须先把折线裁到"靠近池内点位的有效段"——
    // 否则 844km 折线 + 6347 个点位 = 千万级同步投影，主线程冻结被看门狗强杀。
    // 反剪后再抽稀（长距离压 300 点），双管齐下把单次比对压到亚秒级。
    const clipped: Array<mapCommon.LatLng> = clipPolylineToPool(
      route.polyline, pool, MATCH_POLYLINE_POOL_CLIP_RADIUS_M)
    if (clipped.length < 2) {
      return hits
    }
    const clippedLenM: number = RouteService.polylineLengthM(clipped)
    const maxPts: number = clippedLenM > MATCH_LONG_HAUL_LENGTH_M
      ? MATCH_POLYLINE_LONG_HAUL_POINTS : MATCH_POLYLINE_MAX_POINTS
    const polyline: Array<mapCommon.LatLng> = decimatePolyline(clipped, maxPts)
    // 一趟完成"包围盒粗筛 + 投影"：原来先 matchCamerasOnRoute 全池算一遍距离、
    // 再对命中点逐个重新投影一遍，每个点位两趟全折线扫描，现在只扫一趟。
    const bbox: PolylineBBox | null = RouteService.bboxOf(polyline)
    // 分块粗筛（见 buildPolylineChunks）：点位只扫挨着的那一两块折线
    const chunks: PolylineChunks = buildPolylineChunks(polyline)
    for (let i = 0; i < pool.length; i++) {
      const aligned: mapCommon.LatLng | null = pool[i].aligned
      if (aligned === null) {
        continue
      }
      const status: CameraPointStatus | undefined = pool[i].data.pointStatus
      if (!shouldAvoidCamera(status)) {
        continue
      }
      const dirText: string | undefined = pool[i].data.captureDirection
      const reachM: number = CameraDirectionEngine.captureReachM(dirText, radiusM)
      if (bbox !== null && !RouteService.withinExpandedBBox(aligned, bbox, reachM)) {
        continue
      }
      const hit: RouteHit | null = RouteService.closestOnPolylineWithin(
        aligned, chunks, reachM, dirText)
      // 粗筛半径按各自的可拍区域取（引擎统一给同一个值），不在这里判成败
      if (hit === null || hit.cameraOffsetM > reachM) {
        continue
      }
      if (!RouteService.isDirectionRelevant(hit)) {
        continue
      }
      // 主路/辅路：方向与距离都过了，但设备在另一条车道上（详见 sameCarriageway）
      if (!RouteService.sameCarriageway(route.roadSegments, hit.point, pool[i].data.title,
        hit.camera, hit.captureDirection)) {
        carriagewaySkipped++
        continue
      }
      hits.push(hit)
      if (matched !== undefined) {
        matched.push({ data: pool[i].data, distanceMeters: hit.cameraOffsetM, alignedPosition: aligned })
      }
    }
    if (carriagewaySkipped > 0) {
      logi('carriageway filtered ' + carriagewaySkipped + ' camera(s) on ' + route.polyline.length + 'pt route')
    }
    hits.sort((x: RouteHit, y: RouteHit): number => x.arclenM - y.arclenM)
    return hits
  }

  /**
   * 判断摄像头是否与路线行进方向相关。
   *
   * 统一委托 CameraDirectionEngine，避免新旧引擎出现不同的方向判定结果。
   *
   * 注意：这里不再使用 toCam 向量判断摄像头是否位于车辆前方。
   * toCam 仍可用于日志诊断，但不参与是否命中的业务判定。
   */
  /**
   * 取路线在指定坐标处的路名（按路段的起终点就近匹配）。
   *
   * 路名来源是 navi 返回的 roads 段（RouteSegment.name），图搜索产生的候选没有
   * 分段信息，返回空串——调用方必须把空串当成"判不了"，不能当成"不同路"。
   */
  static routeRoadNameAt(segments: Array<RouteSegment> | undefined,
    at: mapCommon.LatLng): string {
    if (segments === undefined || segments.length === 0) {
      return ''
    }
    let bestName: string = ''
    let bestDist: number = Number.MAX_VALUE
    for (let i = 0; i < segments.length; i++) {
      const seg: RouteSegment = segments[i]
      if (seg.name.length === 0) {
        continue
      }
      const d: number = pointToSegmentDistanceM(at, seg.start, seg.end)
      if (d < bestDist) {
        bestDist = d
        bestName = seg.name
      }
    }
    return bestName
  }

  /**
   * 摄像头与路线是否在同一"车道层级"上（主路 vs 辅路）。
   *
   * 【为什么需要这一关】主路与辅路平行、同向，相距常常只有 5~40 米：
   * 拍向夹角、镜头视野、判定口径距离三道关全都过得去，可车在辅路、设备在主路，
   * 实际根本拍不到。这类误判会让整条"本来干净"的路线被判成规避失败
   * （回龙观西大街 4757 走辅路、昆泰嘉禾 → 沙河唯实 走 G6 辅路，都是这个）。
   *
   * 【两条判据，路名靠不住时必须用几何】
   *   ① 路名层级（原来的唯一判据）：点位名/段名里是否含"辅路"二字。
   *      实测在城区大量失效——同一路口四向设备的名字是"育知东路与回南北路交口"
   *      这种**不含"辅路"**的写法，于是"车在辅路、设备在主路"永远判不出来。
   *   ② 几何层级：设备到路线的**横向偏移**超过 CARRIAGEWAY_SIDE_WIDTH_M，
   *      就判定它立在另一条平行车道（辅路）上。
   *      阈值必须小于判定口径派生出的横向上限（单向扇形 12×sin35°≈6.9 米），
   *      否则这条判据永远进不去——详见该常量的说明。
   *
   * ② 的判定方向必须是"设备在另一侧"而不是"路线在另一侧"：
   * 我们只能算出设备到路线的横向距离，算不出"这条路线是主路还是辅路"。
   * 但偏移超过本侧车道时，二者必有一条不在这条车道上——对"会不会被拍"
   * 这个结论而言，"不在同一车道上"就够了，无需分辨谁是主谁是辅。
   *
   * 【不放行的情况】偏移 ≤ CARRIAGEWAY_SIDE_WIDTH_M 一律按同一车道处理（宁可多算）。
   * 这是保守方向：漏判（真被拍却说不拍）比误判（能走却说绕不开）代价大得多。
   */
  static sameCarriageway(segments: Array<RouteSegment> | undefined,
    at: mapCommon.LatLng, camTitle: string,
    cameraLatLng?: mapCommon.LatLng,
    captureDirection?: string): boolean {
    // ── 判据 ②：几何层级（只对明确的单向点位生效）──
    //
    // 【为什么必须按朝向分开】CARRIAGEWAY_SIDE_WIDTH_M 是从"单向扇形
    // 12×sin35°≈6.9m"的横向上限推出来的。双向点位是 2 个反向扇形、
    // 无向点位是 12m 整圆，它们的可拍横向半径本来就是 12m——设备立在
    // 7~11m 处照样拍得到。对这两类套 7.2m 截断，等于把真实命中
    // 漏报成"不拍"，用户看到的是"明明路过却被说绕开了"。
    // 所以几何截断只对明确的单向点位生效，其余退回只验路名层级。
    if (cameraLatLng !== undefined
      && CameraDirectionEngine.isDirectional(captureDirection)) {
      const camToAtM: number = Math.sqrt(
        CameraSpatialEngine.planeDist2M(at, cameraLatLng))
      if (camToAtM > CARRIAGEWAY_SIDE_WIDTH_M) {
        return false
      }
    }
    // ── 判据 ①：路名层级 ──
    const routeName: string = RouteService.routeRoadNameAt(segments, at)
    if (routeName.length === 0 || camTitle.length === 0) {
      return true
    }
    const routeAux: boolean = routeName.indexOf('辅路') >= 0
    const camAux: boolean = camTitle.indexOf('辅路') >= 0
    return routeAux === camAux
  }

  /**
   * 该命中点是否"真的会被拍到"（三条件里的"位置 + 朝向"两条）。
   *
   * 【不再在这里做距离兜底】位置关由 CameraDirectionEngine.inCaptureZone 把：
   * 单向点位是 1 个扇形、双向是 2 个反向扇形（半角 35°），只有"双向"未指明轴向或拍向缺失
   * 才是同半径圆（ROUTE_CAMERA_THRESHOLD_M）。投影层已保证 hit.point 是可拍区域内离镜头最近的点，
   * 这里只验它确实在区域内 + 行进方向与拍向夹角 < 60°。
   * 净空要能看见更远的点位，所以距离截断不在这里做，由收命中的调用方按需卡。
   *
   * 拍向缺失 / "双向"未指明轴向 / 解析失败时 facingAngleDeg 返回 0（按正对计），
   * 这类点位靠"路过（判定口径内）+ 主辅路"另外两道关兜底。
   */
  static isDirectionRelevant(hit: RouteHit): boolean {
    // hit.toCam 是"车→镜头"，取反得"镜头→车"传给方向引擎做位置关判定
    return CameraDirectionEngine.isCaptured(
      hit.captureDirection, hit.dirEast, hit.dirNorth,
      -hit.toCamEast, -hit.toCamNorth, hit.cameraOffsetM, ROUTE_CAMERA_THRESHOLD_M)
  }

  /**
   * 规避失败的位置（地图红圈标出"哪里没避开"）。
   *
   * 一个点位一个圈，圆心就是该点位本体，半径只覆盖它自己（偏移 + 余量）。
   * 早期版本按弧长把相近点位并成一簇、用一个大圆盖住整簇，结果圈必然罩到
   * 同路口对面那些与行进方向无关的点位（实测育知路一带 8 个点被并成一簇，
   * 半径顶到 450 米，圈里一半是无关设备）——红圈是"哪个点位没避开"的提示，
   * 不该按"路段"画。
   *
   * 数量超过 AVOID_FAIL_CLUSTER_LIMIT 时按"离路线更近"优先保留，避免满屏红圈。
   */
  static collectFailedClusters(route: RoutePlanItem,
    pool: Array<CameraCandidate>): Array<AvoidFailedCluster> {
    return RouteService.collectFailedClustersOnPolyline(route.polyline, pool, route.roadSegments)
  }

  /**
   * 同上，但直接收折线。页面在"没有拿到失败簇"时可以按当前路线兜底取一次，
   * 保证报失败时地图上一定有圈，不会出现"说失败了但什么都没标"。
   */
  static collectFailedClustersOnPolyline(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>,
    roadSegments?: Array<RouteSegment>): Array<AvoidFailedCluster> {
    const route: RoutePlanItem = RouteService.wrapPolyline(polyline)
    // 把分段路名挂上：collectHits 靠它做主辅路判别（wrapPolyline 本身不带）
    if (roadSegments !== undefined) {
      route.roadSegments = roadSegments
    }
    return RouteService.failedClustersFromHits(RouteService.activeHitsOnRoute(route, pool))
  }

  /**
   * 命中点位 → 红圈位置。拆出来是为了让 summarizeRoute 复用同一批命中，
   * 不必为了画圈再把整条路线扫一遍。
   */
  static failedClustersFromHits(hits: Array<RouteHit>): Array<AvoidFailedCluster> {
    const all: Array<AvoidFailedCluster> = []
    for (let i = 0; i < hits.length; i++) {
      const radiusM: number = Math.min(AVOID_FAIL_CIRCLE_MAX_M,
        Math.max(AVOID_FAIL_CIRCLE_MIN_M, hits[i].cameraOffsetM + AVOID_FAIL_CIRCLE_PAD_M))
      // 贴着上一个已保留点位的（同路口多向设备）不再单独标，避免叠成一团
      let nearKept: boolean = false
      const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
      const kLon: number = Math.cos(hits[i].camera.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
      for (let k = 0; k < all.length; k++) {
        const dn: number = (hits[i].camera.latitude - all[k].center.latitude) * kLat
        const de: number = (hits[i].camera.longitude - all[k].center.longitude) * kLon
        if (Math.sqrt(dn * dn + de * de) < AVOID_FAIL_MARK_MERGE_M) {
          nearKept = true
          break
        }
      }
      if (!nearKept) {
        all.push({
          center: hits[i].camera,
          cameraCount: 1,
          radiusM: radiusM
        })
      }
      // 逐点打印"为什么算它相关"：红圈画出来后用户第一句永远是
      // "这跟我有什么关系"，没有这行就只能靠拍向夹角猜。
      // 不用三目收窄：ArkTS 不认表达式级的 undefined 收窄，必须显式分支赋值。
      let camDir: string = '(无拍向)'
      const dirRaw: string | undefined = hits[i].captureDirection
      if (dirRaw !== undefined) {
        camDir = dirRaw
      }
      logi('failed hit ' + (i + 1) + (nearKept ? ' [merged]' : '') + ': ' + camDir
        + ', offset=' + Math.round(hits[i].cameraOffsetM) + 'm'
        + ', arclen=' + Math.round(hits[i].arclenM) + 'm'
        + ', walk=(' + hits[i].dirEast.toFixed(2) + ',' + hits[i].dirNorth.toFixed(2) + ')'
        + ', toCam=(' + hits[i].toCamEast.toFixed(2) + ',' + hits[i].toCamNorth.toFixed(2) + ')'
        + ', cam=' + hits[i].camera.latitude.toFixed(6)
        + ',' + hits[i].camera.longitude.toFixed(6))
    }
    let clusters: Array<AvoidFailedCluster> = all
    if (all.length > AVOID_FAIL_CLUSTER_LIMIT) {
      // 离路线越近越是"绕不开"的位置：按偏移升序取前 N 个，再按原顺序还原
      const sorted: Array<AvoidFailedCluster> = all.slice()
        .sort((x: AvoidFailedCluster, y: AvoidFailedCluster): number => x.radiusM - y.radiusM)
      const kept: Array<AvoidFailedCluster> = sorted.slice(0, AVOID_FAIL_CLUSTER_LIMIT)
      clusters = all.filter((c: AvoidFailedCluster): boolean => kept.indexOf(c) >= 0)
    }
    logi('avoid failed clusters: ' + clusters.length + '/' + all.length
      + ' (hits=' + hits.length + ')')
    return clusters
  }

  /**
   * 对参考路线阈值范围内的在拍点位分簇，为每簇在指定侧（side=1 左 / -1 右，
   * 按行进方向）生成绕行途经点：偏移距离按 spec 的候选档依次尝试，优先取"净空"
   * 达标（距任何在拍点位 ≥ spec.waypointClearM / 走廊用 spec.corridorSoftClearM）
   * 的最近档；该侧无达标档时取净空最大且不超过 spec.offsetMaxTryM 的档兜底。
   * 净空只是"选哪个点更好"的偏好，不再作为丢弃依据——
   * 途经点净空和"重规划后路线是否真避开"并不等价，最终由上层按实际路线的
   * 在拍点位数 + 模式 minClearM 决定交付与否。
   * 近端保护半径由调用方传入 endGuardM（随行程长度收缩，见 endGuardRadiusM）；
   * 途经点之间只需 ≥AVOID_MIN_WAYPOINT_GAP_M（原来复用 800 米，城区会把同簇
   * 相邻途经点全过滤掉）。已有 + 新增途经点总数不超过 navi 上限（5 个）。
   *
   * 两种形态都按簇跨度铺点（间距自适应，见 AVOID_GROUP_SPACING_MIN_M）：
   * spread=false（"鼓包"）：锚点沿簇等分，每个锚点按弧向偏出一个点。
   * spread=true（"平行走廊"）：同样的锚点，但用更大的走廊偏移档，
   * 把整段压到同侧平行走廊上，而不是单点绕出又绕回。
   * 单点绕行的死穴：navi 只保证"经过这个途经点"，该点前后路段照旧沿原路线走，
   * 短行程实测簇跨度 60~430 米却只布 1 个点，路线整体贴线（clear=1~4m），
   * 永远达不到模式净空——这是"明明能绕开却绕不开"的直接原因。
   * angleDeg：偏移方向相对"正垂直"的倾角（度），正值朝行进方向倾斜、负值朝后方。
   * 垂直方向落不到路网（小区/公园/水面）时靠它换方向，由上层按角度档扫描。
   */
  private static buildDetourWaypoints(route: RoutePlanItem, pool: Array<CameraCandidate>,
    origin: mapCommon.LatLng, destination: mapCommon.LatLng, side: number,
    existingWaypoints: Array<mapCommon.LatLng>, spread: boolean,
    angleDeg: number, spec: RouteModeSpec, endGuardM: number,
    roads: Array<Array<mapCommon.LatLng>>, localRefine: boolean = false,
    entryAnchorOnly: boolean = false,
    index: CameraSpatialEngine | null = null): AvoidStrategy {
    const result: AvoidStrategy = {
      side: side, spread: spread, angleDeg: angleDeg,
      waypoints: [], clearM: 0, groupTotal: 0, groupCovered: 0
    }
    const maxNew: number = AVOID_WAYPOINT_LIMIT - existingWaypoints.length
    if (maxNew <= 0) {
      logi('avoid build side ' + side + ': waypoint budget exhausted, skip')
      return result
    }
    const hits: Array<RouteHit> = RouteService.activeHitsOnRoute(route, pool)
    if (hits.length === 0) {
      logi('avoid build side ' + side + ': no active hit on reference route, skip')
      return result
    }
    // 聚类：交给 RiskAnalyzer 按"当前命中点自身间距"推动态阈值（原来固定 2500 米）。
    // 固定间距把郊区和城区当同一种密度处理——密的路段十几个点位挤一簇只布一个途经点，
    // 中间压不住；疏的路段相隔两公里的两个路口被拆成两簇，白多绕一个点。
    // 点位最多的组优先绕（与旧逻辑一致）。
    const clusters: Array<RiskCluster> = sortClustersByWeight(analyzeRiskClusters(hits))
    const groups: Array<AvoidGroup> = []
    for (let i = 0; i < clusters.length; i++) {
      const ch: Array<RouteHit> = clusters[i].hits
      groups.push({ hits: ch, center: ch[Math.floor(ch.length / 2)] })
    }
    result.groupTotal = groups.length
    logi('avoid build side ' + side + (spread ? ' spread' : ' bump') + ': '
      + describeClusters(clusters))

    const waypoints: Array<mapCommon.LatLng> = []
    let minClear: number = Number.MAX_VALUE
    let groupsWithWaypoint: number = 0
    let skipUnclear: number = 0
    let skipEnd: number = 0
    let skipExisting: number = 0
    let deferredNearEnd: Array<mapCommon.LatLng> = []
    // 短行程偏移收缩系数：整条路线只算一次，循环内复用。
    //
    // 【为什么下限从 0.45 放宽到 0.7】0.45 会把 500 米档压到 225 米——短行程里这点偏移
    // 常常够不到平行的另一条路（实测育知路 → 育知西路要跨 300 米以上），
    // 于是途经点全落在两条路中间的胡同里，navi 到点后还得回到原路，绕一圈白跑。
    // 城区平行道路的间距通常 250~400 米，压到 0.7 才能保证最近的档位"跨得过去"。
    const odM: number = distanceBetweenM(origin, destination)
    const offsetScale: number = Math.min(1, Math.max(0.7, odM / 3000))
    for (let g = 0; g < groups.length && waypoints.length < maxNew; g++) {
      const group: AvoidGroup = groups[g]
      const spanM: number = group.hits[group.hits.length - 1].arclenM - group.hits[0].arclenM
      // 【双子点：单点位贴线场景的正解】
      //
      // 单点位簇（spanM=0）之前只布 1 个锚点，实测注定失败：
      // 育知路末段摄像头在路正西 4m、紧贴路线，布出去的途经点在距终点 1300m 外，
      // navi 到点后仍需自行找路回来，而回来的唯一通路就是育知路——必过摄像头。
      // 绕 2850m / 3693m / 5801m 三种结果全部 clear=0m，正是这个原因。
      //
      // 病根不在"绕多远"，而在"单点只能规定经过某一点，规定不了从哪一侧通过"。
      // 解法：沿路线在摄像头**前后各**布一个锚点，两点同侧偏移。
      // navi 必须先到前置点、再到后置点，中间那段就只能走同一侧的平行路，
      // 相当于用两个约束把"绕行通道"夹出来，而不是指望它自己回原路绕开。
      const twinGapM: number = AVOID_TWIN_ANCHOR_GAP_M
      const canTwin: boolean = spanM <= 0 && maxNew - waypoints.length >= 2
        && group.hits.length === 1 && group.hits[0].cameraOffsetM <= AVOID_TWIN_NEAR_M
      if (canTwin) {
        logi('avoid build side ' + side + ': twin anchors for single close hit, offset='
          + Math.round(group.hits[0].cameraOffsetM) + 'm, gap=' + twinGapM + 'm')
      }
      // 铺点间距自适应：跨度大时按 AVOID_GROUP_SPACING_M（公里级簇），
      // 跨度小时按 AVOID_GROUP_SPACING_MIN_M（几百米的簇）切分。
      // 单锚点只能把"经过点"拉出去，簇两端照样回原路线撞点——短行程实测
      // 簇跨度 60~430 米却只布 1 个途经点，路线整体贴线（clear=1~4m），
      // 永远达不到模式净空。这里保证短簇也能铺到 2 个以上锚点。
      const spacingM: number = Math.min(AVOID_GROUP_SPACING_M,
        Math.max(AVOID_GROUP_SPACING_MIN_M, spanM))
      const remainSlots: number = maxNew - waypoints.length
      let count: number = 1
      if (spanM > 0) {
        // spread 与 bump 统一口径：都把整簇按间距切分。
        // 差别只在锚点取向（走廊是平行线，鼓包是弧），不再是"要不要铺开"。
        count = Math.ceil(spanM / spacingM) + 1
      } else if (canTwin) {
        // 收尾第二轮只保留摄像头前的入口锚点，避免后置点把 navi 拉回风险道路。
        count = entryAnchorOnly ? 1 : 2
      }
      // 锚点之间必须留够 AVOID_MIN_WAYPOINT_GAP_M，否则下游去重会把它们全滤掉，
      // 白白消耗 count 名额却一个点都布不上（短簇 + 多点是最容易踩的坑）
      //
      // 【双子点必须豁免】这条限制是按 spanM 推的：spanM=0 时 floor(0/300)+1=1，
      // 双子点刚置的 count=2 会被立刻压回 1——实测 20 次 twin anchors 全部只布出
      // south 一个点（waypoints=1，日志里 north 从不出现），前后夹击直接退化成
      // 单点绕行。双子点的两个锚点间距是 2×AVOID_TWIN_ANCHOR_GAP_M=640m，
      // 与摄像头所在簇的 spanM 无关，不能拿 spanM 来限制它。
      const maxByGap: number = canTwin ? 2 : Math.max(1,
        Math.floor(spanM / AVOID_MIN_WAYPOINT_GAP_M) + 1)
      if (count > maxByGap) {
        count = maxByGap
      }
      if (count > AVOID_MAX_WAYPOINTS_PER_GROUP) {
        count = AVOID_MAX_WAYPOINTS_PER_GROUP
      }
      if (count > remainSlots) {
        count = remainSlots
      }
      if (count < 1) {
        count = 1
      }
      let groupWaypoints: number = 0
      for (let k = 0; k < count && waypoints.length < maxNew; k++) {
        // 锚点：count=1 时取簇中心；铺开时沿**参考折线**按弧长等分插值取点。
        // 原来在命中点集合里取最近命中，但一簇往往只有 3 个点位、要布 3 个锚点，
        // 取出来就是同样那 3 个点（甚至重复），生成的途经点几乎重合，
        // 随后被 AVOID_MIN_WAYPOINT_GAP_M 全过滤，铺点等于没做。
        // 按折线弧长插值才能得到真正沿路等距排布的锚点序列。
        let anchor: RouteHit = group.center
        if (canTwin) {
          // 双子点：k=0 取摄像头**前**（南侧）twinGapM，k=1 取**后**（北侧）twinGapM。
          // 两个锚点由 navi 顺序经过，中间段被夹在同一侧的平行路上。
          // 弧长用摄像头自身的 arclenM（此时 spanM=0，hits[0] 就是它），
          // 不能用 spanM 等分——spanM=0 会让两个锚点重合在同一个点。
          const twinArclenM: number = group.hits[0].arclenM
            + (k === 0 ? -twinGapM : twinGapM)
          const clampArclen: number = Math.max(1,
            Math.min(RouteService.polylineLengthM(route.polyline) - 1, twinArclenM))
          const onTwin: PolylineArclenPoint | null = pointAtArclenOnPolyline(
            route.polyline, clampArclen)
          if (onTwin !== null) {
            anchor = {
              point: onTwin.point,
              arclenM: clampArclen,
              dirEast: onTwin.dirEast,
              dirNorth: onTwin.dirNorth,
              camera: onTwin.point,
              cameraOffsetM: 0,
              captureDirection: undefined,
              toCamEast: 0,
              toCamNorth: 0
            }
          }
        } else if (count > 1) {
          const targetArclenM: number = group.hits[0].arclenM + spanM * k / (count - 1)
          const onLine: PolylineArclenPoint | null = pointAtArclenOnPolyline(
            route.polyline, targetArclenM)
          if (onLine === null) {
            anchor = RouteService.nearestHitByArclen(group.hits, targetArclenM)
          } else {
            anchor = {
              point: onLine.point,
              arclenM: targetArclenM,
              dirEast: onLine.dirEast,
              dirNorth: onLine.dirNorth,
              camera: onLine.point,
              cameraOffsetM: 0,
              captureDirection: undefined,
              // 纯几何锚点，不参与方向判定
              toCamEast: 0,
              toCamNorth: 0
            }
          }
        }
        // 【锚点纵向位置：前移还是后退，取决于"越过摄像头之后还有没有回程"】
        //
        // 原来无条件前移 `remain * 0.5`（上限 endGuardM），注释理由是"锚点必须越过摄像头，
        // 否则 navi 到点后又沿原路继续北上撞摄像头"。这条经验只对**摄像头后面还有很长一段路**
        // 的情形成立；摄像头已经贴近终点时，前移恰好把途经点推到摄像头**身后**。
        //
        // 【实测反例】育知路末段：摄像头 arclen=1674m、终点 arclen=1853m（remain=179m），
        // forwardM=min(89,220)=90m，锚点被推到 1764m —— 已经在摄像头北侧 90m。
        // 生成的途经点实测位于摄像头**正北 286m / 正西 494m**（方位角 300°），
        // navi 收下后规划出 2663m / 3426m / 2412m 的大绕路，全部绕到北边再**掉头南下**，
        // 回终点必经摄像头 —— 交付 clear=0m。绕了三圈，一次都没绕开。
        //
        // 【正确规则】设 aheadM = 摄像头到终点的剩余弧长：
        //   aheadM >= 2 * endGuardM（后面路还长）：前移 remain*0.5，确保"在摄像头之前拐出去、
        //       之后一路沿平行路走到底"——途经点落在摄像头之后，回程才可能走平行路。
        //   aheadM  < 2 * endGuardM（摄像头贴终点）：**不能越过**。此时越过摄像头就等于
        //       让 navi 掉头回来，必然穿过它。改为**后退**一个身位落在摄像头之前，
        //       让车在到达摄像头之前就拐出去，绕行段覆盖掉最后这一小段。
        const totalM: number = RouteService.polylineLengthM(route.polyline)
        const remainM: number = Math.max(0, totalM - anchor.arclenM)
        // 后退量按"到摄像头的剩余距离"给一点余量，确保锚点确实落在摄像头之前；
        // 摄像头本身离终点很近时不留余量会退回原点位，等于没退。
        const backM: number = Math.min(remainM * 0.5, AVOID_ANCHOR_BACK_MAX_M)
        const forwardM: number = remainM >= endGuardM * 2
          ? Math.min(remainM * 0.5, endGuardM) : -backM
        const movedTargetM: number = anchor.arclenM + forwardM
        // 双子点已按摄像头前后对称布好，再做纵向平移会把"前后夹住"的关系破坏掉
        // （两个点可能被推向同一侧，甚至越过终点），必须原样保留。
        const canMove: boolean = !canTwin && (forwardM > 0
          ? forwardM > 40
          : (backM > AVOID_ANCHOR_BACK_MIN_M && movedTargetM > 0))
        if (canMove) {
          const moved: PolylineArclenPoint | null = pointAtArclenOnPolyline(
            route.polyline, movedTargetM)
          if (moved !== null) {
            anchor = {
              point: moved.point,
              arclenM: movedTargetM,
              dirEast: moved.dirEast,
              dirNorth: moved.dirNorth,
              camera: moved.point,
              cameraOffsetM: 0,
              captureDirection: undefined,
              toCamEast: 0,
              toCamNorth: 0
            }
            logi('avoid build side ' + side + ': anchor ' + (forwardM > 0 ? 'forward+'
              : 'back-') + Math.round(Math.abs(forwardM)) + 'm from arclen '
              + Math.round(movedTargetM - forwardM) + 'm (remain=' + Math.round(remainM)
              + 'm, endGuard=' + Math.round(endGuardM) + 'm)')
          }
        }
        // 指定侧的偏移方向（局部平面米制）：垂直分量 = 侧向单位向量，
        // 沿路分量 = 行进方向单位向量；按 angleDeg 两者合成一个偏角。
        // side>0 (L) = 真左侧 = 行进方向逆时针 90°：(east=-dirNorth, north=+dirEast)。
        // 本公式与 CameraClusterGeometry 的 leftE/leftN 定义同源，
        // 改任何一边都要同步核对另一边，否则"预判说左、布点去右"。
        const northSign: number = side > 0 ? anchor.dirEast : -anchor.dirEast
        const eastSign: number = side > 0 ? -anchor.dirNorth : anchor.dirNorth
        const angleRad: number = angleDeg * DEG_TO_RAD
        const perpRatio: number = Math.cos(angleRad)
        const alongRatio: number = Math.sin(angleRad)
        // 偏移档与净空门槛都来自当前模式：安全模式绕得更远、要求途经点更干净，
        // 激进模式贴得更近。鼓包用 spec.offsetCandidates，走廊用 spec.corridorOffsets。
        // 【短行程收缩】走廊档最小 600~1000 米，起终点只隔 500 米时，
        // 偏移量比整段行程还长——navi 会规划出一条先出去再回来的大回环，
        // 沿途撞的点只多不少。按行程长度把档位等比压缩，保证"绕出去"的距离
        // 与行程规模相称；长行程不受影响。
        const offsetCandidates: Array<number> = []
        const rawOffsets: Array<number> = spread ? spec.corridorOffsets : spec.offsetCandidates
        for (let d = 0; d < rawOffsets.length; d++) {
          const scaled: number = Math.max(AVOID_MIN_WAYPOINT_GAP_M,
            Math.round(rawOffsets[d] * offsetScale))
          if (offsetCandidates.indexOf(scaled) < 0) {
            offsetCandidates.push(scaled)
          }
        }
        const offsetMaxTryM: number = Math.max(AVOID_MIN_WAYPOINT_GAP_M,
          spec.offsetMaxTryM * offsetScale)
        // 【为什么净空门槛不再用 spec.waypointClearM】
        // 450 米是"途经点离摄像头多远"的门槛，但它和"路线要绕多远"绑死了：
        // 实测育知路一带（直距 1377 米）为了把途经点推到 450 米净空，
        // 只能外推到 643 米档，navi 于是规划出一条绕着"通达园"小区兜一圈的路线，
        // 多开 272 秒——用户看到的就是"前面没摄像头，为什么绕小区一圈"。
        // 途经点真正需要满足的只有一条：它自己别落在任何摄像头的判定圈里
        // （否则 navi 会把你送回原位）。脱离 WPT_ESCAPE_M 就算"够用"，
        // 剩下的"能不能真绕开"由重规划结果说话，不靠途经点净空猜。
        // 更远的档位只在近档确实绕不开时才用：越远的途经点越容易把 navi 拖成大回环，
        // 所以在近档够用时立刻采纳（循环里的 break），不去追更远的净空。
        const escapeM: number = spread ? spec.corridorSoftClearM : WPT_ESCAPE_M
        let bestCand: mapCommon.LatLng | null = null
        let bestClear: number = -1
        for (let d = 0; d < offsetCandidates.length; d++) {
          const dist: number = offsetCandidates[d]
          // 垂直分量 + 沿行进方向的分量（斜向模式两者合成一个偏角）
          const northM: number = dist * northSign * perpRatio + dist * anchor.dirNorth * alongRatio
          const eastM: number = dist * eastSign * perpRatio + dist * anchor.dirEast * alongRatio
          const raw: mapCommon.LatLng = RouteService.offsetLatLng(anchor.point, northM, eastM)
          // 【落点校正】几何平移的落点不保证在可通行道路上：城区里垂直方向 200 米外
          // 可能就是小区院子、绿地或河道。把裸坐标交给 navi，它会尽最大努力开进去，
          // 路线就穿小区绕一圈（实测直距 1377 米、交付里程 2863 米）。
          // 这里把落点吸附到 roads（navi 返回过的真实路线折线）上：
          // 折线上的点必定在可通行道路上，吸附后途经点不会再进门。
          // 【回退规则】吸附不到合格路点时仍用原始几何点——路网集合早期只有基准路线，
          // 强行吸附会退回原路（等于没绕），全部丢弃则会一轮都布不出点。
          // 落点是否真的可通行，最终由"重规划后路线里程是否异常"来兜底验证。
          const snapped: mapCommon.LatLng | null = RouteService.snapToRoads(raw, roads, anchor.point)
          const cand: mapCommon.LatLng = snapped === null ? raw : snapped
          const clear: number = RouteService.clearMAt(cand, pool, index)
          if (bestCand === null) {
            bestCand = cand
            bestClear = clear
          }
          if (clear >= escapeM) {
            // 第一个"够用"的最近档即采用：越近越贴近原路线，越不容易绕出大回环
            bestCand = cand
            bestClear = clear
            break
          }
          // 没够用：只记下更"干净"的近距离档（上限 spec.offsetMaxTryM）
          if (dist <= offsetMaxTryM && clear > bestClear) {
            bestCand = cand
            bestClear = clear
          }
        }
        if (bestCand === null) {
          skipUnclear++
          continue
        }
        // 起终点附近的途经点：原来 800 米内一律跳过（防 navi 报"起终点过近"）。
        // 但城区里从家门口出来的头几百米恰好是最容易撞点位的一段，整段不给绕
        // 就等于主动放弃。改为"先攒着"：远处锚点优先布，末尾再按净空补足（见下）。
        // 半径用 endGuardM（随行程长度收缩），不再是固定的 800 米。
        //
        // 【双子点必须豁免】短行程（od=1376m → endGuardM=482m）里，摄像头前后 320m
        // 的两个锚点**都**落在保护区里，会被双双 defer，末尾"只补 1 个"——
        // 前后夹击的结构直接退化回单点，等于白改。这里让双子点直接入列：
        // 它们离终点仍有 300m 以上（终点保护区外），navi 判定"起终点过近"的风险很小，
        // 而"夹出一段平行通道"的价值远大于这点风险。
        const nearEnd: boolean = distanceBetweenM(bestCand, origin) < endGuardM ||
          distanceBetweenM(bestCand, destination) < endGuardM
        if (nearEnd && !canTwin) {
          let dupNear: boolean = false
          for (let w = 0; w < deferredNearEnd.length; w++) {
            if (distanceBetweenM(bestCand, deferredNearEnd[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              dupNear = true
              break
            }
          }
          if (!dupNear) {
            deferredNearEnd.push(bestCand)
          }
          skipEnd++
          continue
        }
        // 与已有/同批途经点过近的放弃（防 navi 途经点过近报错）
        let tooClose: boolean = false
        for (let w = 0; w < existingWaypoints.length; w++) {
          if (distanceBetweenM(bestCand, existingWaypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
            tooClose = true
            break
          }
        }
        if (!tooClose) {
          for (let w = 0; w < waypoints.length; w++) {
            if (distanceBetweenM(bestCand, waypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              tooClose = true
              break
            }
          }
        }
        if (tooClose) {
          skipExisting++
          logi('avoid build side ' + side + ': twin/candidate too close to existing waypoint, skip'
            + ' (arclen=' + Math.round(anchor.arclenM) + 'm, clear='
            + Math.round(bestClear) + 'm)')
          continue
        }
        waypoints.push(bestCand)
        groupWaypoints++
        if (canTwin) {
          // 双子点逐点打日志：下次判读能直接看出两个锚点是否真的落在摄像头前后两侧
          logi('avoid twin side ' + side + ' [' + (k === 0 ? 'south' : 'north') + ']: arclen='
            + Math.round(anchor.arclenM) + 'm, clear=' + Math.round(bestClear)
            + 'm, pt=' + bestCand.latitude.toFixed(6) + ',' + bestCand.longitude.toFixed(6))
        }
        if (bestClear < minClear) {
          minClear = bestClear
        }
      }
      if (groupWaypoints > 0) {
        groupsWithWaypoint++
      }
    }
    // ── 入口改道：让车从终点侧方进入，跳开末段原路 ────────────────────
    //
    // 【为什么需要这一层】实测育知路 → 回南北路：摄像头在育知路上（arclen=1674m），
    // 终点在 178m 之后的回南北路上。基准路线是"沿育知路北上穿过摄像头，再右转东进"。
    // 前面所有绕行（双子点、东西侧横移、走廊）都**以沿育知路北上开头**——
    // 日志里每条候选都是 `首段朝北(N219,E-16)`，而摄像头就在这段路上，
    // 于是绕 3253 / 4042 / 9280 米，开头那一下照样穿过它，clear 永远是 0~4m。
    //
    // 病根不在绕多远，在**从哪个方向接近终点**。摄像头朝南抓拍（南向北），
    // 车北上时正对镜头；若改从终点侧方横向进入，末段原路整段不必走，
    // 摄像头自然不被拍——用户的原话就是"从西往东走的话先到终点"。
    //
    // 【为什么不再硬编码朝西】旧版写死 offsetLatLng(origin, 0, -westShiftM)，
    // 只对"终点在摄像头东侧、原路南北向"这一种拓扑成立；原路是东西向、
    // 或终点在摄像头另一侧时完全失效，且**无条件**吃掉 2 个 AVOID_WAYPOINT_LIMIT
    // 名额，把本该留给常规绕行的预算挤掉。
    //
    // 现在按**末段路线的法线**取左右两个候选：不论末段朝东南西北，
    // 法线都指向"侧方"，车必须先横移到侧方再进终点，接近方向就被改写了。
    // 两个候选各算一次净空，**只布净空更好的那一个**——只占 1 个名额，
    // 也避免左右两点让 navi 来回横跳。
    //
    // 【三个条件同时满足才布，否则一个名额都不占】
    //   1) 有命中点，且不是局部精修；
    //   2) 常规策略一个点都没布上（waypoints.length === 0）——布上了就不该再抢名额；
    //   3) 末段命中点距终点 < endGuardM * 1.5，即"最后这一段就是撞点的那一段"。
    if (hits.length > 0 && !localRefine && waypoints.length === 0
      && distanceBetweenM(hits[0].camera, destination) < endGuardM * 1.5) {
      const totalLenM: number = RouteService.polylineLengthM(route.polyline)
      // 取末段（最后 120 米，短行程按 15% 收）的方向，用它算法线
      const tailArclenM: number = Math.max(0,
        totalLenM - Math.min(120, totalLenM * 0.15))
      const tail: PolylineArclenPoint | null = pointAtArclenOnPolyline(route.polyline, tailArclenM)
      if (tail !== null) {
        // 偏移量要足够跨过一条平行道路，又不至于把车拽到隔条街去
        const entryM: number = Math.max(320,
          Math.min(900, distanceBetweenM(origin, destination) * 0.3))
        let bestEntry: mapCommon.LatLng | null = null
        let bestEntryClear: number = -1
        let bestEntrySide: string = ''
        // 法线两向：右转 90° = (dirEast, -dirNorth)，左转 90° = (-dirEast, dirNorth)
        const sides: Array<string> = ['right', 'left']
        for (let s = 0; s < sides.length; s++) {
          const sign: number = s === 0 ? 1 : -1
          const offN: number = tail.dirEast * entryM * sign
          const offE: number = -tail.dirNorth * entryM * sign
          const raw: mapCommon.LatLng = RouteService.offsetLatLng(destination, offN, offE)
          const snappedRaw: mapCommon.LatLng | null = RouteService.snapToRoads(
            raw, roads, destination)
          // 吸附失败不能直接放弃：侧方道路可能从未被 navi 走过，roads 里没有折线。
          // 退回几何点交给 navi 就近接入，最终由"重规划后里程是否畸变"兜底。
          const pt: mapCommon.LatLng = snappedRaw === null ? raw : snappedRaw
          if (distanceBetweenM(pt, destination) < AVOID_MIN_WAYPOINT_GAP_M * 0.5) {
            logi('avoid entry side ' + sides[s] + ': too close to destination, skip')
            continue
          }
          let dup: boolean = false
          for (let w = 0; w < waypoints.length; w++) {
            if (distanceBetweenM(pt, waypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              dup = true
              break
            }
          }
          if (dup) {
            logi('avoid entry side ' + sides[s] + ': duplicate of existing waypoint, skip')
            continue
          }
          const clearM: number = RouteService.clearMAt(pt, pool, index)
          logi('avoid entry side ' + sides[s] + ': offset=' + Math.round(entryM)
            + 'm, snapped=' + (snappedRaw !== null) + ', clear=' + Math.round(clearM) + 'm')
          if (clearM > bestEntryClear) {
            bestEntryClear = clearM
            bestEntry = pt
            bestEntrySide = sides[s]
          }
        }
        if (bestEntry !== null && waypoints.length + 1 <= maxNew) {
          // 入口引导点必须在终点之前经过，所以追加到末尾（waypoints 是沿途顺序）
          waypoints.push(bestEntry)
          logi('avoid entry: picked ' + bestEntrySide + ' side, clear='
            + Math.round(bestEntryClear) + 'm, lastHitToDest='
            + Math.round(distanceBetweenM(hits[0].camera, destination)) + 'm')
        } else if (bestEntry !== null) {
          logi('avoid entry: no waypoint budget (used=' + waypoints.length
            + ', maxNew=' + maxNew + ')')
        }
      }
    }
    // 近端候选（距起终点 <AVOID_MIN_END_DIST_M，防 navi 报"起终点过近"）：
    //   1) 远处一个都没布上 → 直接用最干净的那个，总比整条不绕好；
    //   2) 远处布上了，但近端还有更干净的点 → 补 1 个，把"从家门口出来那几百米"
    //      这段也压下去。这段恰恰是城区撞点最密的地方，整段放弃会让侧线净空
    //      怎么都上不去，上层永远判不达标。
    // 只补 1 个：近端途经点越多，navi 越容易把路线往起点方向拽，绕出无意义的折返。
    //
    // 【两点链式引导】起点南侧 + 西侧，强制 navi 走「南 → 西 → 北」。
    //
    // 【为什么单点不够】实测育知路一线：起点在育知路上，摄像头在起点正北 615 米。
    // 只布一个南侧点时，navi 的路线是「先北上过摄像头、再掉头折回南侧点」，
    // 多花 27 秒也算满足"经过途经点"——等于白布（实测 clear=1m）。
    //
    // 【为什么两点能逼出来】navi 的途经点是按顺序经过的。
    //   第一个点放在起点正南：navi 必须先从起点往南走；
    //   第二个点放在第一个点的正西：navi 到了南侧点后必须往西拐，
    //   而西侧那条路就是育知西路——之后一路向北到终点，整条链就通了。
    //
    // 【为什么第二个点不再往南】如果第二个点还往南，navi 会理解成"继续南下"，
    // 而不是"拐到西边那条路上"。只有往西才能触发"换路"。
    //
    // 【落点必须吸附到真实道路】几何推算的点可能落在小区院子里。
    // 用 snapToRoads 吸到 navi 返回过的折线上；吸不到就放弃这组点，
    // 不硬塞——硬塞一个不在路上的点，navi 会穿小区绕圈。
    // 【已停用】旧的"起点南侧 + 西侧"两点链。
    //
    // 它试图让车"先南下再西拐"，但落在**起点段**、第二点仍贴着育知路，
    // 车到点后照样回育知路北上撞摄像头。实测该分支从未生效（`add 2-point chain`
    // 在历次日志中一次都没打印），说明条件本来就难满足。
    // 现由上面的"入口改道（先西再东）"取代——那个是沿**终点侧东西向道路**布的，
    // 直接改变接近终点的方向，才真正绕得开育知路上朝南抓拍的设备。
    // 保留代码结构但不执行，避免与入口改道的 unshift 顺序打架。
    const legacyChainEnabled: boolean = false
    if (legacyChainEnabled && side === 1 && waypoints.length + 2 <= maxNew && hits.length > 0) {
      const odLeadM: number = distanceBetweenM(origin, hits[0].camera)
      // 引导距离：必须越过摄像头，让"先北上再折回"的代价明显高于"先南下"
      const leadInM: number = Math.max(420, odLeadM * 1.4)
      const startOnLine: PolylineArclenPoint | null = pointAtArclenOnPolyline(
        route.polyline, Math.min(50, RouteService.polylineLengthM(route.polyline) * 0.1))
      if (startOnLine !== null) {
        // 第一个点：起点正南，逼 navi 先南下
        const backN: number = -startOnLine.dirNorth * leadInM
        const backE: number = -startOnLine.dirEast * leadInM
        const southPt: mapCommon.LatLng = RouteService.offsetLatLng(origin, backN, backE)
        const southSnapped: mapCommon.LatLng | null = RouteService.snapToRoads(
          southPt, roads, origin)
        // 第二个点：在第一个点的正西，逼 navi 拐到育知西路
        // 偏移量取 起点到终点横向距离 的 1.2 倍（约 400 米），
        // 保证落点越过育知路，落在育知西路上
        const westM: number = Math.max(350, distanceBetweenM(origin, destination) * 0.35)
        if (southSnapped !== null) {
          const westPt: mapCommon.LatLng = RouteService.offsetLatLng(
            southSnapped, 0, -westM)
          const westSnapped: mapCommon.LatLng | null = RouteService.snapToRoads(
            westPt, roads, southSnapped)
          if (westSnapped !== null) {
            const dSouth: number = distanceBetweenM(southSnapped, origin)
            const dWest: number = distanceBetweenM(westSnapped, southSnapped)
            // 两点之间、以及两点与已有途经点之间，都必须 ≥ AVOID_MIN_WAYPOINT_GAP_M
            let dup: boolean = false
            for (let w = 0; w < waypoints.length; w++) {
              if (distanceBetweenM(southSnapped, waypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M
                || distanceBetweenM(westSnapped, waypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
                dup = true
                break
              }
            }
            if (!dup && dSouth >= AVOID_MIN_WAYPOINT_GAP_M * 0.5
              && dWest >= AVOID_MIN_WAYPOINT_GAP_M * 0.5) {
              waypoints.unshift(westSnapped)   // 先经过的点放前面？不，navi 按数组顺序
              waypoints.unshift(southSnapped)  // 所以南侧点是第一个
              logi('avoid build side ' + side + ': add 2-point chain, south='
                + Math.round(dSouth) + 'm, west=' + Math.round(dWest)
                + 'm, south clear='
                + Math.round(RouteService.clearMAt(southSnapped, pool, index))
                + 'm, west clear='
                + Math.round(RouteService.clearMAt(westSnapped, pool, index)) + 'm')
            }
          }
        }
      }
    }
    if (deferredNearEnd.length > 0) {
      // 近端候选的净空先算一遍再排序：原来在排序比较器里反复全池扫描，
      // 且"要不要补近端点"误用了 nearClear[0]（第一个入队候选的净空），
      // 和排序后的最优候选对不上——统一改成按"净空最好的近端候选"判断。
      const nearScored: Array<NearEndCandidate> = []
      for (let n = 0; n < deferredNearEnd.length; n++) {
        nearScored.push({
          point: deferredNearEnd[n],
          clearM: RouteService.clearMAt(deferredNearEnd[n], pool, index)
        })
      }
      nearScored.sort((x: NearEndCandidate, y: NearEndCandidate): number => y.clearM - x.clearM)
      if (waypoints.length === 0) {
        const pick: NearEndCandidate = nearScored[0]
        waypoints.push(pick.point)
        minClear = pick.clearM
        groupsWithWaypoint = 1
        logi('avoid build side ' + side + ': only near-end candidate available, using it')
      } else if (waypoints.length < maxNew
        && nearScored[0].clearM > (minClear === Number.MAX_VALUE ? -1 : minClear)) {
        for (let n = 0; n < nearScored.length; n++) {
          let tooClose: boolean = false
          for (let w = 0; w < existingWaypoints.length; w++) {
            if (distanceBetweenM(nearScored[n].point, existingWaypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              tooClose = true
              break
            }
          }
          for (let w = 0; w < waypoints.length && !tooClose; w++) {
            if (distanceBetweenM(nearScored[n].point, waypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              tooClose = true
            }
          }
          if (tooClose) {
            continue
          }
          const beforeClear: number = minClear
          waypoints.push(nearScored[n].point)
          if (nearScored[n].clearM < minClear) {
            minClear = nearScored[n].clearM
          }
          const shown: string = beforeClear >= Number.MAX_VALUE / 2
            ? 'none' : Math.round(beforeClear) + 'm'
          logi('avoid build side ' + side + ': added near-end waypoint, clear='
            + Math.round(nearScored[n].clearM) + 'm (side min was ' + shown + ')')
          break
        }
      }
    }
    result.waypoints = waypoints
    result.groupCovered = groupsWithWaypoint
    result.clearM = minClear === Number.MAX_VALUE ? 0 : minClear
    logi('avoid build side ' + side + (spread ? ' spread' : ' bump')
      + ' angle ' + angleDeg + '°: hits=' + hits.length + ' groups=' + groups.length
      + ' covered=' + groupsWithWaypoint + ' waypoints=' + waypoints.length
      + ' clear=' + Math.round(result.clearM) + 'm (skip unclear=' + skipUnclear
      + ', near-end=' + skipEnd + ', near-existing=' + skipExisting + ')')
    return result
  }

  /**
   * 给单个锚点造一个偏离原路线的途经点（串联绕行用）。
   * 与 buildDetourWaypoints 的区别：只处理一个锚点、不聚类、不管间距去重，
   * 由调用方逐簇调用、每次只负责把当前这一簇推离路线。
   *
   * 偏移方向同样按 AVOID_SWEEP_ANGLES_BUMP 角度档扫描（原来只有正垂直一个方向，
   * 垂直落点是小区/水面时这一簇就彻底没戏）；偏移档取 spec.offsetCandidates，
   * 按"第一个净空达标（≥ spec.waypointClearM）的最近档即采用"——与鼓包模式
   * 同一教训：取"净空最大"的档会把小绕行推到几公里外，navi 绕出更长的路线
   * 反而撞更多点位。所有角度都不达标时才退回净空最大的近端安全候选。
   * 距起终点 ≥AVOID_MIN_END_DIST_M 的档优先；全在近端保护区时退回离起终点
   * 最远的档（城区起点段本来就该绕，整簇放弃反而绕不开）。
   * 返回 null 表示该侧一个坐标都造不出来。
   *
   * 【当前没有调用点】保留作为单簇绕行的参考实现。真要启用时记得把
   * buildDetourWaypoints 那套 index 参数一并接进来——这里仍走
   * nearestCameraDistanceM 的全池扫描，启用后会成为主线程热点。
   */
  private static buildSingleDetour(anchor: RouteHit, side: number,
    pool: Array<CameraCandidate>, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, spec: RouteModeSpec,
    endGuardM: number): mapCommon.LatLng | null {
    let bestSafeCand: mapCommon.LatLng | null = null
    let bestSafeClear: number = -1
    let fallbackCand: mapCommon.LatLng | null = null
    let fallbackScore: number = -1
    // 偏移档同样按行程长度收缩（与 buildDetourWaypoints 一致）：
    // 500 米级行程上直接用 500~2000 米的偏移档，navi 会规划出先出去再回来的大回环。
    const odM: number = distanceBetweenM(origin, destination)
    const offsetScale: number = Math.min(1, Math.max(0.45, odM / 3000))
    for (let a = 0; a < AVOID_SWEEP_ANGLES_BUMP.length; a++) {
      const angleRad: number = AVOID_SWEEP_ANGLES_BUMP[a] * DEG_TO_RAD
      const perpRatio: number = Math.cos(angleRad)
      const alongRatio: number = Math.sin(angleRad)
      // side>0 (L) = 真左侧：(east=-dirNorth, north=+dirEast)，
      // 与 CameraClusterGeometry 修正后的左右侧定义保持一致
      const northSign: number = side > 0 ? anchor.dirEast : -anchor.dirEast
      const eastSign: number = side > 0 ? -anchor.dirNorth : anchor.dirNorth
      for (let d = 0; d < spec.offsetCandidates.length; d++) {
        const dist: number = Math.max(AVOID_MIN_WAYPOINT_GAP_M,
          Math.round(spec.offsetCandidates[d] * offsetScale))
        // 垂直分量 + 沿行进方向的分量（斜向模式两者合成一个偏角）
        const northM: number = dist * northSign * perpRatio + dist * anchor.dirNorth * alongRatio
        const eastM: number = dist * eastSign * perpRatio + dist * anchor.dirEast * alongRatio
        const cand: mapCommon.LatLng = RouteService.offsetLatLng(anchor.point, northM, eastM)
        const clear: number = RouteService.nearestCameraDistanceM(cand, pool)
        const endM: number = Math.min(distanceBetweenM(cand, origin),
          distanceBetweenM(cand, destination))
        if (endM >= endGuardM) {
          if (clear >= spec.waypointClearM) {
            // 第一个净空达标的最近偏移档即采用：角度从小到大，越靠前越贴近原方向
            return cand
          }
          if (clear > bestSafeClear) {
            bestSafeCand = cand
            bestSafeClear = clear
          }
        } else if (endM > fallbackScore) {
          // 全在保护区里时，取"离起终点最远"的那档（最不容易触发 navi 报错）
          fallbackScore = endM
          fallbackCand = cand
        }
      }
    }
    if (bestSafeCand !== null) {
      return bestSafeCand
    }
    if (fallbackCand !== null) {
      logi('avoid chain: all offsets inside 800m of endpoints, using farthest one (side '
        + side + ', ' + Math.round(fallbackScore) + 'm)')
    }
    return fallbackCand
  }

  /** 簇内距目标弧长最近的命中（铺开途经点的锚点） */
  private static nearestHitByArclen(hits: Array<RouteHit>, targetArclenM: number): RouteHit {
    let nearest: RouteHit = hits[0]
    let bestDiff: number = Math.abs(hits[0].arclenM - targetArclenM)
    for (let i = 1; i < hits.length; i++) {
      const diff: number = Math.abs(hits[i].arclenM - targetArclenM)
      if (diff < bestDiff) {
        bestDiff = diff
        nearest = hits[i]
      }
    }
    return nearest
  }

  /**
   * 折线上**判定半径内**距 p 最近的点（点位比对专用，走分块粗筛）。
   *
   * 【与 closestOnPolyline 的分工】后者要返回"哪怕很远也最近的几何点"（途经点吸附、
   * 净空查询要用），所以必须扫完整条折线。点位比对不需要那个语义：三个比对入口
   * （matchCamerasOnRoute / collectHits / evaluateAvoidMetrics）拿到结果后第一件事
   * 就是判 `offsetM > ROUTE_CAMERA_THRESHOLD_M` 并丢弃，而方向关本身也是同一个
   * 12 米口径（CameraDirectionEngine.inCaptureZone 内部再卡一次 12）。
   * 所以"半径外"等价于"不算命中"，可以放心地整块跳过。
   *
   * 【为什么这不改判定】粗筛只跳过"整块都在半径外"的线段，半径内的线段一段不少地
   * 参与投影，返回的仍是被拍区域内离镜头最近的那个点；结果与全量扫描逐位相同。
   *
   * @param reachM 判定半径（米），传 ROUTE_CAMERA_THRESHOLD_M
   * @param direction 拍向文字：有值时同时找"可拍区域内"的最近点（扇形侧方经过的场景）
   */
  private static closestOnPolylineWithin(p: mapCommon.LatLng, chunks: PolylineChunks,
    reachM: number, direction: string | undefined): RouteHit | null {
    const line: Array<mapCommon.LatLng> = chunks.line
    if (line.length < 2 || chunks.starts.length === 0) {
      return null
    }
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = Math.cos(p.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
    if (!(kLon > 0) || !(reachM > 0)) {
      return null
    }
    const reach2: number = reachM * reachM
    // 块包围盒外扩量（度）：与投影用的是同一套局部平面换算，保证"半径内必被收进"
    const dLat: number = reachM / kLat
    const dLon: number = reachM / kLon
    let best: RouteHit | null = null
    let bestDist2: number = Number.MAX_VALUE
    let bestZone: RouteHit | null = null
    let bestZoneDist2: number = Number.MAX_VALUE
    // 起点就按判定半径排斥：半径外的线段既不可能更近、也不可能在可拍区域内
    const skip2: number = reach2
    for (let c = 0; c < chunks.starts.length; c++) {
      if (p.latitude < chunks.minLat[c] - dLat || p.latitude > chunks.maxLat[c] + dLat
        || p.longitude < chunks.minLon[c] - dLon || p.longitude > chunks.maxLon[c] + dLon) {
        continue
      }
      const from: number = chunks.starts[c]
      const to: number = chunks.ends[c]
      for (let i = from; i < to; i++) {
        const ax: number = (line[i].longitude - p.longitude) * kLon
        const ay: number = (line[i].latitude - p.latitude) * kLat
        const dx: number = (line[i + 1].longitude - line[i].longitude) * kLon
        const dy: number = (line[i + 1].latitude - line[i].latitude) * kLat
        const len2: number = dx * dx + dy * dy
        if (len2 === 0) {
          continue
        }
        // 线段包围盒快速排斥（与 closestOnPolyline 同一判据）
        const ax2: number = ax + dx
        const ay2: number = ay + dy
        const bx0: number = ax < ax2 ? ax : ax2
        const bx1: number = ax < ax2 ? ax2 : ax
        const by0: number = ay < ay2 ? ay : ay2
        const by1: number = ay < ay2 ? ay2 : ay
        const ex: number = bx0 > 0 ? bx0 : (bx1 < 0 ? -bx1 : 0)
        const ey: number = by0 > 0 ? by0 : (by1 < 0 ? -by1 : 0)
        if (ex * ex + ey * ey > skip2) {
          continue
        }
        const len: number = Math.sqrt(len2)
        let t: number = -(ax * dx + ay * dy) / len2
        if (t < 0) {
          t = 0
        } else if (t > 1) {
          t = 1
        }
        const cx: number = ax + t * dx
        const cy: number = ay + t * dy
        const dist2: number = cx * cx + cy * cy
        if (dist2 <= reach2 && dist2 < bestDist2) {
          bestDist2 = dist2
          best = RouteService.buildRouteHit(p, p, -1, direction, kLat, kLon,
            chunks.cum[i] + t * len, len, cx, cy, dist2, dx, dy)
        }
        // 可拍区域找点：只有离镜头够近的段才做（绝大多数段很远，不付这份代价）
        if (direction !== undefined && dist2 <= reach2) {
          const off: number = Math.sqrt(dist2)
          const inv: number = off > 0 ? 1 / off : 0
          let zx: number = cx
          let zy: number = cy
          let zt: number = t
          if (!CameraDirectionEngine.inCaptureZone(direction, cx * inv, cy * inv, off,
            ROUTE_CAMERA_THRESHOLD_M)) {
            zt = RouteEvaluationEngine.nearestZoneTOnSegment(ax, ay, dx, dy, direction,
              ROUTE_CAMERA_THRESHOLD_M)
            if (zt < 0) {
              continue
            }
            zx = ax + zt * dx
            zy = ay + zt * dy
          }
          const zd2: number = zx * zx + zy * zy
          if (zd2 < bestZoneDist2) {
            bestZoneDist2 = zd2
            bestZone = RouteService.buildRouteHit(p, p, -1, direction, kLat, kLon,
              chunks.cum[i] + zt * len, len, zx, zy, zd2, dx, dy)
          }
        }
      }
    }
    if (bestZone !== null) {
      return bestZone
    }
    return best
  }

  /**
   * 折线上距 p 最近的点：命中位置、从起点起的近似弧长、命中段行进方向单位向量（局部平面米制投影）。
   * camera/offsetM/direction 由调用方带入（p 就是摄像头本体时），用于红圈半径与拍向判定；
   * 不传则视为"纯几何投影"（内部调用只关心点与弧长的场景）。
   *
   * 传 direction 时按"可拍区域"找点：折线进入过镜头可拍区域就返回区域内离镜头最近的点
   * （单向扇形从侧方经过时，纯几何最近点在扇形外，拿它判会漏）；
   * 整条折线都没进过区域才退回纯几何最近点。与 RouteEvaluationEngine.projectOntoPolyline 同口径。
   */
  private static closestOnPolyline(p: mapCommon.LatLng, polyline: Array<mapCommon.LatLng>,
    camera?: mapCommon.LatLng, offsetM?: number, direction?: string): RouteHit | null {
    if (polyline.length < 2) {
      return null
    }
    const camLatLng: mapCommon.LatLng = camera === undefined ? p : camera
    const camOffset: number = offsetM === undefined ? -1 : offsetM
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = Math.cos(p.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
    const reach: number = direction === undefined ? 0
      : CameraDirectionEngine.captureReachM(direction, ROUTE_CAMERA_THRESHOLD_M)
    const reach2: number = reach * reach
    let arclen: number = 0
    let best: RouteHit | null = null
    let bestDist2: number = Number.MAX_VALUE
    let bestZone: RouteHit | null = null
    let bestZoneDist2: number = Number.MAX_VALUE
    // 线段包围盒排斥阈值（平方）。初值 MAX_VALUE = 还没找到候选，一段都不排斥；
    // 找到候选后收紧到 max(当前最近距离², 可拍半径²)。
    let skip2: number = Number.MAX_VALUE
    for (let i = 0; i + 1 < polyline.length; i++) {
      const ax: number = (polyline[i].longitude - p.longitude) * kLon
      const ay: number = (polyline[i].latitude - p.latitude) * kLat
      const dx: number = (polyline[i + 1].longitude - polyline[i].longitude) * kLon
      const dy: number = (polyline[i + 1].latitude - polyline[i].latitude) * kLat
      const len2: number = dx * dx + dy * dy
      if (len2 === 0) {
        continue
      }
      const len: number = Math.sqrt(len2)
      // 包围盒快速排斥：p 在局部坐标里就是原点，线段包围盒若整体离原点
      // 比 skip2 还远，这段既不可能更近、也不可能有可拍区内的点，直接跳过。
      // 阈值取 max(bestDist, reach)：reach 那一路是给"侧方扇形"留的——
      // 纯几何最近点可能远，但扇形边缘的点仍可能在可拍区内。
      if (skip2 !== Number.MAX_VALUE) {
        const ax2: number = ax + dx
        const ay2: number = ay + dy
        const bx0: number = ax < ax2 ? ax : ax2
        const bx1: number = ax < ax2 ? ax2 : ax
        const by0: number = ay < ay2 ? ay : ay2
        const by1: number = ay < ay2 ? ay2 : ay
        const ex: number = bx0 > 0 ? bx0 : (bx1 < 0 ? -bx1 : 0)
        const ey: number = by0 > 0 ? by0 : (by1 < 0 ? -by1 : 0)
        if (ex * ex + ey * ey > skip2) {
          arclen += len
          continue
        }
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
      if (dist2 < bestDist2) {
        bestDist2 = dist2
        skip2 = Math.max(bestDist2, reach2)
        best = RouteService.buildRouteHit(p, camLatLng, camOffset, direction, kLat, kLon,
          arclen + t * len, len, cx, cy, dist2, dx, dy)
      }
      // 可拍区域找点：只有离镜头够近的段才做（绝大多数段很远，不付这份代价）
      if (direction !== undefined && dist2 <= reach2) {
        const off: number = Math.sqrt(dist2)
        const inv: number = off > 0 ? 1 / off : 0
        let zx: number = cx
        let zy: number = cy
        let zt: number = t
        if (!CameraDirectionEngine.inCaptureZone(direction, cx * inv, cy * inv, off,
          ROUTE_CAMERA_THRESHOLD_M)) {
          zt = RouteEvaluationEngine.nearestZoneTOnSegment(ax, ay, dx, dy, direction,
            ROUTE_CAMERA_THRESHOLD_M)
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
          bestZone = RouteService.buildRouteHit(p, camLatLng, camOffset, direction, kLat, kLon,
            arclen + zt * len, len, zx, zy, zd2, dx, dy)
        }
      }
      arclen += len
    }
    if (bestZone !== null) {
      return bestZone
    }
    return best
  }

  /** RouteHit 组装：局部米制坐标 → 命中点经纬度 + 镜头方位 + 行进方向 */
  private static buildRouteHit(p: mapCommon.LatLng, camLatLng: mapCommon.LatLng, camOffset: number,
    direction: string | undefined, kLat: number, kLon: number,
    arclenM: number, len: number, cx: number, cy: number, dist2: number,
    dx: number, dy: number): RouteHit {
    const hitLat: number = p.latitude + cy / kLat
    const hitLon: number = p.longitude + cx / kLon
    // 命中点 → 摄像头本体的单位向量（镜头的方位）。
    // 这里必须用 camLatLng 而不是 p：参数化时 p 可能只是投影基准，
    // 真正的镜头坐标在 camLatLng，混用会让"镜头在车的哪一侧"整体偏掉。
    const tcE: number = (camLatLng.longitude - hitLon) * kLon
    const tcN: number = (camLatLng.latitude - hitLat) * kLat
    const tcLen: number = Math.sqrt(tcE * tcE + tcN * tcN)
    return {
      point: {
        latitude: hitLat,
        longitude: hitLon
      },
      arclenM: arclenM,
      dirEast: dx / len,
      dirNorth: dy / len,
      camera: camLatLng,
      // 调用方没给偏移量时用本次投影距离（p 就是摄像头本体的情况）
      cameraOffsetM: camOffset >= 0 ? camOffset : Math.sqrt(dist2),
      captureDirection: direction,
      // 镜头正好压在路线上（tcLen=0）时给零向量，判定层按"无方位信息"保守处理
      toCamEast: tcLen > 0 ? tcE / tcLen : 0,
      toCamNorth: tcLen > 0 ? tcN / tcLen : 0
    }
  }

  /** 基准点向北/东偏移指定米数后的坐标（局部平面近似，小范围有效） */
  private static offsetLatLng(base: mapCommon.LatLng, northM: number, eastM: number): mapCommon.LatLng {
    const cosLat: number = Math.cos(base.latitude * DEG_TO_RAD)
    return {
      latitude: base.latitude + northM / (DEG_TO_RAD * EARTH_RADIUS_M),
      longitude: base.longitude + eastM / (cosLat * DEG_TO_RAD * EARTH_RADIUS_M)
    }
  }

  /**
   * 把一次规划返回的所有路线折线收进"真实路网"集合（供途经点吸附使用）。
   * 折线去重：长度小于 2 的丢弃，已经收过的同一条不再重复压入。
   */
  private static collectRoads(knownRoads: Array<Array<mapCommon.LatLng>>,
    routes: Array<RoutePlanItem>): void {
    for (let i = 0; i < routes.length; i++) {
      const line: Array<mapCommon.LatLng> = routes[i].polyline
      if (line.length < 2) {
        continue
      }
      // 粗判重：点位数 + 首尾点一致即视为同一条（不必算全量签名，这个集合会越来越长）
      let dup: boolean = false
      const first: mapCommon.LatLng = line[0]
      const last: mapCommon.LatLng = line[line.length - 1]
      for (let j = 0; j < knownRoads.length; j++) {
        const old: Array<mapCommon.LatLng> = knownRoads[j]
        if (old.length !== line.length) {
          continue
        }
        if (old[0].latitude === first.latitude && old[0].longitude === first.longitude
          && old[old.length - 1].latitude === last.latitude
          && old[old.length - 1].longitude === last.longitude) {
          dup = true
          break
        }
      }
      if (!dup) {
        knownRoads.push(line)
      }
    }
  }

  /**
   * 把几何平移得到的候选途经点吸附到真实路网上（roads = navi 返回过的路线折线集合）。
   *
   * 【为什么必须做这一步】途经点原本是"从原路线垂直平移 N 米"的裸坐标，
   * 平移量在 200~500 米之间——城区里这段距离常常正好跨进小区院子、绿地或河道。
   * navi 把途经点当"必须经过"，于是会规划一条穿小区、掉头、再绕出来的路线：
   * 实测育知路一带直距 1377 米，交付里程 2863 米（2.08 倍），
   * 用户的原话是"为什么会走到小区里？"——不是绕远，是落点根本不在路上。
   *
   * 吸附规则：
   *  1) 在 roads 的所有折线上找距 raw 最近的点；
   *  2) 该点必须比"离锚点的距离"更远离锚点一点（否则吸附回原路等于没绕），
   *     且吸附位移不超过平移量的 1.5 倍（防止把途经点拽到八竿子外）；
   *  3) 找不到满足条件的路点则返回 null，让调用方换档/换角度，不硬塞。
   */
  private static snapToRoads(raw: mapCommon.LatLng, roads: Array<Array<mapCommon.LatLng>>,
    anchor: mapCommon.LatLng): mapCommon.LatLng | null {
    const rawToAnchorM: number = distanceBetweenM(raw, anchor)
    let best: mapCommon.LatLng | null = null
    let bestDist: number = Number.MAX_VALUE
    for (let i = 0; i < roads.length; i++) {
      const line: Array<mapCommon.LatLng> = roads[i]
      if (line.length < 2) {
        continue
      }
      const p: mapCommon.LatLng | null = snapToPolyline(raw, line)
      if (p === null) {
        continue
      }
      const d: number = distanceBetweenM(raw, p)
      if (d >= bestDist) {
        continue
      }
      // 吸附后仍需"离开原路线足够远"，否则等于把途经点又拉回原路（起不到绕行作用）
      const toAnchorM: number = distanceBetweenM(p, anchor)
      if (toAnchorM < rawToAnchorM * 0.5) {
        continue
      }
      // 吸附位移不能过大：否则等于凭空搬家，方向意图失真
      if (d > rawToAnchorM * 1.5) {
        continue
      }
      bestDist = d
      best = p
    }
    return best
  }

  /**
   * 用 navi 的 snapToRoads 把探针吸到真实道路，在发算路请求之前筛掉白问的点。
   *
   * 【为什么值得先问一次】探针是"距点位 PROBE_SIDE_M、垂直于行进方向"算出来的
   * 一个几何点，它落在哪条路上、或者附近压根没有路，只有地图数据知道。现在要发一次
   * 2~4 秒的算路请求，看返回折线才间接知道——日志里成片的
   * "途经点被 navi 吸附回主路，这次没真正探到"就是白问。
   * snapToRoads 几百毫秒就能拿到同样的答案。
   *
   * 【筛三种，其余一律放行】
   *   ① 吸附点落在基准路线上（<PROBE_SNAP_SAME_ROAD_M）：等于又吸回要离开的那条路；
   *   ② 吸附位移大得离谱（>PROBE_SNAP_MAX_M）：探针指向空地，途经点会把路线硬拽过去；
   *   ③ 与已保留的探针落在同一个位置（<PROBE_SNAP_DUP_M）：同一个地方问几遍，
   *      navi 给的答案都一样，纯属重复消耗探测预算。
   * 吸附失败（网络/服务异常）不算"没路"，一律放行——筛错了比不筛更糟。
   *
   * 【③ 为什么按距离不按 roadId】navi 的 roadId 是路段级，同一条路的相邻路段
   * 并不相等，按它判重等于没判（实测同一条路的同一个点两次吸附拿到不同 roadId）。
   *
   * @returns 与 pts 等长的布尔数组，false 表示该探针不用发请求
   */
  private static async filterProbeTargets(context: common.Context,
    pts: Array<mapCommon.LatLng>, tags: Array<string>,
    baseLine: Array<mapCommon.LatLng>): Promise<Array<boolean>> {
    const keep: Array<boolean> = []
    for (let i = 0; i < pts.length; i++) {
      keep.push(true)
    }
    if (pts.length === 0 || baseLine.length < 2) {
      return keep
    }
    const tasks: Array<Promise<navi.SnappedPoint | null>> = []
    for (let i = 0; i < pts.length; i++) {
      tasks.push(RouteService.snapProbeToRoad(context, pts[i]))
    }
    let snapped: Array<navi.SnappedPoint | null> = []
    try {
      snapped = await Promise.all(tasks)
    } catch (err) {
      logi('probe snap: failed (' + sv(err) + '), keep all ' + pts.length + ' probe(s)')
      return keep
    }
    let dropped: number = 0
    // 已保留探针的吸附结果：用来判断"后面这一档是不是又问同一个地方"
    const keptSnaps: Array<navi.SnappedPoint> = []
    for (let i = 0; i < pts.length; i++) {
      const s: navi.SnappedPoint | null = snapped[i]
      if (s === null) {
        continue
      }
      const at: mapCommon.LatLng = { latitude: s.latitude, longitude: s.longitude }
      const movedM: number = distanceBetweenM(pts[i], at)
      const toBaseM: number = RouteService.pointToLineDistanceM(at, baseLine)
      let why: string = ''
      if (toBaseM < PROBE_SNAP_SAME_ROAD_M) {
        why = 'snapped back to base road (' + Math.round(toBaseM) + 'm)'
      } else if (movedM > PROBE_SNAP_MAX_M) {
        why = 'no road near aim point (moved ' + Math.round(movedM) + 'm)'
      }
      // ③ 与已保留的探针落在同一个位置：问几遍都是同一个答案。
      //    按距离判，不按 roadId——navi 的 roadId 是路段级，同一条路的相邻路段
      //    并不相等（实测同一条路的同一点两次吸附拿到不同 roadId）。
      if (why.length === 0) {
        for (let k = 0; k < keptSnaps.length; k++) {
          const o: navi.SnappedPoint = keptSnaps[k]
          const gapM: number = distanceBetweenM(at,
            { latitude: o.latitude, longitude: o.longitude })
          if (gapM < PROBE_SNAP_DUP_M) {
            why = 'same spot as an earlier probe (' + Math.round(gapM) + 'm apart)'
            break
          }
        }
      }
      if (why.length > 0) {
        keep[i] = false
        dropped++
        logi('probe ' + tags[i] + ': skip before planning — ' + why)
      } else {
        keptSnaps.push(s)
      }
    }
    // 注意措辞：探测预算是 AVOID_PROBE_MAX_PLANS（远小于目标数），
    // 所以这里省下的不是"这么多次算路"，而是"不把这些名额浪费在无效点上"。
    logi('probe snap filter: keep ' + (pts.length - dropped) + '/' + pts.length
      + ' (' + dropped + ' unusable, budget freed for useful ones)')
    return keep
  }

  /** 单点吸附到道路；失败返回 null（调用方按"没结论"处理，不当成没路） */
  private static async snapProbeToRoad(context: common.Context,
    pt: mapCommon.LatLng): Promise<navi.SnappedPoint | null> {
    const params: navi.SnapToRoadsParams = { points: [pt] }
    try {
      const res: navi.SnapToRoadsResult = await navi.snapToRoads(context, params)
      if (res === undefined || res === null || res.snappedPoints === undefined
        || res.snappedPoints === null || res.snappedPoints.length === 0) {
        return null
      }
      return res.snappedPoints[0]
    } catch (err) {
      return null
    }
  }

  /** 点到折线的最短距离（米）：筛探针用，只做粗判 */
  private static pointToLineDistanceM(p: mapCommon.LatLng,
    line: Array<mapCommon.LatLng>): number {
    let best: number = Number.MAX_VALUE
    for (let i = 0; i + 1 < line.length; i++) {
      const d: number = pointToSegmentDistanceM(p, line[i], line[i + 1])
      if (d < best) {
        best = d
      }
    }
    return best
  }

  /**
   * 自动规避本次实际使用的"近端保护区"半径（米）。
   * 原先所有布点都硬用 AVOID_MIN_END_DIST_M=800：这个值来自 navi"起终点过近"的
   * 经验门槛，是按长行程总结的。起终点只隔 400~600 米时，整条路线上任何一点
   * 都落在 800 米内，布点集被压空，日志里成片的 "only near-end candidate
   * available" 就是结果——不是没算出来，是所有候选都被判"离起终点太近"。
   * 改为跟随行程长度收缩，并以 AVOID_END_GUARD_MIN_M 兜底。
   */
  private static endGuardRadiusM(origin: mapCommon.LatLng,
    destination: mapCommon.LatLng): number {
    const odM: number = distanceBetweenM(origin, destination)
    const scaled: number = odM * AVOID_END_GUARD_RATIO
    const guard: number = Math.min(AVOID_MIN_END_DIST_M, scaled)
    return Math.max(AVOID_END_GUARD_MIN_M, guard)
  }

  /** 候选点距全部在拍点位（已对齐，停拍不计）的最近距离（米） */
  /**
   * 净空查询：优先走空间索引，没有索引时退回全池扫描。
   *
   * 【为什么要换成索引】buildDetourWaypoints 每个角度档、每个候选锚点都要问一次
   * "我离最近的执法点位多远"，一次规划里要问几百次。全池扫描是 O(池大小)，
   * 6300 个点位 × 几百次 = 百万级距离计算，全压在主线程上。
   * 索引把单次查询压到 O(格内点数)，通常只有个位数。
   *
   * 【超过上限怎么记】一律记为 AVOID_CLEAR_MAX_RADIUS_M，与调用方
   * Math.min(..., AVOID_CLEAR_MAX_RADIUS_M) 的口径一致——超过这个半径的点位
   * 对"净空够不够"没有区别，都算足够干净，排序时同权即可。
   */
  private static clearMAt(cand: mapCommon.LatLng, pool: Array<CameraCandidate>,
    index: CameraSpatialEngine | null): number {
    if (index === null) {
      return RouteService.nearestCameraDistanceM(cand, pool)
    }
    const d: number = index.nearestActiveDistanceM(cand, AVOID_CLEAR_MAX_RADIUS_M)
    return d === Number.MAX_VALUE ? AVOID_CLEAR_MAX_RADIUS_M : d
  }

  private static nearestCameraDistanceM(cand: mapCommon.LatLng, pool: Array<CameraCandidate>): number {
    let min: number = Number.MAX_VALUE
    for (let i = 0; i < pool.length; i++) {
      const aligned: mapCommon.LatLng | null = pool[i].aligned
      if (aligned === null) {
        continue
      }
      const status: CameraPointStatus | undefined = pool[i].data.pointStatus
      if (!shouldAvoidCamera(status)) {
        continue
      }
      const d: number = distanceBetweenM(cand, aligned)
      if (d < min) {
        min = d
      }
    }
    return min
  }
}

export const routeService: RouteService = new RouteService()
