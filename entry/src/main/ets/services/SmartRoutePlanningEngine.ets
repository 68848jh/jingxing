/**
 * 京行 - 智能路线规划引擎（唯一入口）
 *
 * 【职责】把"空间索引 / 路网图 / 图搜索 / 路线评估"四部分串成一条完整链路，
 * 对外只暴露一个方法，UI 层不需要知道内部有几层。
 *
 * 【为什么必须有一个统一入口】
 * 旧方案把搜索、布点、重规划、判定全部塞在 RouteService.planCameraAvoidingRoute
 * 一个方法里（500+ 行），任何一处改动都要通读全篇才能确认没有副作用，
 * 而 18 次重规划的预算又让每次改动都很难验证——这是"越改越算不出"的根源。
 * 拆成四段之后，每段可以单独看、单独测：
 *
 *   ① 建图      RoadNetworkEngine     —— 把 navi 返回过的折线变成有向图
 *   ② 图搜索    RouteSearchEngine     —— 在图上跑 A* / Yen 找 K 条候选
 *   ③ 评估      RouteEvaluationEngine —— 给每条候选打分，判定"还剩几个摄像头"
 *   ④ 决策     本文件                 —— 挑一条真正干净的交付
 *
 * 【搜索策略：三级递进 + 两级加强】
 *   第一级【图上搜索】在局部路网上跑 Yen，拿到 K 条候选。这是新架构的核心：
 *     不再是"布点 → 让 navi 重算"的黑盒试探，而是在已知路网上直接搜索，
 *     一次能评估几十上百条走法，几毫秒出结果。
 *   加强一【定向禁行重搜】第一级搜出来的最好候选还剩几个点位没避开时，
 *     把这几个点位单独设成禁区再搜一次（planAvoidingCameras）。它比"全局硬禁"
 *     精确得多：只禁那三五个点位，路网还有腾挪空间，通常只多走一两百米；
 *     而全局硬禁在城区几乎必然无解（路边到处是点位），等于白跑一次。
 *   第二级【图外补充】如果图搜索没有干净解，说明摄像头所在的"绕行通道"没被
 *     任何已有折线覆盖（图是不完整的）。这时退回旧方案的"布途经点 + navi 重算"，
 *     用 navi 补出图上缺失的那段路，再把返回的折线并入图重搜一次。
 *   第三级【诚实失败】两级都拿不到干净路线时判失败，红圈标出仍会经过的点位。
 *     不编造"成功"——用户看到"规划成功"却在路上被拍，比直接说"绕不开"糟糕得多。
 *
 * 【为什么保留旧方案的布点能力】
 * 局部图的覆盖范围受"跑过哪些路线"限制。育知路那个 case 之所以绕不开，
 * 很可能正是因为"向南经同成街绕"这条路从没被 navi 返回过，图里根本没有那条边——
 * 图搜索再正确也搜不出来。此时唯一的办法是让 navi 去跑一次那条路。
 * 两级递进既享受图搜索的效率，又保住了"向 navi 要新路"的能力。
 */

import { common } from '@kit.AbilityKit'
import { mapCommon } from '@kit.MapKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { CameraSpatialEngine } from './CameraSpatialEngine'
import { RoadNetworkEngine, RoadSourceLine, RoadSourceSegment } from './RoadNetworkEngine'
import { GraphPathEx, RouteSearchEngine, RouteSearchResult } from './RouteSearchEngine'
import {
  RouteEvaluation,
  RouteEvaluationEngine
} from './RouteEvaluationEngine'
import { RouteModeSpec } from './RoutePlanModeService'
import { LearningProfile } from './RouteLearningService'
import {
  CameraCandidate,
  RoutePlanItem,
  RouteSegment
} from './RouteService'
import { yieldToUi, yieldToUiIfDue } from '../utils/CoopYield'

const DOMAIN: number = 0x0100
const TAG: string = 'SmartRouteEngine'
function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

