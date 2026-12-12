/**
 * 京行 - 用户规避经验学习
 *
 * 只学习"用户加了手动途经点，并且最终交付了全程干净路线"的案例。
 * 这类案例是用户亲自验证过的可行域：默认 navi 不会主动给出它，但它对后续规划有复用价值。
 *
 * 学习结果分三层进入现有算法：
 *   1. 相似起终点的历史成功折线 -> 作为额外汇图源注入局部路网，补上 navi 本轮没返回的通道；
 *   2. 成功路线反复使用的路名 -> 搜索时代价略降；被绕开的原路 -> 搜索时代价略升；
 *   3. 用户成功避开的点位周围 -> 形成轻量软风险区，给 A* 额外的绕行梯度。
 *
 * 学习不改变 CameraDirectionEngine 的命中判定，也不直接宣告路线成功。
 * 所有由学习参与生成的候选仍走 RouteEvaluationEngine / RouteValidationEngine 验收。
 *
 * 数据权威源是服务端匿名公共经验库，本机 Preferences 只作离线缓存；
 * 上传与相似 OD 下载均在后台静默完成，不绑定华为账号、不改变前端交互。
 */

import { common } from '@kit.AbilityKit'
import { mapCommon } from '@kit.MapKit'
import { preferences } from '@kit.ArkData'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { remoteConfigService } from './RemoteConfigService'
import { FixedConfig } from '../config/FixedConfig'
import { diagEvent } from '../utils/DiagnosticLog'

const DOMAIN: number = 0x0100
const TAG: string = 'RouteLearning'
const STORE_NAME: string = 'jingxing_route_learning'
const KEY_ITEMS: string = 'items'
const KEY_CONTRIBUTOR: string = 'contributor'
const MAX_ITEMS: number = 40
const MAX_ROUTE_POINTS: number = 180
const MAX_SEGMENTS: number = 80
const MAX_SIMILAR_ROUTES: number = 2
const SIMILAR_OD_M: number = 1800
/** 「确认路段」截取窗口：途经点前后各多少米（弧长） */
const PATCH_HALF_M: number = 500
/** 途经点到本次 OD 连线的最大垂距（米）：超过则与本次行程无关 */
const PATCH_CORRIDOR_M: number = 2500
/** 途经点距折线最近顶点的上限（米）；折线抽稀后顶点间距约 100~200m */
const PATCH_VIA_SNAP_M: number = 250
/** 一次规划最多并入的确认路段数，防止建图顶点超限触发降预算 */
const MAX_PATCHES: number = 3
const KNOWLEDGE_HALF_LIFE_DAYS: number = 45
const MAX_PROFILE_AREAS: number = 80

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

export interface LearningSegmentData {
  name: string
  start: mapCommon.LatLng
  end: mapCommon.LatLng
}

/** 页面层显式组装的学习入参；不让 ArkTS 对 RoutePlanItem 做结构化类型兼容。 */
export interface LearningSuccessInput {
  /** manual_via = 用户手动途经点；walk_corridor = 自动步行通道兜底 */
  source: string
  baseCameraCount: number
  baseRoads: Array<string>
  remainingActiveCameras: number
  distanceMeters: number
  durationSeconds: number
  polyline: Array<mapCommon.LatLng>
  segments: Array<LearningSegmentData>
  roads: Array<string>
  via: Array<mapCommon.LatLng>
  avoided: Array<mapCommon.LatLng>
}

/** 一条可重新并入路网的历史成功路线 */
export interface LearnedRoute {
  origin: mapCommon.LatLng
  destination: mapCommon.LatLng
  distanceMeters: number
  durationSeconds: number
  polyline: Array<mapCommon.LatLng>
  segments: Array<LearningSegmentData>
  via: Array<mapCommon.LatLng>
  plannedAt: number
}

/** 用户成功避开的区域形成的软约束；weight 越大，搜索越倾向绕开 */
export interface LearnedRiskArea {
  center: mapCommon.LatLng
  radiusM: number
  weight: number
}

/** 传给图搜索器的学习画像 */
export interface LearningProfile {
  /** 路名 -> 里程/时间代价倍率；<1 表示偏好，>1 表示曾被绕开 */
  roadFactors: Map<string, number>
  riskAreas: Array<LearnedRiskArea>
}

