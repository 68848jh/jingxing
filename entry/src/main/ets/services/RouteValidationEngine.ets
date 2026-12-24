/**
 * 京行 - 路线验证引擎
 *
 * 【职责】给候选路线出两种结论：
 *   1) 中间断言 assess()：候选刚生成时就用，回答"这条还值不值得继续展开"；
 *   2) 最终验收 validate()：交付前用，回答"这条能不能标记为避让成功"。
 * 不负责找路线、不负责优化路线——那些是搜索与评估的事。
 *
 * 【为什么要有中间断言】旧方案只有最终验收：候选一条条生成、一条条重规划，
 * 每条 2~4 秒，直到最后才发现"命中数比基准还多"。中间断言在候选生成的第一时间
 * 就把它判死，不再为它消耗 navi 请求与后续展开。
 *
 * 【两者的区别是"标准"而不是"实现"】
 *   validate：hitCount === 0 才算通过（交付标准，最严）；
 *   assess  ：hitCount 比基准更差就直接剪掉，不比基准差就放行（筛选标准，相对）。
 *     用绝对标准（必须为 0）剪枝会把"比基准少命中 2 个、但还剩 1 个"的
 *     有效进展也丢掉——那恰恰是三级递进里最该保留的候选。
 *
 * 【为什么单独成引擎】旧方案里"是否避让成功"散落在 MapPage 二次校验与
 * RouteService 内部判定两处，各自再算一遍剩余点位，口径容易漂移。
 * 这里收敛成唯一出口：中间断言、新引擎内部验收、页面最终复检都走这里。
 */

import { mapCommon } from '@kit.MapKit'
import { CameraSpatialEngine } from './CameraSpatialEngine'
import { RouteSegment } from './RouteService'
import { RouteEvaluation, RouteEvaluationEngine } from './RouteEvaluationEngine'

const DEG_TO_RAD: number = Math.PI / 180
const EARTH_RADIUS_M: number = 6371000
/** 交付路线的最小正长度：低于它视为零长度折线（同点重复），不构成有效路线 */
const MIN_ROUTE_LENGTH_M: number = 1

/** 路线验证状态 */
export enum RouteValidationStatus {
  /** 通过最终避让验证（无剩余风险） */
  PASSED = 'passed',
  /** 仍存在有效摄像头风险 */
  HAS_REMAINING_RISK = 'has_remaining_risk',
  /** 路线数据无效（坐标非法 / 点数不足） */
  INVALID_ROUTE = 'invalid_route',
  /** 摄像头或路线数据不足，无法可靠验证 */
  INSUFFICIENT_DATA = 'insufficient_data'
}

/** 一次路线验证的结构化结果 */
export interface RouteValidationResult {
  /** 是否通过最终避让验证 */
  passed: boolean
  /** 验证状态 */
  status: RouteValidationStatus
  /** 仍然命中的有效摄像头数（PASSED 时为 0） */
  hitCount: number
  /** 命中摄像头的 id 列表（红圈/文案用） */
  hitCameraIds: string[]
  /** 无效坐标数量（INVALID_ROUTE 时 > 0） */
  invalidCoordinateCount: number
  /**
   * 搜索是否被截断（信息性字段，不参与 passed/status 判定）。
   * 截断只说明候选路线没有找全，不代表当前这条路线没避开——那是 hitCount 的事。
   * 两个维度不能混为一谈：hitCount=0 的路线即使搜索截断也仍可 PASSED。
   */
  searchTruncated: boolean
  /** 人类可读的结论描述 */
  message: string
}

/** 中间断言结论 */
export enum RoutePruneVerdict {
  /** 放行：不比基准差，值得继续展开 / 继续保留 */
  KEEP = 'keep',
  /** 剪枝：命中数超过容忍上限，立即丢弃，不再为它消耗预算 */
  PRUNE = 'prune',
  /** 剪枝：路线数据本身无效 */
  INVALID = 'invalid'
}

/** 一次中间断言的结果 */
export interface RoutePruneResult {
  /** 断言结论 */
  verdict: RoutePruneVerdict
  /** 是否保留（KEEP 为 true） */
  keep: boolean
  /**
   * 命中的摄像头数。
   * PRUNE / INVALID 时为已知的下界（INVALID 时为 -1，表示未评估）。
   */
  hitCount: number
  /** 是否已通过最终验收（hitCount === 0）：调用方可以直接停止搜索 */
  passed: boolean
  /** 该候选的评估明细；被剪枝时为 null（不保留引用，避免误用） */
  evaluation: RouteEvaluation | null
  /** 一句话原因，直接进日志 */
  reason: string
}