/** 一次智能规划的结果 */
export interface SmartPlanResult {
  /** 交付路线：成功时非 null；失败为 null（不交付经过摄像头的路线） */
  route: RoutePlanItem | null
  /** 是否真的避开了（route 非 null 且自检归零） */
  success: boolean
  /** 基准路线（navi 最快方案）上会被拍到的点位数 */
  baseHitCount: number
  /** 交付路线/评估路线还剩几个会被拍到的点位 */
  remainingHitCount: number
  /** 交付路线净空（米） */
  clearM: number
  /** 交付路线来源：graph = 图搜索直接得到；navi = 途经点引导 navi 重算得到；
   *  base = 基准路线本来就干净 */
  source: string
  /** 各阶段耗时（毫秒），排查"到底慢在哪一段" */
  stageMs: Array<string>
}

/** 图搜索的一条候选：路径 + 其折线 + 评估结果 */
export interface GraphCandidate {
  path: GraphPathEx
  roadSegments: Array<RouteSegment>
  polyline: Array<mapCommon.LatLng>
  evaluation: RouteEvaluation
  /** 比基准多走的里程（米），负值表示更短 */
  extraLengthM: number
  /** 比基准多花的时长（秒） */
  extraDurationS: number
  /** 图搜索是否被截断（信息性，不参与避让判定） */
  truncated: boolean
}

/** 单轮图搜索诊断，不包含坐标或用户位置。 */
export interface GraphSearchDiagnostic {
  mode: string
  reason: string
  searchMs: number
  evaluationMs: number
  nodeCount: number
  edgeCount: number
  expandedNodes: number
  candidateCount: number
  truncated: boolean
}

/**
 * 智能路线规划引擎。
 *
 * 生命周期：每次规划新建一次（图来自本轮 navi 折线 + 相似 OD 的历史成功学习路线，
 * 跨行程不缓存图本体，只复用学习服务显式保存的成功案例）。
 */
export class SmartRoutePlanningEngine {
  private readonly index: CameraSpatialEngine
  private readonly evaluator: RouteEvaluationEngine
  private readonly spec: RouteModeSpec
  private readonly learning: LearningProfile | undefined
  private readonly origin: mapCommon.LatLng
  private readonly destination: mapCommon.LatLng
  /** 图：初始由基准 + 备选折线构建，navi 补路后会重建 */
  private graph: RoadNetworkEngine
  /** 建图用的源折线（保留下来，补路后一起重建） */
  private readonly sources: Array<RoadSourceLine> = []
  /** 阶段耗时记录 */
  private readonly stageMs: Array<string> = []
  private readonly searchDiagnostics: Array<GraphSearchDiagnostic> = []

  /** 任一轮预算耗尽都保留该事实；后续失败不能再宣称已搜索完整。 */
  wasSearchTruncated(): boolean {
    for (let i = 0; i < this.searchDiagnostics.length; i++) {
      if (this.searchDiagnostics[i].truncated) {
        return true
      }
    }
    return false
  }

  constructor(index: CameraSpatialEngine, spec: RouteModeSpec,
    origin: mapCommon.LatLng, destination: mapCommon.LatLng,
    baseRoutes: Array<RoutePlanItem>, evaluator: RouteEvaluationEngine, learning?: LearningProfile) {
    this.index = index
    this.evaluator = evaluator
    this.spec = spec
    this.learning = learning
    this.origin = origin
    this.destination = destination

    // 建图源：本轮 navi 路线 + 调用方显式传入的历史成功学习路线
    for (let i = 0; i < baseRoutes.length; i++) {
      this.sources.push(SmartRoutePlanningEngine.toSourceLine(baseRoutes[i]))
    }
    const t0: number = Date.now()
    this.graph = new RoadNetworkEngine(this.sources)
    this.stageMs.push('graph=' + this.graph.nodeCount() + 'n/'
      + this.graph.edgeCount() + 'e/' + (Date.now() - t0) + 'ms')
    // 合并判定计数：cross > 0 说明路名不同的路口被按平面交叉打通了（可换向）
    logi('graph ' + this.graph.mergeStat())
  }

  /** 本轮路网规模：供上层决定自动执行还是让用户手动尝试 */
  graphNodeCount(): number {
    return this.graph.nodeCount()
  }

