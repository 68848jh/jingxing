import { common } from '@kit.AbilityKit'
import { mapCommon } from '@kit.MapKit'
import { AvoidPlanOutcome, AvoidRound, CameraCandidate, RouteCameraSummary, RoutePlanItem,
  RouteService, routeService } from '../services/RouteService'
import { RouteModeSpec } from '../services/RoutePlanModeService'
import { yieldToUi } from '../utils/CoopYield'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('MapPage')

interface AvoidSelection {
  outcome: AvoidPlanOutcome | null
  successfulBase: RoutePlanItem | null
  triedBases: number
}

/**
 * 自动规避是否按精简预算跑（判据在 RouteService.AVOID_SPREAD_*）。
 *
 * 【优先复用已有命中】第 5 步已经为每条方案扫过一次点位，命中数组还在手上；
 * 池子没变（没有避让点）时直接拿它判簇数，不再全量重扫。
 * 池子变了（并入避让点伪候选）就必须重算——那批伪候选也参与簇数统计。
 */
function reducedBudgetFor(route: RoutePlanItem, pool: Array<CameraCandidate>,
  cached: Map<RoutePlanItem, RouteCameraSummary> | undefined): boolean {
  if (cached !== undefined) {
    const summary: RouteCameraSummary | undefined = cached.get(route)
    if (summary !== undefined) {
      return RouteService.autoBudgetReducedFromHits(summary.hits, summary.polylineLength)
    }
  }
  return RouteService.autoBudgetReduced(route, pool)
}

/** 本轮独占缓存；取消后不再尝试下一个基准，也不向页面提交结果。 */
export async function selectAvoidRoute(ctx: common.Context, origin: mapCommon.LatLng,
  destination: mapCommon.LatLng, baseOrder: Array<RoutePlanItem>, poolWithAvoid: Array<CameraCandidate>,
  spec: RouteModeSpec, viaWaypoints: Array<mapCommon.LatLng>, manualDetour: boolean,
  summaries: Map<RoutePlanItem, RouteCameraSummary> | undefined, current: () => boolean): Promise<AvoidSelection | null> {
  let outcome: AvoidPlanOutcome | null = null
  /** 真正产成交付路线的基准：学习案例必须绑定它，不能误用 baseOrder[0] */
  let successfulBase: RoutePlanItem | null = null
  // 绕远档（全避开但超常规里程预算）：常规档优先，各基准都没给出常规档才用它
  let farOutcome: AvoidPlanOutcome | null = null
  let farBase: RoutePlanItem | null = null
  let triedBases: number = 0
  // 【手动途经点 + 自动规避共用同一流程】用户长按添加的途经点作为"固定途经点"
  // 传给规避算法：每次绕行重规划都带上它们（路线必经过用户指定的点），
  // 绕行布点只在剩余的 navi 名额（5 - 用户途经点数）内生成。
  // 基准方案（第 3 步）本身已按用户途经点规划，基准干净时算法直接判成功。
  const viaCount: number = viaWaypoints.length
  // 自动档收手的判据：剩余命中又多又散（见 RouteService.AVOID_SPREAD_HITS / _CLUSTERS）。
  // 一旦成立，换基准方案再试也没意义——三条基准面对的是同一批簇，各跑一轮只是
  // 把失败时间乘三；基准排序已经把"剩余点位最少"的那条排在最前面。
  // 路线本来就干净时先用 cameraCount 挡掉，不为省时间反而多付一次全量评估。
  // 评估是同步的折线 × 点位池比对，前面先让一帧，别和 pickAvoidBases 连成一大段。
  await yieldToUi('spread-check')
  if (!current()) {
    return null
  }
  const reducedBudget: boolean = !manualDetour && baseOrder.length > 0
    && baseOrder[0].cameraCount > 0
    && reducedBudgetFor(baseOrder[0], poolWithAvoid,
      summaries)
  const baseLimit: number = reducedBudget ? 1 : baseOrder.length
  log.evt('avoid_budget', 'reduced=' + reducedBudget + ' bases=' + baseLimit + '/'
    + baseOrder.length + ' hits=' + (baseOrder.length > 0 ? baseOrder[0].cameraCount : 0))
  if (baseLimit < baseOrder.length) {
    log.i('avoid: hits spread over multiple clusters, try 1 base only')
  }
  // 步行通道预算：本次点击内的所有基准方案共用一份，新的规划请求会新建。
  // 原来这是 RouteService 里的模块级变量，两个规划并发时会互相清预算。
  const round = new AvoidRound()
  round.summaries = summaries
  for (let b = 0; b < baseLimit; b++) {
    // 把"除当前基准之外的其它方案"一并传入，供末段束搜索当种子：
    // navi 返回的备选是路网上真实不同的路线，比在同一条路上换偏移角度更容易跨走廊。
    const otherBases: Array<RoutePlanItem> = []
    for (let o = 0; o < baseOrder.length; o++) {
      if (o !== b) {
        otherBases.push(baseOrder[o])
      }
    }
    const attempt: AvoidPlanOutcome = await routeService.planCameraAvoidingRoute(
      ctx, origin, destination, baseOrder[b], poolWithAvoid, spec.value,
      viaCount > 0 ? viaWaypoints : undefined, otherBases, manualDetour, reducedBudget,
      round)
    if (!current()) {
      return null
    }
    triedBases++
    if (attempt.success && attempt.route !== null && attempt.farDetour === true) {
      // 绕远档不算常规档：留作兜底，继续试下一条基准，优先拿预算内的干净路线
      if (farOutcome === null) {
        farOutcome = attempt
        farBase = baseOrder[b]
      }
      log.i('avoid attempt ' + b + ' [' + spec.value + '] far detour only, try next base')
      await yieldToUi('next-base')
      if (!current()) {
        return null
      }
      continue
    }
    if (attempt.success && attempt.route !== null) {
      outcome = attempt
      successfulBase = baseOrder[b]
      break
    }
    // 记下本轮结果（outcome 始终是最后一次尝试）；失败簇留到循环外统一取，
    // 不在这里逐轮写入——否则多基准方案尝试时，红圈可能来自上一条基准方案的折线。
    outcome = attempt
    log.i('avoid attempt ' + b + ' [' + spec.value + '] failed, remaining='
      + attempt.routeActiveCount + ', clear=' + Math.round(
      isFinite(attempt.minClearM) ? Math.min(attempt.minClearM, 99999) : 99999)
      + 'm, try next base if any')
    // 每条基准方案尝试完让出一帧：规避评估内部是同步几何计算，
    // 多基准串行时主线程会连续占用，转圈图标停住。
    await yieldToUi('next-base')
    if (!current()) {
      return null
    }
  }
  // 没有常规档、但某条基准给出了绕远档：交付绕远档
  if (farOutcome !== null && (outcome === null || !outcome.success
    || outcome.route === null)) {
    outcome = farOutcome
    successfulBase = farBase
  }
  log.evt('avoid_reuse', 'fills=' + round.fillReuse + ' eval=' + (round.evaluator?.cacheHits() ?? 0))
  return { outcome: outcome, successfulBase: successfulBase, triedBases: triedBases }
}