/** 中间断言的阈值 */
export interface RoutePrunePolicy {
  /**
   * 允许的命中数上限（含）。
   *
   * 【为什么按"基准命中数"定而不是固定为 0】0 是交付标准，不是筛选标准。
   * 基准命中 5 个时，一个只命中 3 个的候选虽然还没通过，但方向是对的，
   * 它是后续按簇布点的输入；按 0 剪掉就等于把唯一的进展扔掉。
   */
  maxHits: number
  /**
   * 是否在命中数持平时也剪掉"净空更差"的候选。
   *
   * 城区里两条候选常常命中数相同（都剩 1 个），区别在离摄像头多远。
   * 净空差的那个几乎不可能在后续布点中被救回来，早点剪掉省一次重规划。
   */
  pruneWeakTie: boolean
  /** 命中数持平时要求的最小净空（米）；低于它且 pruneWeakTie 为真则剪枝 */
  minClearM: number
}

/**
 * 路线验证引擎。
 * 复用 RouteEvaluationEngine 做实际命中评估，只负责把评估结果转成"验收/筛选结论"。
 */
export class RouteValidationEngine {
  private readonly evaluator: RouteEvaluationEngine
  private readonly index: CameraSpatialEngine

  constructor(evaluator: RouteEvaluationEngine, index: CameraSpatialEngine) {
    this.evaluator = evaluator
    this.index = index
  }

  /**
   * 中间断言：候选路线刚生成时判断它值不值得继续。
   *
   * 与 validate 的三点差异：
   *   ① 标准是"不比 baseHitCount 差"而不是"必须为 0"——见 RoutePrunePolicy.maxHits；
   *   ② 只在需要时才保留 evaluation 引用，被剪枝的候选不占内存；
   *   ③ 参数里带 allowRescue：调用方若明确表示"这条会被后续布点救回来"，
   *      可以传 true 放行命中数持平的弱候选（例如它的净空极差但途经点预算还充足）。
   *
   * @param polyline 候选折线
   * @param baseHitCount 基准路线的命中数（作为容忍上限）
   * @param policy 阈值；不传则只按 baseHitCount 判
   */
  assess(polyline: Array<mapCommon.LatLng>, baseHitCount: number,
    policy?: RoutePrunePolicy, roads?: Array<RouteSegment>): RoutePruneResult {
    // ① 数据有效性：无效折线不值得评估，直接剪
    if (polyline.length < 2) {
      return {
        verdict: RoutePruneVerdict.INVALID, keep: false, hitCount: -1,
        passed: false, evaluation: null, reason: '折线点数不足'
      }
    }
    for (let i = 0; i < polyline.length; i++) {
      const p: mapCommon.LatLng = polyline[i]
      if (!Number.isFinite(p.latitude) || !Number.isFinite(p.longitude)) {
        return {
          verdict: RoutePruneVerdict.INVALID, keep: false, hitCount: -1,
          passed: false, evaluation: null, reason: '折线含无效坐标'
        }
      }
    }
    // ② 索引为空无法判断风险：放行而不是剪枝——数据不足不等于候选不行，
    //    剪掉会让整个规避流程在"摄像头池暂时为空"时一条候选都留不下
    if (this.index.isEmpty()) {
      return {
        verdict: RoutePruneVerdict.KEEP, keep: true, hitCount: 0,
        passed: false, evaluation: null, reason: '摄像头数据不足，跳过断言'
      }
    }
    // ③ 实际评估
    const ev: RouteEvaluation = this.evaluator.evaluate(polyline, roads)
    if (ev.hitCount === 0) {
      return {
        verdict: RoutePruneVerdict.KEEP, keep: true, hitCount: 0, passed: true,
        evaluation: ev, reason: '已无剩余风险'
      }
    }
    const maxHits: number = policy !== undefined ? policy.maxHits : baseHitCount
    // ④ 比容忍上限更差：直接丢弃，不再展开
    if (ev.hitCount > maxHits) {
      return {
        verdict: RoutePruneVerdict.PRUNE, keep: false, hitCount: ev.hitCount, passed: false,
        evaluation: null,
        reason: '命中 ' + ev.hitCount + ' > 上限 ' + maxHits + '，剪枝'
      }
    }
    // ⑤ 命中数持平但净空极差：这类候选几乎不可能在后续布点中被救回来，
    //    剪掉可省一次 2~4 秒的重规划（城区最常见的"白跑一趟"）
    if (policy !== undefined && policy.pruneWeakTie
      && ev.hitCount === baseHitCount && ev.clearM < policy.minClearM) {
      return {
        verdict: RoutePruneVerdict.PRUNE, keep: false, hitCount: ev.hitCount, passed: false,
        evaluation: null,
        reason: '命中持平但净空 ' + Math.round(ev.clearM) + 'm < '
          + Math.round(policy.minClearM) + 'm，判为弱候选'
      }
    }
    return {
      verdict: RoutePruneVerdict.KEEP, keep: true, hitCount: ev.hitCount, passed: false,
      evaluation: ev,
      reason: '命中 ' + ev.hitCount + ' ≤ 上限 ' + maxHits + '，保留'
    }
  }