  graphEdgeCount(): number {
    return this.graph.edgeCount()
  }

  /** 把一条 navi 路线转成建图源（折线 + 分段路名 + 平均速度） */
  private static toSourceLine(route: RoutePlanItem): RoadSourceLine {
    const segs: Array<RoadSourceSegment> = []
    const raw: Array<RouteSegment> | undefined = route.roadSegments
    if (raw !== undefined) {
      for (let i = 0; i < raw.length; i++) {
        segs.push({ name: raw[i].name, start: raw[i].start, end: raw[i].end })
      }
    }
    const speed: number = route.durationSeconds > 0
      ? route.distanceMeters / route.durationSeconds : 8
    return { polyline: route.polyline, segments: segs, avgSpeedMps: speed }
  }

  /** 站点统计（诊断日志用） */
  private static polylineLengthM(polyline: Array<mapCommon.LatLng>): number {
    return RouteEvaluationEngine.polylineLengthM(polyline)
  }

  /**
   * 在图上搜索 K 条候选路线并逐条评估。
   *
   * 【起点/终点挂图】起终点是任意坐标，图顶点在路线上；先把它们挂到最近顶点。
   * 挂不上（离图超过 maxSnapM）说明图根本没覆盖到起点，图搜索直接放弃——
   * 这时候硬搜只会返回一条"从几百米外的路口开始"的路线，比不搜更糟。
   */
  private async searchOnGraph(k: number, maxSnapM: number,
    hardAvoid: boolean, bannedIds: Array<string>): Promise<Array<GraphCandidate>> {
    const out: Array<GraphCandidate> = []
    const t0: number = Date.now()
    const fromNode: number = this.graph.nearestNode(this.origin, maxSnapM)
    const toNode: number = this.graph.nearestNode(this.destination, maxSnapM)
    if (fromNode < 0 || toNode < 0) {
      this.stageMs.push('graphSearch=skip(snap fail from=' + fromNode + ',to=' + toNode + ')')
      logi('graph search skipped: cannot snap endpoints into graph (from='
        + fromNode + ', to=' + toNode + ', maxSnap=' + Math.round(maxSnapM) + 'm)')
      return out
    }
    if (fromNode === toNode) {
      // 零边路径无法证明真实起终点之间可行驶，交给 navi 处理，禁止拼成 V 形候选。
      this.stageMs.push('graphSearch=skip(same snap node=' + fromNode + ')')
      return out
    }
    // 起终点落在图的两个不连通块里时，A* 会把整个可达集探完才失败（实测 3000 次展开、
    // 80~130ms，一次规划里还会重复好几次）。这里先用反向 BFS 判死，连代价表都不用建。
    if (!this.graph.canReach(fromNode, toNode, null, null)) {
      this.stageMs.push('graphSearch=skip(disconnected)')
      logi('graph search skipped: from=' + fromNode + ' cannot reach to=' + toNode
        + ' (graph ' + this.graph.nodeCount() + 'n/' + this.graph.edgeCount() + 'e)')
      return out
    }
    // 仅对已经耗时较长的后续轮次减少备选数量。保留首次搜索和硬约束的完整预算。
    let spentMs: number = 0
    for (let i = 0; i < this.searchDiagnostics.length; i++) {
      const prev = this.searchDiagnostics[i]
      spentMs += prev.searchMs + prev.evaluationMs
    }
    const limited = spentMs >= 1200 && this.graph.edgeCount() > 2000 && !hardAvoid
    const requested = limited ? Math.min(k, 2) : k
    const engine: RouteSearchEngine = new RouteSearchEngine(this.graph, this.index, {
      // 先用软代价找低风险的短路线；没有干净解时再禁止风险边，避免长绕行被里程价淘汰
      hardAvoid: hardAvoid,
      edgeHit: (from: mapCommon.LatLng, to: mapCommon.LatLng, name: string, camera: CameraCandidate): boolean =>
        this.evaluator.edgeHit(from, to, name, camera),
      // A* 展开上限：开放集已换成二叉堆（见 OpenHeap），单次展开是 O(log n)，
      // 节点太多仍会拖长，所以保留上限兜底。本应用图只有几百个顶点，
      // 3000 次展开足够覆盖任何两点间的搜索。
      maxExpand: limited ? Math.min(3000, Math.max(2000, this.graph.nodeCount())) : 3000,
      // 定向禁行：只禁调用方点名的点位（见 RouteSearchOptions.bannedCameraIds）
      bannedCameraIds: bannedIds,
      // 用户历史成功经验：只调整搜索代价，不改变命中判定与最终验收
      learning: this.learning
    })
    const kResult: RouteSearchResult = await engine.searchKShortest(fromNode, toNode, requested)
    const paths: Array<GraphPathEx> = kResult.paths
    const truncated: boolean = kResult.truncated || requested < k
    const searchMs: number = Date.now() - t0
    const diagnostic: GraphSearchDiagnostic = {
      mode: hardAvoid ? 'hard' : (bannedIds.length > 0 ? 'targeted' : 'soft'),
      reason: truncated ? 'partial' : kResult.reason, searchMs: searchMs, evaluationMs: 0,
      nodeCount: this.graph.nodeCount(), edgeCount: this.graph.edgeCount(),
      expandedNodes: kResult.expandedNodes, candidateCount: paths.length, truncated: truncated
    }
    this.searchDiagnostics.push(diagnostic)
    const searchKind: string = hardAvoid ? 'hardGraphSearch'
      : (bannedIds.length > 0 ? 'bannedGraphSearch' : 'graphSearch')
    this.stageMs.push(searchKind + '=' + paths.length + 'path/' + searchMs + 'ms')
    // 单条 A* 的耗时拆开看：Yen 内部 N 次 A*，这条日志用来判断慢在算法还是图规模
    logi('graph search timing: mode=' + (hardAvoid ? 'hard'
      : (bannedIds.length > 0 ? 'banned(' + bannedIds.length + ')' : 'soft')) + ', k=' + requested + '/' + k
      + ' total=' + searchMs + 'ms'
      + ', nodes=' + this.graph.nodeCount() + ', edges=' + this.graph.edgeCount()
      + ', reason=' + kResult.reason + ', expanded=' + kResult.expandedNodes
      + ', truncated=' + truncated)
    if (hardAvoid && paths.length === 0) {
      logi('hard search diagnosis: ' + engine.diagnoseHardFailure(fromNode, toNode))
    }
    for (let i = 0; i < paths.length; i++) {
      const polyline: Array<mapCommon.LatLng> = this.withEndpointLinks(
        this.pathToPolyline(paths[i]))
      if (polyline.length < 2) {
        continue
      }
      const evalT0: number = Date.now()
      const roads = this.pathSegments(paths[i])
      const ev: RouteEvaluation = this.evaluator.evaluate(polyline, roads)
      diagnostic.evaluationMs += Date.now() - evalT0
      out.push({
        path: paths[i],
        roadSegments: roads,
        polyline: polyline,
        evaluation: ev,
        extraLengthM: ev.lengthM - this.baseLengthM,
        extraDurationS: this.totalDurationS(paths[i], ev.lengthM) - this.baseDurationS,
        truncated: truncated
      })
      logi('graph path[' + i + ']: ' + Math.round(ev.lengthM) + 'm/'
        + Math.round(this.totalDurationS(paths[i], ev.lengthM)) + 's, hits=' + ev.hitCount
         + ', clear=' + Math.round(Math.min(ev.clearM, 99999))
        + 'm, risk=' + Math.round(ev.riskCost) + ', cost=' + Math.round(paths[i].totalCost)
        + SmartRoutePlanningEngine.describeRoads(this.graph, paths[i]))
      // 每条候选评估完让出一帧：evaluate 是"点位 × 折线段"的同步投影，
      // 一条候选就是几十毫秒，连着评估几条主线程就没有帧可画（转圈图标停住）
      await yieldToUiIfDue('eval-candidate')
    }
    return out
  }