interface LearningCase {
  key: string
  source: string
  /** 服务端聚合的独立安装实例验证数；本机新案例为 1 */
  support: number
  origin: mapCommon.LatLng
  destination: mapCommon.LatLng
  distanceMeters: number
  durationSeconds: number
  polyline: Array<mapCommon.LatLng>
  segments: Array<LearningSegmentData>
  via: Array<mapCommon.LatLng>
  avoided: Array<mapCommon.LatLng>
  roads: Array<string>
  baseRoads: Array<string>
  plannedAt: number
}

interface RemoteLearningItem {
  item: LearningCase
  support: number
}

interface RemoteQueryResponse {
  ok: boolean
  items: RemoteLearningItem[]
}

interface RemoteContributeResponse {
  ok: boolean
  duplicate: boolean
}

interface RemoteQueryPayload {
  origin: mapCommon.LatLng
  destination: mapCommon.LatLng
}

interface RemoteContributePayload {
  contributor: string
  item: LearningCase
}

interface RoadStat {
  prefer: number
  avoid: number
}

interface AreaStat {
  lat: number
  lon: number
  count: number
}

interface ScoredPatch {
  patch: LearnedRoute
  score: number
}

interface ScoredLearningCase {
  item: LearningCase
  score: number
}

let caseSeq: number = 0

export class RouteLearningService {
  private store: preferences.Preferences | null = null
  private items: Array<LearningCase> = []
  private ready: Promise<void> | null = null
  private queue: Promise<void> = Promise.resolve()
  private roadFactors: Map<string, number> = new Map<string, number>()
  private riskAreas: Array<LearnedRiskArea> = []
  private contributorId: string = ''
  private lastRemoteCount: number = 0
  private uploadedKeys: Set<string> = new Set<string>()

  init(context: common.Context): Promise<void> {
    if (this.ready !== null) {
      return this.ready
    }
    const task: Promise<void> = this.loadFromDisk(context)
    this.ready = task
    task.catch((): void => {
      if (this.ready === task) {
        this.ready = null
        this.store = null
      }
    })
    return task
  }