  /**
   * 验证一条路线是否真正满足避让要求。
   * @param searchTruncated 搜索是否被截断（仅作信息记录，不影响避让判定）
   */
  validate(polyline: Array<mapCommon.LatLng>, searchTruncated: boolean = false,
    roads?: Array<RouteSegment>): RouteValidationResult {
    // 1. 坐标有效性：任何 NaN / Infinity / 超出经纬度合法范围都算无效路线
    let invalid: number = 0
    for (let i = 0; i < polyline.length; i++) {
      const p: mapCommon.LatLng = polyline[i]
      if (!Number.isFinite(p.latitude) || !Number.isFinite(p.longitude)
        || Math.abs(p.latitude) > 90 || Math.abs(p.longitude) > 180) {
        invalid++
      }
    }
    if (invalid > 0) {
      return {
        passed: false,
        status: RouteValidationStatus.INVALID_ROUTE,
        hitCount: 0,
        hitCameraIds: [],
        invalidCoordinateCount: invalid,
        searchTruncated: searchTruncated,
        message: '路线含 ' + invalid + ' 个无效坐标'
      }
    }
    // 2. 路线长度有效：折线至少两点
    if (polyline.length < 2) {
      return {
        passed: false,
        status: RouteValidationStatus.INVALID_ROUTE,
        hitCount: 0,
        hitCameraIds: [],
        invalidCoordinateCount: 0,
        searchTruncated: searchTruncated,
        message: '路线折线点数不足'
      }
    }
    // 2.5 至少两个不同顶点 + 最小正长度：否则 [P, P] 这类零长度折线
    // 在非空摄像头索引下也能混过"无命中"检查被误判为 PASSED
    let distinct: boolean = false
    let totalM: number = 0
    for (let i = 1; i < polyline.length; i++) {
      const a: mapCommon.LatLng = polyline[i - 1]
      const b: mapCommon.LatLng = polyline[i]
      const dLat: number = (b.latitude - a.latitude) * DEG_TO_RAD
      const dLng: number = (b.longitude - a.longitude) * DEG_TO_RAD
        * Math.cos((a.latitude + b.latitude) * 0.5 * DEG_TO_RAD)
      const segM: number = Math.sqrt(dLat * dLat + dLng * dLng) * EARTH_RADIUS_M
      totalM += segM
      if (segM > 0) {
        distinct = true
      }
    }
    if (!distinct || totalM < MIN_ROUTE_LENGTH_M) {
      return {
        passed: false,
        status: RouteValidationStatus.INVALID_ROUTE,
        hitCount: 0,
        hitCameraIds: [],
        invalidCoordinateCount: 0,
        searchTruncated: searchTruncated,
        message: '路线为零长度折线，不构成有效路线'
      }
    }
    // 3. 摄像头数据充足：空索引无法验证风险
    if (this.index.isEmpty()) {
      return {
        passed: false,
        status: RouteValidationStatus.INSUFFICIENT_DATA,
        hitCount: 0,
        hitCameraIds: [],
        invalidCoordinateCount: 0,
        searchTruncated: searchTruncated,
        message: '摄像头数据不足，无法可靠验证'
      }
    }
    // 4. 剩余风险：复用统一评估
    const ev: RouteEvaluation = this.evaluator.evaluate(polyline, roads)
    if (ev.hitCount === 0) {
      return {
        passed: true,
        status: RouteValidationStatus.PASSED,
        hitCount: 0,
        hitCameraIds: [],
        invalidCoordinateCount: 0,
        searchTruncated: searchTruncated,
        message: '通过避让验证'
      }
    }
    return {
      passed: false,
      status: RouteValidationStatus.HAS_REMAINING_RISK,
      hitCount: ev.hitCount,
      hitCameraIds: ev.hitIds,
      invalidCoordinateCount: 0,
      searchTruncated: searchTruncated,
      message: '仍有 ' + ev.hitCount + ' 处有效摄像头风险'
    }
  }
}