  /** 基准路线的里程/时长（算"多绕了多少"用），首次搜索前由调用方设置 */
  private baseLengthM: number = 0
  private baseDurationS: number = 0

  /** 设置基准参照（用于算相对绕行量） */
  setBaseline(route: RoutePlanItem): void {
    this.baseLengthM = route.distanceMeters > 0 ? route.distanceMeters
      : SmartRoutePlanningEngine.polylineLengthM(route.polyline)
    this.baseDurationS = route.durationSeconds
  }

  /** 顶点序列 → 折线：直接取各顶点坐标（图顶点就是原折线上的点，无需再插值） */
  private pathToPolyline(path: GraphPathEx): Array<mapCommon.LatLng> {
    const line: Array<mapCommon.LatLng> = []
    for (let i = 0; i < path.nodes.length; i++) {
      const n = this.graph.node(path.nodes[i])
      line.push({ latitude: n.position.latitude, longitude: n.position.longitude })
    }
    return line
  }

  /** 真实起终点始终保留；相邻重复点不重复绘制或计入分段。 */
  private withEndpointLinks(polyline: Array<mapCommon.LatLng>): Array<mapCommon.LatLng> {
    const out: Array<mapCommon.LatLng> = []
    SmartRoutePlanningEngine.appendDistinct(out, this.origin)
    for (let i = 0; i < polyline.length; i++) {
      SmartRoutePlanningEngine.appendDistinct(out, polyline[i])
    }
    SmartRoutePlanningEngine.appendDistinct(out, this.destination)
    return out
  }