  private async loadFromDisk(context: common.Context): Promise<void> {
    try {
      this.store = await preferences.getPreferences(context, STORE_NAME)
      const raw: string = await this.store.get(KEY_ITEMS, '[]') as string
      const parsed: LearningCase[] = JSON.parse(raw) as LearningCase[]
      this.items = Array.isArray(parsed) ? this.sanitize(parsed) : []
      this.contributorId = await this.store.get(KEY_CONTRIBUTOR, '') as string
      if (this.contributorId.length < 16) {
        this.contributorId = util.generateRandomUUID()
        await this.store.put(KEY_CONTRIBUTOR, this.contributorId)
        await this.store.flush()
      }
      this.rebuildKnowledge()
      logi('loaded ' + this.items.length + ' learning case(s), roads=' + this.roadFactors.size
        + ', areas=' + this.riskAreas.length)
      diagEvent(TAG, 'learning-loaded', 'local=' + this.items.length)
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'load failed: %{public}s', JSON.stringify(err))
      this.items = []
      this.store = null
      this.rebuildKnowledge()
      throw new Error(String(err))
    }
  }

  /**
   * 规划前静默拉取公共经验。远端不可用只回退本机缓存，不向页面抛错、不增加任何交互。
   */
  async prepare(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng): Promise<void> {
    await this.init(context)
    const remote: Array<LearningCase> = await this.fetchRemote(origin, destination)
    this.lastRemoteCount = remote.length
    if (remote.length > 0) {
      await this.enqueue((): boolean => {
        const before: Array<LearningCase> = this.items
        const merged: Array<LearningCase> = RouteLearningService.mergeCases(remote.concat(before))
        // 没有实质变化就返回 false：enqueue 会跳过 persist()，
        // 这里也不再重建知识库。远端每次规划前都拉，绝大多数时候是同一批。
        if (RouteLearningService.caseSetUnchanged(before, merged)) {
          return false
        }
        this.items = merged
        this.rebuildKnowledge()
        return true
      })
    }
    diagEvent(TAG, 'learning-sync', 'remote=' + remote.length + ', total=' + this.items.length)
    // 失败补传走同一幂等键；后台执行，不能拖住本轮路线规划
    this.uploadPending(context).catch((err: Object): void => {
      logi('uploadPending rejected: ' + String(err))
    })
  }

  /**
   * 记录一次已验证的规避成功（用户手动途经点或自动步行通道）。
   * 只有"原基准有点位、存在规避途经点、交付路线剩余为 0"三者同时成立才学习，
   * 防止把本来就干净的普通路线当成规避经验。
   */
  async recordSuccess(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, input: LearningSuccessInput): Promise<boolean> {
    if (input.via.length === 0 || input.baseCameraCount <= 0
      || input.remainingActiveCameras !== 0 || input.polyline.length < 2
      || !RouteLearningService.validPoint(origin)
      || !RouteLearningService.validPoint(destination)) {
      return false
    }
    await this.init(context)
    const now: number = Date.now()
    const item: LearningCase = {
      key: now.toString() + '-' + (caseSeq++).toString(),
      source: input.source,
      support: 1,
      origin: RouteLearningService.roundPoint(origin),
      destination: RouteLearningService.roundPoint(destination),
      distanceMeters: Math.round(input.distanceMeters),
      durationSeconds: Math.round(input.durationSeconds),
      polyline: RouteLearningService.decimate(input.polyline, MAX_ROUTE_POINTS),
      segments: RouteLearningService.cleanSegments(input.segments),
      via: RouteLearningService.cleanPoints(input.via, 8),
      avoided: RouteLearningService.cleanPoints(input.avoided, 24),
      roads: RouteLearningService.cleanNames(input.roads),
      baseRoads: RouteLearningService.cleanNames(input.baseRoads),
      plannedAt: now
    }
    const saved: boolean = await this.enqueue((): boolean => {
      this.items = [item].concat(this.items).slice(0, MAX_ITEMS)
      this.rebuildKnowledge()
      return true
    })
    logi('record avoidance [' + item.source + ']: saved=' + saved + ', cases=' + this.items.length
      + ', routePoints=' + item.polyline.length + ', avoided=' + item.avoided.length
      + ', roads=' + item.roads.length)
    if (saved) {
      this.uploadRemote(context, item).catch((err: Object): void => {
        logi('uploadRemote rejected: ' + String(err))
      })
    }
    return saved
  }

  /** 找与本次起终点相近的历史成功路线，用于补充本轮局部路网 */
  similarRoutes(origin: mapCommon.LatLng, destination: mapCommon.LatLng): Array<LearnedRoute> {
    const scored: Array<ScoredLearningCase> = []
    for (let i = 0; i < this.items.length; i++) {
      const item: LearningCase = this.items[i]
      if (item.polyline.length < 2) {
        continue
      }
      const od: number = RouteLearningService.planeDistM(origin, item.origin)
        + RouteLearningService.planeDistM(destination, item.destination)
      if (od > SIMILAR_OD_M * 2) {
        continue
      }
      // 越近越优先；同等距离时新案例优先（最多相当于 200 米的位置差）
      const ageDays: number = Math.max(0, (Date.now() - item.plannedAt) / 86400000)
      const score: number = od + Math.min(200, ageDays * 4) - Math.min(400, (item.support - 1) * 100)
      scored.push({ item: item, score: score })
    }
    scored.sort((a: ScoredLearningCase, b: ScoredLearningCase): number => a.score - b.score)
    const out: Array<LearnedRoute> = []
    const count: number = Math.min(MAX_SIMILAR_ROUTES, scored.length)
    for (let i = 0; i < count; i++) {
      const item: LearningCase = scored[i].item
      out.push({
        origin: item.origin,
        destination: item.destination,
        distanceMeters: item.distanceMeters,
        durationSeconds: item.durationSeconds,
        polyline: item.polyline,
        segments: item.segments,
        via: item.via,
        plannedAt: item.plannedAt
      })
    }
    return out
  }

  /**
   * 「人工确认可通行路段」：与 OD 无关，只看路段是否在本次行程走廊附近。
   *
   * 【为什么需要】similarRoutes 要求起终点都相近（≤ 1.8km），而用户验证过的小路是一个局部事实：
   * navi 驾车路网对同一条小路常只收录一段（见「手动途经点」的 19m/1m 实测），
   * 能把车真带进去的那段就是"人类确认这里能走车"——navi 没有、模型也学不出的事实。
   * 从每条成功案例的途经点附近截取一小段折线（前后各 PATCH_HALF_M），只要落在本次 OD 连线
   * 走廊 PATCH_CORRIDOR_M 内，就作为"纯建图源"并入路网，让不同 OD 的行程都能用上。
   *
   * 【边界】和 similarRoutes 一样只补候选、不冒充已验收路线：本轮仍按当前点位重新评估。
   * exclude 里已作为整条路线注入的案例（按折线引用判断）不重复截取。
   */
  confirmedPatches(origin: mapCommon.LatLng, destination: mapCommon.LatLng,
    exclude: Array<LearnedRoute>): Array<LearnedRoute> {
    const cosLat: number = Math.cos(origin.latitude * Math.PI / 180)
    const kLat: number = Math.PI / 180 * 6371000
    const kLon: number = cosLat * kLat
    const dx: number = (destination.longitude - origin.longitude) * kLon
    const dy: number = (destination.latitude - origin.latitude) * kLat
    const len2: number = dx * dx + dy * dy
    const scored: Array<ScoredPatch> = []
    const seen: Set<string> = new Set<string>()
    for (let i = 0; i < this.items.length; i++) {
      const item: LearningCase = this.items[i]
      if (item.polyline.length < 3 || item.via.length === 0) {
        continue
      }
      let skip: boolean = false
      for (let e = 0; e < exclude.length; e++) {
        if (exclude[e].polyline === item.polyline) {
          skip = true
          break
        }
      }
      if (skip) {
        continue
      }
      for (let v = 0; v < item.via.length; v++) {
        const via: mapCommon.LatLng = item.via[v]
        // 每个点位只判一次走廊距离：途经点到 OD 线段的垂距
        const px: number = (via.longitude - origin.longitude) * kLon
        const py: number = (via.latitude - origin.latitude) * kLat
        let t: number = len2 > 0 ? (px * dx + py * dy) / len2 : 0
        t = Math.max(0, Math.min(1, t))
        const off: number = Math.sqrt((px - t * dx) * (px - t * dx) + (py - t * dy) * (py - t * dy))
        if (off > PATCH_CORRIDOR_M) {
          continue
        }
        const key: string = via.latitude.toFixed(3) + ',' + via.longitude.toFixed(3)
        if (seen.has(key)) {
          continue
        }
        const patch: LearnedRoute | null = RouteLearningService.cutPatch(item, via)
        if (patch === null) {
          continue
        }
        seen.add(key)
        const ageDays: number = Math.max(0, (Date.now() - item.plannedAt) / 86400000)
        scored.push({
          patch: patch,
          score: off + Math.min(200, ageDays * 4) - Math.min(400, (item.support - 1) * 100)
        })
      }
    }
    scored.sort((a: ScoredPatch, b: ScoredPatch): number => a.score - b.score)
    const out: Array<LearnedRoute> = []
    const count: number = Math.min(MAX_PATCHES, scored.length)
    for (let i = 0; i < count; i++) {
      out.push(scored[i].patch)
    }
    return out
  }

  /** 在案例折线上以最近顶点为中心，沿弧长向两侧各延伸 PATCH_HALF_M，截出一段局部折线 */
  private static cutPatch(item: LearningCase, via: mapCommon.LatLng): LearnedRoute | null {
    const line: Array<mapCommon.LatLng> = item.polyline
    let center: number = 0
    let best: number = Number.MAX_VALUE
    for (let i = 0; i < line.length; i++) {
      const d: number = RouteLearningService.planeDistM(via, line[i])
      if (d < best) {
        best = d
        center = i
      }
    }
    // 折线已经抽稀，途经点离最近顶点太远说明折线并没真正经过它，不截取
    if (best > PATCH_VIA_SNAP_M) {
      return null
    }
    let lo: number = center
    let acc: number = 0
    while (lo > 0 && acc < PATCH_HALF_M) {
      acc += RouteLearningService.planeDistM(line[lo - 1], line[lo])
      lo--
    }
    let hi: number = center
    acc = 0
    while (hi < line.length - 1 && acc < PATCH_HALF_M) {
      acc += RouteLearningService.planeDistM(line[hi], line[hi + 1])
      hi++
    }
    if (hi - lo < 1) {
      return null
    }
    const cut: Array<mapCommon.LatLng> = line.slice(lo, hi + 1)
    let lengthM: number = 0
    for (let i = 0; i < cut.length - 1; i++) {
      lengthM += RouteLearningService.planeDistM(cut[i], cut[i + 1])
    }
    const segments: Array<LearningSegmentData> = []
    for (let i = 0; i < item.segments.length; i++) {
      const s: LearningSegmentData = item.segments[i]
      // 路名段只保留落在截取窗口内的，否则会把别处的路名带进建图的合并判定
      if (RouteLearningService.planeDistM(s.start, line[center]) <= PATCH_HALF_M * 1.5) {
        segments.push(s)
      }
    }
    return {
      origin: cut[0],
      destination: cut[cut.length - 1],
      distanceMeters: Math.round(lengthM),
      durationSeconds: item.distanceMeters > 0
        ? Math.round(item.durationSeconds * lengthM / item.distanceMeters) : 0,
      polyline: cut,
      segments: segments,
      via: [via],
      plannedAt: item.plannedAt
    }
  }

  /** 当前行程使用的学习画像；风险区只取行程附近，避免每条边扫描全城 */
  profileFor(origin: mapCommon.LatLng, destination: mapCommon.LatLng): LearningProfile {
    const minLat: number = Math.min(origin.latitude, destination.latitude) - 0.05
    const maxLat: number = Math.max(origin.latitude, destination.latitude) + 0.05
    const minLon: number = Math.min(origin.longitude, destination.longitude) - 0.06
    const maxLon: number = Math.max(origin.longitude, destination.longitude) + 0.06
    const areas: Array<LearnedRiskArea> = []
    for (let i = 0; i < this.riskAreas.length; i++) {
      const a: LearnedRiskArea = this.riskAreas[i]
      if (a.center.latitude >= minLat && a.center.latitude <= maxLat
        && a.center.longitude >= minLon && a.center.longitude <= maxLon) {
        areas.push(a)
      }
    }
    areas.sort((a: LearnedRiskArea, b: LearnedRiskArea): number => b.weight - a.weight)
    return {
      roadFactors: this.roadFactors,
      riskAreas: areas.slice(0, MAX_PROFILE_AREAS)
    }
  }

  statsText(): string {
    return 'cases=' + this.items.length + ', remote=' + this.lastRemoteCount
      + ', roads=' + this.roadFactors.size + ', areas=' + this.riskAreas.length
  }

  private async fetchRemote(origin: mapCommon.LatLng,
    destination: mapCommon.LatLng): Promise<Array<LearningCase>> {
    if (!remoteConfigService.isRouteLearningRemoteEnabled()) {
      return []
    }
    const payload: RemoteQueryPayload = { origin: origin, destination: destination }
    const body: string = await this.postRemote('/api/route-learning/query', JSON.stringify(payload))
    if (body.length === 0) {
      return []
    }
    try {
      const response: RemoteQueryResponse = JSON.parse(body) as RemoteQueryResponse
      if (!response.ok || !Array.isArray(response.items)) {
        return []
      }
      const cases: Array<LearningCase> = []
      for (let i = 0; i < response.items.length; i++) {
        const remote: RemoteLearningItem = response.items[i]
        if (remote.item === undefined || remote.item === null) {
          continue
        }
        remote.item.support = Number.isFinite(remote.support) ? Math.max(1, remote.support) : 1
        cases.push(remote.item)
      }
      return this.sanitize(cases)
    } catch (err) {
      logi('remote learning parse failed: ' + String(err))
      return []
    }
  }

  private async uploadPending(context: common.Context): Promise<void> {
    await this.init(context)
    const snapshot: Array<LearningCase> = this.items.slice()
    for (let i = 0; i < snapshot.length; i++) {
      if (!snapshot[i].key.startsWith('srv-')) {
        await this.uploadRemote(context, snapshot[i])
      }
    }
  }

  private async uploadRemote(context: common.Context, item: LearningCase): Promise<void> {
    await this.init(context)
    if (item.key.startsWith('srv-') || this.uploadedKeys.has(item.key)
      || !remoteConfigService.isRouteLearningRemoteEnabled()) {
      return
    }
    const payload: RemoteContributePayload = { contributor: this.contributorId, item: item }
    const body: string = await this.postRemote('/api/route-learning/contribute', JSON.stringify(payload))
    let saved: boolean = false
    if (body.length > 0) {
      try {
        const response: RemoteContributeResponse = JSON.parse(body) as RemoteContributeResponse
        saved = response.ok === true
      } catch (err) {
        logi('remote contribute parse failed: ' + String(err))
      }
    }
    if (saved) {
      this.uploadedKeys.add(item.key)
    }
    diagEvent(TAG, 'learning-upload', 'source=' + item.source + ', ok=' + saved)
  }

  /** 所有网络错误在内部收口；返回空串时调用方使用本机缓存 */
  private async postRemote(path: string, payload: string): Promise<string> {
    if (!remoteConfigService.isRouteLearningRemoteEnabled()) {
      return ''
    }
    const request: http.HttpRequest = http.createHttp()
    try {
      const response: http.HttpResponse = await request.request(
        FixedConfig.ROUTE_LEARNING_BASE_URL + path, {
        method: http.RequestMethod.POST,
        header: { 'Content-Type': 'application/json' },
        extraData: payload,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: FixedConfig.ROUTE_LEARNING_TIMEOUT_MS,
        readTimeout: FixedConfig.ROUTE_LEARNING_TIMEOUT_MS,
        usingCache: false
      })
      if (response.responseCode !== http.ResponseCode.OK) {
        logi('remote learning HTTP ' + response.responseCode)
        return ''
      }
      return typeof response.result === 'string' ? response.result : ''
    } catch (err) {
      logi('remote learning unavailable: ' + String(err))
      return ''
    } finally {
      request.destroy()
    }
  }

  private static mergeCases(input: Array<LearningCase>): Array<LearningCase> {
    const byCorridor: Map<string, LearningCase> = new Map<string, LearningCase>()
    for (let i = 0; i < input.length; i++) {
      const item: LearningCase = input[i]
      const key: string = RouteLearningService.corridorKey(item)
      const old: LearningCase | undefined = byCorridor.get(key)
      if (old === undefined || item.support > old.support
        || (item.support === old.support && item.plannedAt > old.plannedAt)) {
        byCorridor.set(key, item)
      }
    }
    const out: Array<LearningCase> = Array.from(byCorridor.values())
    out.sort((a: LearningCase, b: LearningCase): number => {
      if (a.support !== b.support) {
        return b.support - a.support
      }
      return b.plannedAt - a.plannedAt
    })
    return out.slice(0, MAX_ITEMS)
  }

  /**
   * 合并前后是否是同一批经验（key 集合一致、每个 key 的 support 一致）。
   *
   * 【为什么要比这个】prepare() 每次规划前都会拉一遍远端经验再合并，
   * 而远端在绝大多数情况下和本机完全一致。合并本身很便宜，
   * 但后面的 persist() 要序列化整个数组写盘、rebuildKnowledge() 要重建索引，
   * 都是主线程上的固定开销——白做一遍纯属浪费。
   *
   * 只比 key 与 support：support 变化意味着"这条经验的可信度变了"，
   * 必须落盘；只换顺序不算变化。
   */
  private static caseSetUnchanged(before: Array<LearningCase>,
    after: Array<LearningCase>): boolean {
    if (before.length !== after.length) {
      return false
    }
    const supportOf: Map<string, number> = new Map<string, number>()
    for (let i = 0; i < before.length; i++) {
      supportOf.set(RouteLearningService.corridorKey(before[i]), before[i].support)
    }
    for (let i = 0; i < after.length; i++) {
      const s: number | undefined = supportOf.get(RouteLearningService.corridorKey(after[i]))
      if (s === undefined || s !== after[i].support) {
        return false
      }
    }
    return true
  }

  /**
   * 走廊指纹：起终点方位角象限 + 沿线 16 个采样点坐标。
   *
   * 【坐标精度为什么是 4 位】3 位小数约 100 米，而平行主辅路间距常见 20~50 米，
   * 同一段的主路和辅路会被算成同一个走廊，成功经验与失败经验互相覆盖——
   * 结果就是"明明走通过一次，下次还是规划不出来"。
   * 4 位小数约 11 米，足以分开主辅路，又不会因为几米的位置偏差就变成新走廊。
   *
   * 【头部为什么还要拼方位角】坐标只说明"在哪"，不说明"往哪走"。
   * 同一条走廊去程与回程的规避经验并不等价：单向抓拍的设备，
   * 一个方向能过、反方向过不去。把起终点方位角分成 8 个象限放进 key，
   * 去程与回程自然落成两条独立记录，互不覆盖。
   */
  private static corridorKey(item: LearningCase): string {
    const parts: Array<string> = []
    parts.push(RouteLearningService.bearingOctant(item.origin, item.destination))
    const count: number = Math.min(16, item.polyline.length)
    for (let i = 0; i < count; i++) {
      const index: number = Math.round(i * (item.polyline.length - 1) / Math.max(1, count - 1))
      const p: mapCommon.LatLng = item.polyline[index]
      parts.push(p.latitude.toFixed(4) + ',' + p.longitude.toFixed(4))
    }
    return parts.join(';')
  }

  /** 起点到终点的方位角落在哪个 8 方向象限（N / NE / E / SE / S / SW / W / NW） */
  private static bearingOctant(from: mapCommon.LatLng, to: mapCommon.LatLng): string {
    const dLat: number = to.latitude - from.latitude
    // 经度差要按起点纬度折算成真实东西向距离，否则方向会系统性偏转
    const dLon: number = (to.longitude - from.longitude)
      * Math.cos(from.latitude * Math.PI / 180)
    if (dLat === 0 && dLon === 0) {
      return 'N'
    }
    // atan2(东, 北)：0° 指向正北，顺时针增大
    let deg: number = Math.atan2(dLon, dLat) * 180 / Math.PI
    if (deg < 0) {
      deg += 360
    }
    const names: Array<string> = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW']
    return names[Math.round(deg / 45) % 8]
  }

  private async enqueue(mutate: () => boolean): Promise<boolean> {
    if (this.ready !== null) {
      await this.ready
    }
    let saved: boolean = true
    const task: Promise<void> = this.queue.then(async (): Promise<void> => {
      const previous: Array<LearningCase> = this.items
      if (!mutate()) {
        return
      }
      saved = await this.persist()
      if (!saved) {
        this.items = previous
        this.rebuildKnowledge()
      }
    })
    this.queue = task.catch((): void => {})
    await task
    return saved
  }

  private async persist(): Promise<boolean> {
    if (this.store === null) {
      return false
    }
    try {
      await this.store.put(KEY_ITEMS, JSON.stringify(this.items))
      await this.store.flush()
      return true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'persist failed: %{public}s', JSON.stringify(err))
      return false
    }
  }

  /** 从全部有效案例重算知识；旧案例按 45 天半衰期降低话语权 */
  private rebuildKnowledge(): void {
    const roadStats: Map<string, RoadStat> = new Map<string, RoadStat>()
    const areaStats: Map<string, AreaStat> = new Map<string, AreaStat>()
    const now: number = Date.now()
    for (let i = 0; i < this.items.length; i++) {
      const item: LearningCase = this.items[i]
      const ageDays: number = Math.max(0, (now - item.plannedAt) / 86400000)
      const decay: number = Math.pow(0.5, ageDays / KNOWLEDGE_HALF_LIFE_DAYS)
      // 多用户重复验证会提高话语权，但平方根 + 上限防止少数刷量主导全局权重
      const weight: number = decay * Math.min(4, Math.sqrt(Math.max(1, item.support)))
      for (let r = 0; r < item.roads.length; r++) {
        const name: string = item.roads[r]
        const stat: RoadStat = roadStats.get(name) ?? { prefer: 0, avoid: 0 }
        stat.prefer += weight
        roadStats.set(name, stat)
      }
      for (let r = 0; r < item.baseRoads.length; r++) {
        const name: string = item.baseRoads[r]
        if (item.roads.indexOf(name) >= 0) {
          continue
        }
        const stat: RoadStat = roadStats.get(name) ?? { prefer: 0, avoid: 0 }
        stat.avoid += weight
        roadStats.set(name, stat)
      }
      for (let a = 0; a < item.avoided.length; a++) {
        const p: mapCommon.LatLng = item.avoided[a]
        const key: string = RouteLearningService.areaKey(p)
        const stat: AreaStat = areaStats.get(key)
          ?? { lat: 0, lon: 0, count: 0 }
        stat.lat += p.latitude * weight
        stat.lon += p.longitude * weight
        stat.count += weight
        areaStats.set(key, stat)
      }
    }
    const factors: Map<string, number> = new Map<string, number>()
    roadStats.forEach((stat: RoadStat, name: string): void => {
      const score: number = stat.prefer - stat.avoid
      if (Math.abs(score) < 0.5) {
        return
      }
      // 单个新案例只调整约 6%，反复出现才逐步走到上下限，避免一次偶然绕路带偏算法
      const factor: number = 1 - Math.max(-0.22, Math.min(0.22, score * 0.06))
      factors.set(name, Math.max(0.78, Math.min(1.3, factor)))
    })
    const areas: Array<LearnedRiskArea> = []
    areaStats.forEach((stat: AreaStat): void => {
      if (stat.count < 0.5) {
        return
      }
      areas.push({
        center: { latitude: stat.lat / stat.count, longitude: stat.lon / stat.count },
        radiusM: 110,
        weight: Math.min(0.65, stat.count * 0.12)
      })
    })
    this.roadFactors = factors
    this.riskAreas = areas
  }

  private sanitize(raw: Array<LearningCase>): Array<LearningCase> {
    const out: Array<LearningCase> = []
    for (let i = 0; i < raw.length && out.length < MAX_ITEMS; i++) {
      const it: LearningCase = raw[i]
      if (it === null || it === undefined || !RouteLearningService.validPoint(it.origin)
        || !RouteLearningService.validPoint(it.destination)
        || !Array.isArray(it.polyline) || it.polyline.length < 2) {
        continue
      }
      const polyline: Array<mapCommon.LatLng> = RouteLearningService.cleanPoints(
        it.polyline, MAX_ROUTE_POINTS)
      if (polyline.length < 2) {
        continue
      }
      out.push({
        key: typeof it.key === 'string' ? it.key : Date.now().toString() + '-' + i,
        source: typeof it.source === 'string' && it.source.length > 0 ? it.source : 'manual_via',
        support: Number.isFinite(it.support) ? Math.max(1, Math.min(1000, it.support)) : 1,
        origin: it.origin,
        destination: it.destination,
        distanceMeters: Number.isFinite(it.distanceMeters) ? it.distanceMeters : 0,
        durationSeconds: Number.isFinite(it.durationSeconds) ? it.durationSeconds : 0,
        polyline: polyline,
        segments: RouteLearningService.cleanSegments(it.segments),
        via: RouteLearningService.cleanPoints(it.via, 8),
        avoided: RouteLearningService.cleanPoints(it.avoided, 24),
        roads: RouteLearningService.cleanNames(it.roads),
        baseRoads: RouteLearningService.cleanNames(it.baseRoads),
        plannedAt: Number.isFinite(it.plannedAt) ? it.plannedAt : 0
      })
    }
    return out
  }

  private static cleanNames(raw: Array<string> | undefined): Array<string> {
    const out: Array<string> = []
    if (!Array.isArray(raw)) {
      return out
    }
    for (let i = 0; i < raw.length && out.length < 40; i++) {
      if (typeof raw[i] === 'string' && raw[i].trim().length > 0 && out.indexOf(raw[i]) < 0) {
        out.push(raw[i])
      }
    }
    return out
  }

  private static cleanSegments(raw: Array<LearningSegmentData> | undefined): Array<LearningSegmentData> {
    const out: Array<LearningSegmentData> = []
    if (!Array.isArray(raw)) {
      return out
    }
    for (let i = 0; i < raw.length && out.length < MAX_SEGMENTS; i++) {
      const s: LearningSegmentData = raw[i]
      if (s === null || s === undefined || !RouteLearningService.validPoint(s.start)
        || !RouteLearningService.validPoint(s.end)) {
        continue
      }
      out.push({
        name: typeof s.name === 'string' ? s.name : '',
        start: RouteLearningService.roundPoint(s.start),
        end: RouteLearningService.roundPoint(s.end)
      })
    }
    return out
  }

  private static cleanPoints(raw: Array<mapCommon.LatLng> | undefined,
    limit: number): Array<mapCommon.LatLng> {
    const out: Array<mapCommon.LatLng> = []
    if (!Array.isArray(raw)) {
      return out
    }
    for (let i = 0; i < raw.length && out.length < limit; i++) {
      if (RouteLearningService.validPoint(raw[i])) {
        out.push(RouteLearningService.roundPoint(raw[i]))
      }
    }
    return out
  }

  private static decimate(polyline: Array<mapCommon.LatLng>,
    maxPoints: number): Array<mapCommon.LatLng> {
    const valid: Array<mapCommon.LatLng> = RouteLearningService.cleanPoints(polyline, 10000)
    if (valid.length <= maxPoints) {
      return valid
    }
    const out: Array<mapCommon.LatLng> = []
    const step: number = (valid.length - 1) / (maxPoints - 1)
    for (let i = 0; i < maxPoints; i++) {
      out.push(valid[Math.round(i * step)])
    }
    return out
  }

  private static validPoint(p: mapCommon.LatLng | undefined): boolean {
    return p !== undefined && p !== null && Number.isFinite(p.latitude)
      && Number.isFinite(p.longitude) && Math.abs(p.latitude) <= 90
      && Math.abs(p.longitude) <= 180
  }

  private static roundPoint(p: mapCommon.LatLng): mapCommon.LatLng {
    return {
      latitude: Math.round(p.latitude * 100000) / 100000,
      longitude: Math.round(p.longitude * 100000) / 100000
    }
  }

  private static areaKey(p: mapCommon.LatLng): string {
    // 约 100 米格网；原点固定在绝对经纬度，避免同一点位随起终点变化落到不同格
    return Math.floor(p.latitude / 0.001).toString() + ':'
      + Math.floor(p.longitude / 0.001).toString()
  }

  private static planeDistM(a: mapCommon.LatLng, b: mapCommon.LatLng): number {
    const latMid: number = (a.latitude + b.latitude) * 0.5 * Math.PI / 180
    const dy: number = (b.latitude - a.latitude) * Math.PI / 180 * 6371000
    const dx: number = (b.longitude - a.longitude) * Math.PI / 180 * Math.cos(latMid) * 6371000
    return Math.sqrt(dx * dx + dy * dy)
  }
}

export const routeLearningService: RouteLearningService = new RouteLearningService()