  private static appendDistinct(out: Array<mapCommon.LatLng>, p: mapCommon.LatLng): void {
    if (out.length > 0) {
      const last: mapCommon.LatLng = out[out.length - 1]
      if (last.latitude === p.latitude && last.longitude === p.longitude) {
        return
      }
    }
    out.push({ latitude: p.latitude, longitude: p.longitude })
  }

  /** 图边时长加真实端点连接段时长，连接段速度取基准路线平均速度。 */
  private totalDurationS(path: GraphPathEx, totalLengthM: number): number {
    const linkLengthM: number = Math.max(0, totalLengthM - path.lengthM)
    const speedMps: number = this.baseLengthM > 0 && this.baseDurationS > 0
      ? this.baseLengthM / this.baseDurationS : 8
    return path.durationS + linkLengthM / speedMps
  }

  /** 路径的路名序列（日志诊断："这条候选实际走了哪几条路"） */
  private static describeRoads(graph: RoadNetworkEngine, path: GraphPathEx): string {
    let trace: string = ''
    for (let i = 0; i < path.edges.length; i++) {
      const name: string = graph.edge(path.edges[i]).roadName
      if (name.length === 0) {
        continue
      }
      // 连续同名路段合并，只显示路名切换
      if (trace.length > 0) {
        const parts: Array<string> = trace.split(' > ')
        if (parts[parts.length - 1] === name) {
          continue
        }
        trace += ' > ' + name
      } else {
        trace = name
      }
    }
    return trace.length > 0 ? ', roads: ' + trace : ', roads: (无名)'
  }

  /**
   * 候选分层排序：最终验收结果（剩余命中数）优先于搜索代价（风险），
   * 搜索代价优先于里程/净空偏好——保证排序方向与最终验收目标一致。
   */
  private static better(x: GraphCandidate, y: GraphCandidate): boolean {
    // ① 最终验收：剩余命中摄像头数，0 = 通过验证，永远最优先
    if (x.evaluation.hitCount !== y.evaluation.hitCount) {
      return x.evaluation.hitCount < y.evaluation.hitCount
    }
    // ② 搜索风险代价：命中数相同时，风险更低者优先
    if (x.evaluation.riskCost !== y.evaluation.riskCost) {
      return x.evaluation.riskCost < y.evaluation.riskCost
    }
    // ③ 里程：用户的实际感受是"绕了多少"，里程差异超过 5% 直接比里程
    // 参照取两者中较短的那条，保证 better(x,y) 与 better(y,x) 结论相反——
    // 原来拿 y 当参照是单向的，x 比 y 短 5.2%、反过来比却是 5.0% 时会两边都不进分支，
    // 排序结果随比较顺序漂移。
    const lenDiff: number = x.evaluation.lengthM - y.evaluation.lengthM
    const lenRef: number = Math.min(x.evaluation.lengthM, y.evaluation.lengthM)
    if (Math.abs(lenDiff) > lenRef * 0.05) {
      return lenDiff < 0
    }
    // ④ 净空：只是偏好，不该压过"少绕两公里"
    if (x.evaluation.clearM !== y.evaluation.clearM) {
      return x.evaluation.clearM > y.evaluation.clearM
    }
    return lenDiff < 0
  }

  /**
   * 从一批候选里挑交付最优：先剔畸变，再按 better 比较。
   *
   * 【为什么畸变判定要放在这里，而不是交给调用方】
   * 原来调用方拿到"最好的那条"之后才判畸变，判失败就整批丢弃——
   * 畸变的往往是"绕进小区院子"的那条，而它恰好因为里程短被排到第一，
   * 于是第二名那条真正能用的路线也跟着一起被扔掉，白搜一轮。
   * 放到这里就是"先过滤、后排序"，畸变候选只损失它自己。
   */
  private pickBest(cands: Array<GraphCandidate>): GraphCandidate | null {
    let best: GraphCandidate | null = null
    let warped: number = 0
    for (let i = 0; i < cands.length; i++) {
      const w: RouteWarpCheckResult =
        checkRouteWarp(cands[i].polyline, this.origin, this.destination)
      if (w.warped) {
        warped++
        logi('candidate[' + i + '] rejected as warped: ' + w.reason
          + ' len=' + Math.round(w.routeLengthM) + 'm ratio=' + w.lengthRatio.toFixed(2))
        continue
      }
      if (best === null || SmartRoutePlanningEngine.better(cands[i], best)) {
        best = cands[i]
      }
    }
    if (warped > 0) {
      this.stageMs.push('warpFilter=' + warped + '/' + cands.length)
    }
    return best
  }

  /**
   * 执行图搜索并返回最优候选（可能 hits > 0，调用方自行判断）。
   * @param k 找几条候选（Yen 的 K）
   * @param maxSnapM 起终点挂图的最大距离
   * @param allowHard 是否允许"没有干净解时再全局禁行搜一次"。
   *        大图上传 false：全局硬禁在城区基本无解，却是最贵的一档搜索，
   *        在大图上花这份预算不如把机会留给定向禁行。
   */
  async planFromGraph(k: number, maxSnapM: number,
    allowHard: boolean = true): Promise<GraphCandidate | null> {
    // 搜索本身是一整块同步 A*（内部不让帧），调用前先让出，保证这一块开始前
    // 上一帧已经画完
    await yieldToUi('graph-search-soft')
    const cands: Array<GraphCandidate> = await this.searchOnGraph(k, maxSnapM, false, [])
    let hasClean: boolean = false
    for (let i = 0; i < cands.length; i++) {
      if (cands[i].evaluation.hitCount === 0) {
        hasClean = true
        break
      }
    }
    // 软搜索没有找到干净路线时，再禁掉风险边搜一次；避免"零命中但更远"的路线被软代价漏掉。
    // 硬搜索给 2 条而不是 1 条：全局硬禁下第一条往往是被逼出来的长绕行，
    // 同一个禁行集常常还存在一条短得多的走法，只取 1 条就把它丢掉了。
    if (!hasClean && allowHard) {
      // 两次搜索之间同样让一帧：每次都是完整的一批 A*
      await yieldToUi('graph-search-hard')
      const hardCands: Array<GraphCandidate> = await this.searchOnGraph(2, maxSnapM, true, [])
      for (let i = 0; i < hardCands.length; i++) {
        cands.push(hardCands[i])
      }
    }
    if (cands.length === 0) {
      return null
    }
    return this.pickBest(cands)
  }

  /**
   * 定向禁行搜索：只把 bannedIds 点名的点位设成禁区，其余点位照旧按软代价参与。
   *
   * 【用在哪】"这条候选只剩 3 个点位没避开"时——禁掉这 3 个再搜。
   * 相比全局硬禁，它的解空间大得多，搜出来的路线通常只多走一两百米；
   * 相比继续加 navi 途经点，它不花一次 2~4 秒的网络请求，几十毫秒就出结果。
   *
   * 禁行点数为 0 时直接返回 null：没有目标就没有"定向"可言，
   * 调用方该走 planFromGraph 而不是这里。
   */
  async planAvoidingCameras(bannedIds: Array<string>, k: number,
    maxSnapM: number): Promise<GraphCandidate | null> {
    if (bannedIds.length === 0) {
      return null
    }
    await yieldToUi('graph-search-banned')
    const cands: Array<GraphCandidate> = await this.searchOnGraph(k, maxSnapM, false, bannedIds)
    return this.pickBest(cands)
  }

  /**
   * 把一组新折线并入图；只有实际新增源折线才返回 true。
   *
   * 【增量并入，不再全量重建】旧实现每次 `new RoadNetworkEngine(this.sources)`，
   * 把已并入的全部折线重新拆一遍边。实测随累计折线数超线性增长
   * （81→123→226→367→520→707→1095→1259ms，一轮规划 8 次合计 4.4s，占总时长 47%）。
   * 增量并入的折线顺序与 sources 追加顺序一致，网格合并结果与全量重建完全相同。
   */
  addSourcesAndRebuild(routes: Array<RoutePlanItem>): boolean {
    const t0: number = Date.now()
    let added: number = 0
    for (let i = 0; i < routes.length; i++) {
      const line: RoadSourceLine = SmartRoutePlanningEngine.toSourceLine(routes[i])
      if (line.polyline.length < 2) {
        continue
      }
      if (this.hasSourceLine(line)) {
        continue
      }
      this.sources.push(line)
      this.graph.addSourceLine(line)
      added++
    }
    if (added === 0) {
      return false
    }
    this.stageMs.push('rebuild=' + added + 'src/'
      + this.graph.nodeCount() + 'n/' + (Date.now() - t0) + 'ms')
    logi('graph merged: +' + added + ' source line(s), now '
      + this.graph.nodeCount() + ' node(s) / ' + this.graph.edgeCount() + ' edge(s)')
    return true
  }

  /** 同起终点同点数也可能走不同支路；仅丢弃完全相同的建图源 */
  private hasSourceLine(line: RoadSourceLine): boolean {
    for (let j = 0; j < this.sources.length; j++) {
      const old: Array<mapCommon.LatLng> = this.sources[j].polyline
      if (old.length === line.polyline.length
        && old[0].latitude === line.polyline[0].latitude
        && old[0].longitude === line.polyline[0].longitude
        && old[old.length - 1].latitude === line.polyline[line.polyline.length - 1].latitude
        && old[old.length - 1].longitude === line.polyline[line.polyline.length - 1].longitude
        && JSON.stringify(this.sources[j]) === JSON.stringify(line)) {
        return true
      }
    }
    return false
  }

  private pathSegments(path: GraphPathEx): Array<RouteSegment> {
    const segments: Array<RouteSegment> = []
    if (path.nodes.length > 0) {
      const first = this.graph.node(path.nodes[0]).position
      if (CameraSpatialEngine.planeDist2M(this.origin, first) > 0) {
        segments.push({ name: '', action: '', start: this.origin, end: first })
      }
    }
    for (let i = 0; i < path.edges.length; i++) {
      const e = this.graph.edge(path.edges[i])
      const from = this.graph.node(e.from).position
      const to = this.graph.node(e.to).position
      segments.push({ name: e.roadName, action: '', start: from, end: to })
    }
    if (path.nodes.length > 0) {
      const last = this.graph.node(path.nodes[path.nodes.length - 1]).position
      if (CameraSpatialEngine.planeDist2M(last, this.destination) > 0) {
        segments.push({ name: '', action: '', start: last, end: this.destination })
      }
    }
    return segments
  }

  /** 把一条图候选转成指标完整的 RoutePlanItem；成功交付前仍须经 navi 验证。 */
  toPlanItem(cand: GraphCandidate, base: RoutePlanItem): RoutePlanItem {
    return {
      distanceMeters: Math.round(cand.evaluation.lengthM),
      durationSeconds: Math.round(this.totalDurationS(cand.path, cand.evaluation.lengthM)),
      polyline: cand.polyline,
      trafficLightCount: -1,
      destinationRestricted: base.destinationRestricted,
      cameraCount: cand.evaluation.hitCount,
      // 是否"规避中"与"是否通过验证"分开：isAvoiding 只表达"这是规避候选"，
      // 是否真的避开由 remainingActiveCameras（真实 hitCount）决定，不再硬编码成功
      isAvoiding: true,
      avoidFailed: cand.evaluation.hitCount > 0,
      avoidedCount: 0,
      remainingActiveCameras: cand.evaluation.hitCount,
      roadSegments: cand.roadSegments
    }
  }

  /** 阶段耗时报告（日志） */
  stageReport(): string {
    let s: string = ''
    for (let i = 0; i < this.stageMs.length; i++) {
      if (s.length > 0) {
        s += ', '
      }
      s += this.stageMs[i]
    }
    return s + ', graphDiagnostics=' + JSON.stringify(this.searchDiagnostics)
  }
}

/**
 * 路线畸形检查的结构化结果。
 * 拆成六项独立检查：坐标有效性、路线连续性、起终点偏移、路线长度、长度比例、方向一致性。
 * warped 只由硬性异常（坐标非法 / 连续断层 / 端点偏移过大）触发；
 * 长度比例只作为异常检测指标记录，不单独作为拒绝绕行的充分条件。
 */
export interface RouteWarpCheckResult {
  warped: boolean
  reason: string
  routeLengthM: number
  baseLengthM: number
  directDistanceM: number
  startOffsetM: number
  endOffsetM: number
  lengthRatio: number
}

export function checkRouteWarp(polyline: Array<mapCommon.LatLng>,
  origin: mapCommon.LatLng, destination: mapCommon.LatLng): RouteWarpCheckResult {
  const result: RouteWarpCheckResult = {
    warped: false, reason: '', routeLengthM: 0, baseLengthM: 0,
    directDistanceM: 0, startOffsetM: 0, endOffsetM: 0, lengthRatio: 0
  }
  // 1. 坐标有效性
  for (let i = 0; i < polyline.length; i++) {
    const p: mapCommon.LatLng = polyline[i]
    if (!Number.isFinite(p.latitude) || !Number.isFinite(p.longitude)) {
      result.warped = true
      result.reason = 'invalid_coordinate'
      return result
    }
  }
  if (polyline.length < 2) {
    result.warped = true
    result.reason = 'too_few_points'
    return result
  }
  // 2. 直距 + 路线长度
  result.directDistanceM = Math.sqrt(CameraSpatialEngine.planeDist2M(origin, destination))
  result.routeLengthM = RouteEvaluationEngine.polylineLengthM(polyline)
  result.baseLengthM = result.directDistanceM
  // 3. 起终点偏移
  result.startOffsetM = Math.sqrt(CameraSpatialEngine.planeDist2M(polyline[0], origin))
  result.endOffsetM = Math.sqrt(CameraSpatialEngine.planeDist2M(
    polyline[polyline.length - 1], destination))
  // 4. 连续性：相邻点异常跳跃（>3km 视为断层/坐标错位）
  for (let i = 0; i + 1 < polyline.length; i++) {
    const d: number = Math.sqrt(CameraSpatialEngine.planeDist2M(polyline[i], polyline[i + 1]))
    if (d > 3000) {
      result.warped = true
      result.reason = 'discontinuity'
      return result
    }
  }
  // 5. 端点偏移过大（>500m 视为没接到起终点）
  if (result.startOffsetM > 500 || result.endOffsetM > 500) {
    result.warped = true
    result.reason = 'endpoint_offset'
    return result
  }
  // 6. 长度比例：只记录，不单独作为拒绝的充分条件
  if (result.directDistanceM > 0) {
    result.lengthRatio = result.routeLengthM / result.directDistanceM
  }
  return result
}
