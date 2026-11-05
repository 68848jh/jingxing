/**
 * 京行地图 - 应用内路线规划服务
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
 *   阈值取 ROUTE_CAMERA_THRESHOLD_M（150 米），提示性质，不构成执法结论。
 * - 摄像头数据集是 WGS84，比对前同样先对齐到底图坐标系（MapEngine 负责），
 *   两边坐标系一致后才做距离计算，不允许拿未对齐坐标硬比。
 */

import { common } from '@kit.AbilityKit'
import { mapCommon, navi } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { CameraPointStatus, MapMarkerData } from '../models/MapDataSource'
import { RouteModeSpec, routePlanModeService, routeModeSpec } from './RoutePlanModeService'
import {
  analyzeRiskClusters, describeClusters, RiskCluster, sortClustersByWeight
} from './RiskAnalyzer'
import {
  distanceBetweenM,
  planErrorMessage,
  pointToPolylineDistanceM,
  pointToSegmentDistanceM
} from './RouteGeometry'

const DOMAIN: number = 0x0100
const TAG: string = 'RouteService'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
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

/** 地球近似半径（米），用于平面近似距离计算 */
const EARTH_RADIUS_M: number = 6371000
/** 弧度换算 */
const DEG_TO_RAD: number = Math.PI / 180

/** 途经摄像头判定阈值（米）：路线折线该范围内的点位计为"途经"。
 *  实测城区 300 米走廊把路口外两三百米的点位也计入，严重虚高；
 *  收紧到 150 米更接近"实际经过"，代价是坐标误差大的点位可能漏算。 */
export const ROUTE_CAMERA_THRESHOLD_M: number = 150

// ==============================
// 自动规避参数（全部为提示性质的近似策略，不是执法结论）
// ==============================
// 沿线聚类间距已改为动态阈值，见 RiskAnalyzer（原来固定 2500 米）。
// 固定值的教训：1200 会拆成 3 簇把路线推进支路网，2500 又密疏不分——
// 现在按每簇自身的间距中位数推阈值，密处早拆、疏处晚拆。
/** 绕行途经点上限（navi 最多支持 5 个途经点） */
const AVOID_WAYPOINT_LIMIT: number = 5
/** 自动规避候选评估阈值（米）：比比对阈值（150）略宽，
 *  让"临界点位"的减少也算作改善（面板仍按 150 米阈值展示途经点位）。
 *  注意：这只是"搜索时往哪找"的宽松口径，不能用它判成功——
 *  170 米内还剩点位的路线，在界面上会被红圈标出，用户看到的就是"没避开"。
 *  成功/失败一律按 ROUTE_CAMERA_THRESHOLD_M 判，见 countRemainingActiveOnRoute。 */
const AVOID_SCORE_THRESHOLD_M: number = ROUTE_CAMERA_THRESHOLD_M + 20
/** 候选在拍点位数与"当前最优"持平时的胜出条件：时长不超最优时长 × 该系数 + 120 秒。
 *  基准方案在首次评估时登记（时长平手即被替换），因此这里只用于规避候选之间比较。 */
const AVOID_TIE_DURATION_FACTOR: number = 1.3
/** 鼓包模式单簇跨度的拆分阈值（米）：跨度超过它就沿簇铺开多个锚点。
 *  单锚点只能把"经过点"拉出去，簇两头照样回原路线撞点，跨 2 公里的簇永远归零不了。 */
const AVOID_BUMP_GROUP_SPACING_M: number = 900
/** 路线净空（整条路线到最近点位的最小距离）的计算上限（米）。
 *  必须 ≥ 所有模式的 minClearM（最高为安全模式 300），否则"净空够不够"算不出来。
 *  取 600 是为了让日志里的 roadClear 有个明确的"无点位"含义。 */
const AVOID_CLEAR_MAX_RADIUS_M: number = 600
/** 起终点附近"优先不用"的半径（米）：太近会被 navi 判起终点过近（1002602006）。
 *  注意这是优先级而非硬门槛——非近端一个途经点都布不上时，仍会用它兜底
 *  （城区从家门口出来的头几百米往往正是最容易撞点位的一段）。 */
const AVOID_MIN_END_DIST_M: number = 800
/** 途经点最小间距（米）：原先与 AVOID_MIN_END_DIST_M 共用 800，城区密集点位下
 *  同簇相邻途经点、簇间途经点极易被全量过滤，等于主动放弃绕行；拆开放宽到 300。 */
const AVOID_MIN_WAYPOINT_GAP_M: number = 300
/** 规避路线时长 sanity 上限：基准时长 × 该系数 + 600 秒。
 *  只用于"两个候选在拍点位相同时优先更快的"，不再直接丢弃超限候选——
 *  实测丢弃逻辑会把唯一能避开摄像头的慢路线扔掉，导致"明明能规划成功"却报失败。 */
const AVOID_MAX_DURATION_FACTOR: number = 2.0
/** 绕行迭代轮数上限：第 1 轮"鼓包"式（每簇单点/小跨度铺开），第 2 轮"平行走廊"式 */
const AVOID_MAX_ROUNDS: number = 2
/** 增量逼近轮数上限：在两轮布点之上，沿"当前最优路线"继续补布剩余簇的次数。
 *  每轮会重新规划（网络请求），取 3 轮是"多给机会"与"不卡界面"的折中。 */
const AVOID_REFINE_ROUNDS: number = 3
/** 增量逼近每轮尝试的形态（先鼓包补小段，再走廊压整段） */
const AVOID_REFINE_MODES: boolean[] = [false, true]
/** 全程重规划次数上限：一次重规划 = 一次网络请求，超过这个数用户就要干等了。
 *  实测常规 case 在 6~10 次内收敛，留到 14 次给复杂路线余量。 */
const AVOID_REFINE_MAX_PLANS: number = 14
/** 归零后为"找到更远路线"追加的搜索预算（次重规划）。
 *  三档模式的差异全靠这段预算：路线归零后如果立刻停手，安全/常规/激进拿到的
 *  往往是同一条"第一次就绕干净"的路线，模式切换就毫无效果。
 *  这段预算专门用来换净空更大的路线，直到达到本模式 minClearM 为止。 */
const AVOID_CLEAR_SEARCH_BUDGET: number = 6
/** 串联绕行（每簇独立选侧）的阶段预算（次重规划）。
 *  现有的"整批布点"所有途经点共用一个 side（全左或全右），多段路线里
 *  各段需要的偏移侧往往相反（向南段要西侧、向东段要南侧），整批必然有一半落错。
 *  这一段逐簇单独试侧、绕完一个立刻重规划，用新路线算下一簇。 */
const AVOID_CHAIN_MAX_PLANS: number = 8
/** 串联绕行最多串几段：navi 途经点上限 5，留 1 个余量给收尾 */
const AVOID_CHAIN_MAX_STEPS: number = 4
/** 平行走廊模式的途经点沿簇跨度铺开间距（米） */
const AVOID_GROUP_SPACING_M: number = 2000
/** 平行走廊模式单簇最多铺开的途经点数（navi 途经点总上限 5） */
const AVOID_MAX_WAYPOINTS_PER_GROUP: number = 4
/** 偏移方向扫描角度（度，相对"正垂直偏移"，正值为朝行进方向倾斜）：
 *  城区里垂直方向常常落在小区内部/公园/水面上，navi 落地时只能用小路接，反而更慢更密；
 *  原来只补试一个 36.87° 斜向，角度不合适就整侧放弃——"明明能避开却报失败"的主因之一。
 *  这里按 0° → 25° → 45° → 70° 逐级倾斜扫描（越往后越接近沿路方向），
 *  第一个净空达标的方向即采用；都不达标时取净空最大的方向。 */
const AVOID_SWEEP_ANGLES_BUMP: number[] = [0, 25, 45, 70]
/** 走廊模式角度档：走廊要"平行"才有意义，倾斜角度不必太大 */
const AVOID_SWEEP_ANGLES_SPREAD: number[] = [0, 25, 45]

// ==============================
// 失败红圈绘制参数（仅用于"哪里没避开"的视觉提示）
// ==============================
/** 红圈半径下限（米）：单个孤立点位也要有个看得见的小圈 */
const AVOID_FAIL_CIRCLE_MIN_M: number = 60
/** 红圈半径上限（米）：单点圈不该大过这个值 */
const AVOID_FAIL_CIRCLE_MAX_M: number = 160
/** 红圈在该点位本体之外再留的余量（米） */
const AVOID_FAIL_CIRCLE_PAD_M: number = 40
/** 红圈总数上限：城区长路线可能有很多点位，圈太多反而糊成一片 */
const AVOID_FAIL_CLUSTER_LIMIT: number = 12

// ==============================
// 拍向相关性判定参数
// ==============================
/** 行进方向与拍向的夹角超过该值即视为"背对镜头"，该点位与本路线无关。
 *  取 100°：用户口径是"同向 + 斜角都算相关，仅排除反向"。
 *  90°（正垂直）仍留作相关——路口的侧向设备确实可能扫到垂直方向的来车；
 *  超过 100° 就是车辆正朝着远离镜头的方向开，这台设备基本拍不到，属于误报。 */
const TURN_IRRELEVANT_DEG: number = 100
const TURN_IRRELEVANT_COS: number = Math.cos(TURN_IRRELEVANT_DEG * Math.PI / 180)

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
  /** 这条路线自己还剩几处在拍点位（150 米口径，0 = 真避开）。
   *  与 avoidedCount 不同：avoidsCount 是"比基准少了几处"，这里是"自己还剩几处"。
   *  只有 remainingActiveCameras === 0 才算规避成功。 */
  remainingActiveCameras: number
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
interface RouteHit {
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

/** 规避失败时仍无法避开的一个在拍点位（地图红圈标出"哪里失败"） */
export interface AvoidFailedCluster {
  /** 点位本体坐标（底图坐标系） */
  center: mapCommon.LatLng
  /** 圈内点位数：一个点位一个圈，恒为 1 */
  cameraCount: number
  /** 红圈半径（米）：该点位到路线的偏移 + 余量，上下限见 AVOID_FAIL_CIRCLE_* */
  radiusM: number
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
}

export class RouteService {
  /**
   * 驾车路线规划（起终点必须已是底图坐标系）。
   * 不传 viaWaypoints：最多返回 3 条备选方案；传入 viaWaypoints（最多 5 个，
   * 途经型不停留）：多数情况只按途经点算 1 条方案。
   * 两种情况都请求 alternatives——带途经点时服务端仍可能返回多条过点方案，
   * 只取 routes[0] 会白白丢掉"同样绕过该点、但整体更干净"的那条。
   * 失败/空结果如实返回 message。
   */
  async planDrivingRoute(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, viaWaypoints?: Array<mapCommon.LatLng>): Promise<RoutePlanResult> {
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
      alternatives: true
    }
    if (viaWaypoints !== undefined && viaWaypoints.length > 0) {
      params.waypoints = viaWaypoints
      params.isViaType = true
    }
    try {
      const result: navi.RouteResult = await navi.getDrivingRoutes(context, params)
      const items: Array<RoutePlanItem> = []
      for (let i = 0; i < result.routes.length; i++) {
        const route: navi.Route = result.routes[i]
        const polyline: Array<mapCommon.LatLng> = route.overviewPolyline !== undefined
          ? route.overviewPolyline : []
        if (polyline.length < 2) {
          // 没有折线的方案画不出来，跳过并如实记日志
          logi('skip route ' + i + ': no overviewPolyline')
          continue
        }
        let distanceMeters: number = 0
        let durationSeconds: number = 0
        for (let s = 0; s < route.steps.length; s++) {
          const step: navi.RouteStep = route.steps[s]
          distanceMeters += step.distance !== undefined ? step.distance : 0
          durationSeconds += step.duration !== undefined ? step.duration : 0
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
          remainingActiveCameras: -1
        })
      }
      logi('planDrivingRoute ok: ' + items.length + ' route(s)')
      return {
        serviceOk: true,
        routes: items,
        message: items.length > 0 ? '' : '两地之间没有规划出可用的驾车路线'
      }
    } catch (err) {
      const e = err as BusinessError
      loge('getDrivingRoutes failed: ' + sv(e.code) + ' ' + sv(e.message))
      return {
        serviceOk: false,
        routes: [],
        message: planErrorMessage(e)
      }
    }
  }

  /**
   * 找出距路线折线 thresholdM 范围内的摄像头点位。
   * 只做几何比对：候选坐标未对齐（null）的如实跳过，不拿原始 WGS84 硬比。
   * 结果按距离升序排列。
   */
  static matchCamerasOnRoute(polyline: Array<mapCommon.LatLng>,
    candidates: Array<CameraCandidate>, thresholdM: number): Array<MatchedCamera> {
    const matched: Array<MatchedCamera> = []
    for (let i = 0; i < candidates.length; i++) {
      const aligned: mapCommon.LatLng | null = candidates[i].aligned
      if (aligned === null) {
        continue
      }
      const d: number = pointToPolylineDistanceM(aligned, polyline)
      if (d <= thresholdM) {
        matched.push({
          data: candidates[i].data,
          distanceMeters: d,
          alignedPosition: aligned
        })
      }
    }
    matched.sort((x: MatchedCamera, y: MatchedCamera): number => x.distanceMeters - y.distanceMeters)
    return matched
  }

  /**
   * 自动规避在拍点位（多策略尝试，只交付"全程干净"的路线）：
   * 把路线阈值范围内的在拍点位按弧长聚类成绕行组，为每组在指定侧生成绕行途经点，
   * 途经点之间 ≥300 米，全程 ≤navi 上限 5 个。两种绕行形态 × 左右两侧 × 多个偏移角度：
   * - "鼓包"：簇跨度短时单途经点；跨度 >AVOID_BUMP_GROUP_SPACING_M 时沿簇拆成多个锚点。
   *   单锚点只能把"经过点"拉出去，簇两头照样回原路线撞点，长簇永远压不到 0 处；
   * - "平行走廊"：沿簇跨度按 ~2 公里铺开多个同侧途经点，把路线整段压到平行走廊上走。
   *
   * 【规划模式】偏移档、净空目标、时长预算全部来自 RouteModeSpec（安全/常规/激进）：
   *   模式越"安全"，要求路线离点位越远、允许绕得越久；激进模式要求贴近但仍有下限。
   *   三种模式共用同一套"必须真避开"的判据，模式只改变"绕多远"。
   *
   * 候选评估：
   * - 基准路线本身先作为候选登记，所以"绕行反而更差"时给的是基准而不是更差的绕线；
   * - **交付判据双条件**：① 路线自己还剩 0 处在拍点位（150 米口径）；
   *   ② 路线离最近在拍点位 ≥ 本模式 minClearM。任一不满足即失败；
   * - 170 米宽松口径只用于搜索时挑候选，不参与成败判定——
   *   混用两套阈值会造成"算法说避开了、界面却还圈着红圈"；
   * - 时长超预算只降权、不丢弃（超预算的慢路线也可能真避开）；
   * - 偏移方向按 AVOID_SWEEP_ANGLES_* 角度档扫描（垂直落不到路网时换斜向）；
   * - 同一组途经点若返回多条过点方案，逐条评估，不只看 routes[0]；
   * - 两轮布点之后还有【增量逼近】：沿当前最优路线继续补布剩余簇，见 AVOID_REFINE_*。
   *
   * 交付语义（2026-11-04 用户确认口径）：
   * - 成功：route 非 null、success=true；
   * - 失败：不达标就算失败（success=false），且 **route 为 null** ——
   *   没达标的路线不进方案列表；failedClusters 给出还没避开的位置，供界面画红圈。
   *
   * 能力边界：花瓣地图拉起（openMapNavi）只支持起终点，途经点无法带入
   * 实际导航，规避路线仅应用内展示参考（UI 需如实标注）。
   */
  async planCameraAvoidingRoute(context: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, base: RoutePlanItem,
    pool: Array<CameraCandidate>, mode?: string): Promise<AvoidPlanOutcome> {
    const t0: number = Date.now()
    const spec: RouteModeSpec = routeModeSpec(mode === undefined ? routePlanModeService.current() : mode)
    const baseActiveCount: number = RouteService.activeCountOnPolyline(base.polyline, pool)
    if (baseActiveCount === 0) {
      // 基准路线 170 米内没有"会被拍到"的点位：直接算达标。
      // 净空如实给最大值（范围内没有相关点位），不要拿阈值 150 冒充距离。
      //
      // route 必须回传基准路线本体，不能是 null：上层按"route 非空 + 自检归零"判成功，
      // 返回 null 会把这次达标硬判成失败，进而走兜底逻辑拿 navi 原始方案画红圈——
      // 用户看到的"路线没问题却标了无关点位"就是这么来的（4747 实例）。
      base.cameraCount = 0
      base.isAvoiding = true
      base.avoidFailed = false
      base.avoidedCount = 0
      base.remainingActiveCameras = 0
      return {
        route: base, evaluatedRoute: base, success: true, baseActiveCount: 0, routeActiveCount: 0,
        waypoints: [], failedClusters: [],
        mode: spec.value, minClearM: Number.MAX_VALUE, requiredClearM: spec.minClearM
      }
    }

    // 基准路线本身作为第一个候选登记：任何绕行都必须"严格更好"才能取代它，
    // 否则交付的就是绕得更远却撞得更多的路线（原来 bestRoute 从 null 起步，
    // 只要重规划成功就无条件收下，等于把更差的结果当成果展示）
    let bestRoute: RoutePlanItem = base
    let bestActiveCount: number = baseActiveCount
    // 与 bestActiveCount 同口径（150 米）的剩余在拍点位数：判成功只看它是否为 0
    let bestRemaining: number = RouteService.countRemainingActiveOnRoute(base.polyline, pool)
    const baseRemainingAtStart: number = bestRemaining
    let bestWaypoints: Array<mapCommon.LatLng> = []
    // 当前最优路线离最近在拍点位的最小距离（米）：模式净空判定用
    let bestClear: number = RouteService.nearestCameraDistanceMOnPolyline(base.polyline, pool)
    let usableStrategies: number = 0
    let totalStrategies: number = 0
    /** 归零后为逼近模式净空目标花掉的额外预算 */
    let clearSearchUsed: number = 0
    // 时长预算按模式放宽：模式越安全，绕得越远是预期的，不能按同一把尺子卡
    const durationBudget: number = base.durationSeconds * AVOID_MAX_DURATION_FACTOR + spec.extraDurationS

    /**
     * 是否已经"搜够了"可以停。
     * 停的条件必须是：① 路线一处不剩（150 米口径）；② 净空 ≥ 本模式 minClearM；
     * ③ 要么净空已经达到"很可观"的 waypointClearM，要么"找更远路线"的专项预算花完了。
     *
     * 为什么不能只判 ①：路线一归零就停手的话，安全/常规/激进拿到的都是
     * "第一次刚好绕过点位"的那条路线，三档切换完全看不出差别——模式等于没做。
     * 为什么不能只判 ②：有残留点位时净空再大也不能算成功（会再次出现红圈+成功）。
     * 为什么要有 ③ 的预算：净空越大越难找，不封顶会一路算到导航超时。
     */
    const searchSatisfied: () => boolean = (): boolean => {
      if (bestRemaining > 0 || bestClear < spec.minClearM) {
        return false
      }
      return clearSearchUsed >= AVOID_CLEAR_SEARCH_BUDGET || bestClear >= spec.waypointClearM
    }

    for (let round = 1; round <= AVOID_MAX_ROUNDS; round++) {
      const spread: boolean = round === 2
      const modeLabel: string = spread ? 'corridor' : 'bump'
      for (let side = 0; side < 2; side++) {
        const sideValue: number = side === 0 ? 1 : -1
        // 偏移方向按角度扫描：0° = 正垂直偏移，正数为朝行进方向倾斜（斜向），
        // 负数为朝后方倾斜。城区里"垂直方向"常常正好是小区/公园/水面落不了地，
        // 原来只补试一个 36.87° 斜向，方向不合适就整侧放弃——这是"能避开却报失败"的
        // another 主因。这里依次试几个角度，只要有一个方向造出途经点就先用它；
        // 若造出的途经点净空不达标，再继续试下一个角度（净空差的方向大概率也绕不开）。
        const anglesDeg: Array<number> = spread ? AVOID_SWEEP_ANGLES_SPREAD : AVOID_SWEEP_ANGLES_BUMP
        let strategy: AvoidStrategy | null = null
        for (let a = 0; a < anglesDeg.length; a++) {
          const s: AvoidStrategy = RouteService.buildDetourWaypoints(
            base, pool, origin, destination, sideValue, [], spread, anglesDeg[a], spec)
          totalStrategies++
          if (s.waypoints.length === 0) {
            continue
          }
          if (strategy === null || s.clearM > strategy.clearM) {
            strategy = s
          }
          if (s.clearM >= spec.waypointClearM) {
            // 净空已经达标，没必要再试别的角度（第一个达标角度最接近原方向）
            break
          }
        }
        if (strategy === null) {
          logi('avoid plan round ' + round + ' (' + modeLabel + ') side '
            + (side === 0 ? 'L' : 'R') + ': no usable waypoint in any angle, skip')
          continue
        }
        const waypoints: Array<mapCommon.LatLng> = strategy.waypoints
        const plan: RoutePlanResult = await this.planDrivingRoute(context, origin, destination, waypoints)
        if (!plan.serviceOk || plan.routes.length === 0) {
          logi('avoid plan round ' + round + ' (' + modeLabel + ') side ' + (side === 0 ? 'L' : 'R')
            + ': re-plan failed: ' + plan.message)
          continue
        }
        // 【关键】可交付与否只看"重规划后实际路线的在拍点位数"，不看途经点净空。
        // 途经点净空只说明那个点本身离摄像头远，navi 从它绕过去时其它路段照样可能撞点；
        // 反之净空偏小的途经点，navi 算出来完全可能是条干净路线。
        // 原来这里用 strategy.clearM < AVOID_CLEAR_HARD_MIN_M 直接 continue，
        // 把"净空不够但实际路线更干净"的候选整条扔掉——这是"明明能避开却报失败"的主因之一。
        usableStrategies++
        // 已归零但净空还没达标：这次重规划花的是"找更远路线"的专项预算，与增量逼近同口径记账
        if (bestRemaining === 0) {
          clearSearchUsed++
        }
        // 同一组途经点可能返回多条过点方案，逐条评估：只要有一条更干净就采用它，
        // 只看 routes[0] 会白白丢掉"同样绕过该点、但整体更干净"的那条。
        for (let r = 0; r < plan.routes.length; r++) {
          const cand: RoutePlanItem = plan.routes[r]
          const candActive: number = RouteService.activeCountOnPolyline(cand.polyline, pool)
          const candRemaining: number = RouteService.countRemainingActiveOnRoute(cand.polyline, pool)
          // 路线离最近在拍点位的最小距离：模式要求的净空下限就靠它衡量
          const candClear: number = RouteService.nearestCameraDistanceMOnPolyline(cand.polyline, pool)
          const slower: boolean = cand.durationSeconds > durationBudget
          logi('avoid plan [' + spec.value + '] round ' + round + ' (' + modeLabel + ') side '
            + (side === 0 ? 'L' : 'R') + ' angle ' + strategy.angleDeg + '° route[' + r
            + ']: remaining ' + candRemaining + ' (170m ' + candActive + ') / base '
            + baseRemainingAtStart + ' (170m ' + baseActiveCount + '), roadClear='
            + Math.round(candClear) + 'm (need ' + spec.minClearM + '), wptClear='
            + Math.round(strategy.clearM) + 'm, waypoints=' + waypoints.length + ', +'
            + Math.round(cand.durationSeconds - base.durationSeconds) + 's' + (slower ? ' [slow]' : ''))
          // 候选之间按 150 米口径比：优先"剩得更少"，再比"离点位更远"，最后比时长。
          // 170 米宽松口径只用来确认"确实比基准好"，不作为胜出依据。
          if (candRemaining < bestRemaining ||
            (candRemaining === 0 && bestRemaining === 0 && candClear > bestClear) ||
            (candRemaining === bestRemaining && candActive < bestActiveCount &&
              RouteService.isBetterCandidate(candActive, cand, true, false, bestRoute, slower)) ||
            (candRemaining === bestRemaining &&
              RouteService.isBetterCandidate(candActive, cand, false, true, bestRoute, slower))) {
            bestRemaining = candRemaining
            bestActiveCount = candActive
            bestClear = candClear
            bestRoute = cand
            bestWaypoints = waypoints.slice()
          }
        }
      }
      // 【关键修正】原来这里有一条"鼓包轮覆盖了半数以上的簇 → 直接 break 跳过走廊轮"。
      // 覆盖半数只说明"有一半的簇布上了途经点"，跟"整条路线是否归零"毫无关系：
      // 明明走廊轮（不同偏移带、不同走向）能算出干净路线，却因为鼓包"看着还行"被提前掐断。
      // 现在的退出条件是 searchSatisfied()：归零**且**净空达到本模式目标。
      // 注意这里不能再写死 bestRemaining === 0 —— 那样一归零就停，
      // 安全模式拿到的会是"贴着点位擦过去"的路线，三档模式结果完全一样。
      if (searchSatisfied()) {
        break
      }
    }

    // 【增量逼近】上面两轮是"对基准路线一次性布点"：一次布完所有簇的途经点，只能试一批。
    // 城区密集路段往往需要"先绕开这一簇，再在新的路线上接着绕下一簇"——
    // 一次布完的话，后面几簇的途经点会撞上前面绕出来的新路线，整批作废。
    // 这里在已有最优解的基础上继续滚：拿"当前最优路线 + 已用途经点"重新布点，
    // 只补还没消掉的那几簇，直到归零或用完 navi 的 5 个途经点预算。
    //
    // 预算控制（每次重规划 = 一次网络请求，不能无限试）：
    // - 轮内一旦发现"加上这批途经点后剩下的簇数不再减少"，就判定这个方向没戏，换下一个，
    //   不把 4 个角度白跑一遍；
    // - 全程最多 AVOID_REFINE_MAX_PLANS 次重规划（含上面两轮的次数），用完即止。
    // - 归零后若净空还没达到本模式目标，用 AVOID_CLEAR_SEARCH_BUDGET 额外预算继续找更远的路。
    for (let refine = 1; refine <= AVOID_REFINE_ROUNDS; refine++) {
      if (searchSatisfied() || bestWaypoints.length >= AVOID_WAYPOINT_LIMIT) {
        break
      }
      if (usableStrategies >= AVOID_REFINE_MAX_PLANS) {
        logi('avoid refine stop: plan budget exhausted (' + usableStrategies + ')')
        break
      }
      let improvedThisRound: boolean = false
      for (let side = 0; side < 2; side++) {
        if (searchSatisfied()) {
          break
        }
        const sideValue: number = side === 0 ? 1 : -1
        for (let m = 0; m < AVOID_REFINE_MODES.length; m++) {
          if (searchSatisfied()) {
            break
          }
          const spread: boolean = AVOID_REFINE_MODES[m]
          const anglesDeg: Array<number> = spread ? AVOID_SWEEP_ANGLES_SPREAD : AVOID_SWEEP_ANGLES_BUMP
          for (let a = 0; a < anglesDeg.length; a++) {
            if (searchSatisfied() || usableStrategies >= AVOID_REFINE_MAX_PLANS) {
              break
            }
            // 快照当前最优的途经点：本轮内更新 bestWaypoints 时不能动摇正在用的这批
            const priorWaypoints: Array<mapCommon.LatLng> = bestWaypoints.slice()
            const curBest: RoutePlanItem = bestRoute
            const s: AvoidStrategy = RouteService.buildDetourWaypoints(
              curBest, pool, origin, destination, sideValue, priorWaypoints, spread,
              anglesDeg[a], spec)
            totalStrategies++
            if (s.waypoints.length === 0) {
              continue
            }
            const plan: RoutePlanResult = await this.planDrivingRoute(
              context, origin, destination, s.waypoints)
            if (!plan.serviceOk || plan.routes.length === 0) {
              continue
            }
            usableStrategies++
            // 已归零、但净空还没达到本模式目标：这次重规划花的是"找更远路线"的专项预算。
            // 不记账的话这段搜索会一直撞 AVOID_REFINE_MAX_PLANS 的总额，
            // 常规/激进档刚归零就把预算耗光，安全档再没机会绕远。
            if (bestRemaining === 0) {
              clearSearchUsed++
            }
            for (let r = 0; r < plan.routes.length; r++) {
              const cand: RoutePlanItem = plan.routes[r]
              const candRemaining: number = RouteService.countRemainingActiveOnRoute(cand.polyline, pool)
              const candClear: number = RouteService.nearestCameraDistanceMOnPolyline(cand.polyline, pool)
              logi('avoid refine [' + spec.value + '] ' + refine + ' side ' + (side === 0 ? 'L' : 'R')
                + (spread ? ' spread' : ' bump') + ' angle ' + anglesDeg[a] + '° route[' + r
                + ']: remaining ' + candRemaining + ' (best ' + bestRemaining
                + '), clear=' + Math.round(candClear) + 'm (need ' + spec.minClearM
                + '), waypoints=' + s.waypoints.length)
              // 归零后还要比净空：同样"0 处"，净空更大的那条才算更安全（模式的意义就在这里）
              const better: boolean = candRemaining < bestRemaining ||
                (candRemaining === 0 && bestRemaining === 0 && candClear > bestClear)
              if (better) {
                bestRemaining = candRemaining
                bestActiveCount = RouteService.activeCountOnPolyline(cand.polyline, pool)
                bestClear = candClear
                bestRoute = cand
                improvedThisRound = true
                // 拷贝一份：s.waypoints 是本轮临时对象，下一轮可能复用/改写
                bestWaypoints = s.waypoints.slice()
              }
            }
          }
        }
      }
      // 一整轮下来剩余簇数毫无进展：说明这个基准再怎么加途经点都压不下去，别白跑剩下的轮
      if (!improvedThisRound) {
        logi('avoid refine stop: no progress at round ' + refine + ', remaining=' + bestRemaining)
        break
      }
    }

    // 【串联绕行】前面所有阶段都有一处共同限制：同一次布点里所有途经点共用
    // 一个 side（全左或全右）。可多段路线各段需要的偏移侧经常相反——
    // 实测「育知路向南 → 同成街向西 → 育知西路向北 → 回南北路向东」这条能
    // 完全避开的路线，育知路那段要往西偏、同成街那段要往南偏，整批布点
    // 必然有一半落在错误一侧，两轮（鼓包/走廊）跑完都归不了零。
    //
    // 这里换一种滚法：每步只看"当前路线上还剩哪一簇"，单独给这一簇试左右两侧，
    // 谁的净空好就用谁，立刻重规划，再用新路线去找下一簇。
    // 相当于让算法自己"一段一段换路"，而不是一次性把所有偏移量算死。
    if (!searchSatisfied()) {
      for (let step = 1; step <= AVOID_CHAIN_MAX_STEPS; step++) {
        if (searchSatisfied() || usableStrategies >= AVOID_REFINE_MAX_PLANS + AVOID_CHAIN_MAX_PLANS) {
          break
        }
        // 再串一个就超 navi 的途经点上限了（push 前先判，不能等 push 完再发现）
        if (bestWaypoints.length + 1 > AVOID_WAYPOINT_LIMIT) {
          break
        }
        // 每步都基于"当前最优路线"重新找簇：上一步绕出来的新路线上，
        // 原来那一簇可能已经消失，硬套旧弧长会去绕一段根本不存在的位置
        const curHits: Array<RouteHit> = RouteService.collectHits(bestRoute, pool,
          ROUTE_CAMERA_THRESHOLD_M)
        if (curHits.length === 0) {
          break
        }
        // 取第一个簇（按弧长最早）：先解决上路就先撞到的那一段，
        // 顺序推进比"挑最大的簇"更稳定，也更容易让 navi 的途经点形成顺路。
        // 簇边界同样交给 RiskAnalyzer，不再用固定 2500 米切。
        const curClusters: Array<RiskCluster> = analyzeRiskClusters(curHits)
        const groupHits: Array<RouteHit> = curClusters[0].hits
        const anchorHit: RouteHit = groupHits[Math.floor(groupHits.length / 2)]
        // 该簇左右两侧各试一次，取净空更好的那侧
        let pickSide: number = 0
        let pickCand: mapCommon.LatLng | null = null
        let pickClear: number = -1
        for (let sd = 0; sd < 2; sd++) {
          const sideValue: number = sd === 0 ? 1 : -1
          const cand: mapCommon.LatLng | null = RouteService.buildSingleDetour(
            anchorHit, sideValue, pool, origin, destination, spec)
          if (cand === null) {
            continue
          }
          const clear: number = RouteService.nearestCameraDistanceM(cand, pool)
          // 离已有途经点太近会让 navi 报"途经点过近"，这一侧直接不用
          let tooClose: boolean = false
          for (let w = 0; w < bestWaypoints.length; w++) {
            if (distanceBetweenM(cand, bestWaypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              tooClose = true
              break
            }
          }
          if (tooClose) {
            continue
          }
          if (clear > pickClear) {
            pickClear = clear
            pickCand = cand
            pickSide = sideValue
          }
        }
        if (pickCand === null) {
          logi('avoid chain step ' + step + ': no candidate on either side, stop')
          break
        }
        const nextWaypoints: Array<mapCommon.LatLng> = bestWaypoints.slice()
        nextWaypoints.push(pickCand)
        const plan: RoutePlanResult = await this.planDrivingRoute(
          context, origin, destination, nextWaypoints)
        if (!plan.serviceOk || plan.routes.length === 0) {
          logi('avoid chain step ' + step + ': re-plan failed: ' + plan.message)
          break
        }
        usableStrategies++
        let progressed: boolean = false
        for (let r = 0; r < plan.routes.length; r++) {
          const cand: RoutePlanItem = plan.routes[r]
          const candRemaining: number = RouteService.countRemainingActiveOnRoute(cand.polyline, pool)
          const candClear: number = RouteService.nearestCameraDistanceMOnPolyline(cand.polyline, pool)
          logi('avoid chain step ' + step + ' side ' + (pickSide > 0 ? 'L' : 'R')
            + ' route[' + r + ']: remaining ' + candRemaining + ' (best ' + bestRemaining
            + '), clear=' + Math.round(candClear) + 'm, wptClear=' + Math.round(pickClear)
            + 'm, waypoints=' + nextWaypoints.length)
          if (candRemaining < bestRemaining ||
            (candRemaining === 0 && bestRemaining === 0 && candClear > bestClear)) {
            bestRemaining = candRemaining
            bestActiveCount = RouteService.activeCountOnPolyline(cand.polyline, pool)
            bestClear = candClear
            bestRoute = cand
            bestWaypoints = nextWaypoints.slice()
            progressed = true
          }
        }
        if (!progressed) {
          logi('avoid chain step ' + step + ': no improvement, stop')
          break
        }
      }
    }

    const baseDurationS: number = base.durationSeconds
    // 交付判据用 150 米口径（和界面"途经 N 点"、红圈完全同口径）：
    // bestRemaining 每轮候选比较时就已按该口径维护，这里直接用它。
    // 曾经用 AVOID_SCORE_THRESHOLD_M（170 米）判"能否交付"，于是出现
    // "150~170 米这一圈剩下的点位不算数"——界面按 150 米照样标红圈，
    // 却报"规划成功 / 避开 N 处"，用户看到的就是"明明没避开还说成功"。
    //
    // 模式净空是第二个必要条件：整条路线离最近在拍点位还要 ≥ spec.minClearM。
    // 安全模式 300 / 常规 180 / 激进 80——三种模式都要求"路线安全"，
    // 只是安全的尺度不同，所以任何一档都不允许"贴着点位走"冒充成功。
    //
    // 注意 bestClear 只在"候选被接受"时更新，而接受条件里有一条是
    // "归零后净空更大"。因此若最终 bestRemaining === 0 但 bestClear 偏低，
    // 说明确实没找到更远的干净路线——如实报失败，让用户换更激进/更宽松的模式或换时段。
    // 这里对当前最优路线重新算一次净空，防止上面的增量维护与真实值漂移。
    const deliveredClear: number = RouteService.nearestCameraDistanceMOnPolyline(
      bestRoute.polyline, pool)
    if (bestRoute === base || bestRemaining > 0 || deliveredClear < spec.minClearM) {
      const clearShort: boolean = bestRemaining === 0 && deliveredClear < spec.minClearM
      logi('avoid plan [' + spec.value + '] failed: remaining ' + bestRemaining
        + (clearShort ? ', clear ' + Math.round(deliveredClear) + 'm < need '
          + spec.minClearM + 'm' : '')
        + ' active cameras (base ' + baseActiveCount + ', best attempt ' + bestActiveCount
        + ' by wider threshold, strategies=' + totalStrategies + ', usable=' + usableStrategies
        + '), ' + (Date.now() - t0) + 'ms')
      return {
        route: null,
        evaluatedRoute: bestRoute,
        success: false,
        baseActiveCount: baseActiveCount,
        routeActiveCount: bestRemaining,
        waypoints: [],
        failedClusters: RouteService.collectFailedClusters(
          bestRoute === base ? base : bestRoute, pool),
        mode: spec.value,
        minClearM: deliveredClear,
        requiredClearM: spec.minClearM
      }
    }
    // 徽标口径与红圈、交付判据保持一致：只统计"拍向与行进方向不冲突"的在拍点位
    bestRoute.cameraCount = RouteService.countRemainingActiveOnRoute(bestRoute.polyline, pool)
    bestRoute.isAvoiding = true
    bestRoute.avoidFailed = false
    bestRoute.avoidedCount = baseActiveCount - bestRemaining
    bestRoute.remainingActiveCameras = 0
    const success: boolean = true
    logi('avoid plan [' + spec.value + '] done: success=' + success + ', active cameras '
      + baseActiveCount + ' -> ' + bestActiveCount + ', clear=' + Math.round(deliveredClear)
      + 'm, waypoints=' + bestWaypoints.length + ', +'
      + Math.round(bestRoute.durationSeconds - baseDurationS) + 's, ' + (Date.now() - t0) + 'ms')
    return {
      route: bestRoute,
      evaluatedRoute: bestRoute,
      success: success,
      baseActiveCount: baseActiveCount,
      routeActiveCount: bestRemaining,
      waypoints: bestWaypoints,
      failedClusters: [],
      mode: spec.value,
      minClearM: deliveredClear,
      requiredClearM: spec.minClearM
    }
  }

  /**
   * 候选优劣判定：在拍点位更少者胜；持平看时长（含超预算惩罚）。
   * 只有"在拍点位严格更少"才可能压过一条超预算的慢路线——优先真避开，
   * 其次才是快；超预算的候选不参与"持平看时长"的竞争。
   */
  private static isBetterCandidate(active: number, cand: RoutePlanItem,
    fewerActive: boolean, tieActive: boolean, best: RoutePlanItem, slower: boolean): boolean {
    if (fewerActive) {
      return true
    }
    if (!tieActive || slower) {
      return false
    }
    const tieLimitS: number = best.durationSeconds * AVOID_TIE_DURATION_FACTOR + 120
    return cand.durationSeconds <= tieLimitS && cand.durationSeconds < best.durationSeconds
  }

  /**
   * 折线 radiusM 范围内、与行进方向相关的在拍点位数。
   * 【为什么按方向过滤】与红圈、交付判据必须同一口径：只看距离不看拍向的话，
   * 背对镜头（拍不到）的点位仍会把结果判成"没避开"，出现"红圈没画却报失败"的自相矛盾。
   */
  private static relevantActiveCount(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>, radiusM: number): number {
    return RouteService.activeHitsOnPolyline(polyline, pool, radiusM).length
  }

  /** 折线 170 米范围内相关的在拍点位数（搜索用宽松口径：决定候选往哪找，不用于判成功） */
  private static activeCountOnPolyline(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>): number {
    return RouteService.relevantActiveCount(polyline, pool, AVOID_SCORE_THRESHOLD_M)
  }

  /**
   * 路线自身上还剩几处相关的在拍点位（150 米口径）。
   * 这是唯一的交付判据：与界面"途经 N 点"徽标、失败红圈完全同口径。
   */
  static countRemainingActiveOnRoute(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>): number {
    return RouteService.relevantActiveCount(polyline, pool, ROUTE_CAMERA_THRESHOLD_M)
  }

  /**
   * 整条路线离最近一个"相关"在拍点位的最小距离（米）——即"路线净空"。
   * 这是规划模式的度量口径：安全模式要求 ≥300 米、常规 ≥180、激进 ≥80。
   * 用 AVOID_CLEAR_MAX_RADIUS_M（比任何模式的 minClearM 都大）当匹配半径，
   * 保证"净空不够"能如实算出来；连这个半径内都没有相关点位时返回极大值。
   * 拍向无关的点位不参与净空：它不会被拍到，不该逼着算法把路线推得更远。
   */
  static nearestCameraDistanceMOnPolyline(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>): number {
    if (polyline.length < 2) {
      return Number.MAX_VALUE
    }
    let min: number = Number.MAX_VALUE
    for (let i = 0; i < pool.length; i++) {
      const aligned: mapCommon.LatLng | null = pool[i].aligned
      if (aligned === null) {
        continue
      }
      const status: CameraPointStatus | undefined = pool[i].data.pointStatus
      if (status !== undefined && status === CameraPointStatus.INACTIVE) {
        continue
      }
      // 一次投影同时得到"距离"和"行进方向"，不用先算距离再算一遍
      const hit: RouteHit | null = RouteService.closestOnPolyline(aligned, polyline)
      if (hit === null || hit.cameraOffsetM >= min) {
        continue
      }
      // 距离更近，但要先确认这台设备拍不拍这个方向：
      // 背对镜头的点位拍不到，不该逼着算法把路线推得更远
      if (!RouteService.isDirectionRelevant(pool[i].data.captureDirection,
        hit.dirEast, hit.dirNorth)) {
        continue
      }
      min = hit.cameraOffsetM
    }
    return min
  }

  /** 折线 radiusM 范围内相关的在拍点位命中（弧长升序） */
  private static activeHitsOnPolyline(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>, radiusM: number): Array<RouteHit> {
    return RouteService.collectHits(RouteService.wrapPolyline(polyline), pool, radiusM)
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
   * 判定口径（2026-11-04 用户确认）：
   *   - 同向 + 斜角算相关：行进方向与拍向夹角 ≤ TURN_IRRELEVANT_DEG；
   *   - 只排除反向：夹角大于该值（明显背对镜头）不算威胁；
   *   - 拍向缺失（解析不出）一律算相关：宁可不漏；
   *   - "双向"不看方向，只看距离。
   */
  private static collectHits(route: RoutePlanItem, pool: Array<CameraCandidate>,
    radiusM: number): Array<RouteHit> {
    const hits: Array<RouteHit> = []
    const matched: Array<MatchedCamera> = RouteService.matchCamerasOnRoute(
      route.polyline, pool, radiusM)
    for (let i = 0; i < matched.length; i++) {
      const status: CameraPointStatus | undefined = matched[i].data.pointStatus
      if (status !== undefined && status === CameraPointStatus.INACTIVE) {
        continue
      }
      const hit: RouteHit | null = RouteService.closestOnPolyline(
        matched[i].alignedPosition, route.polyline,
        matched[i].alignedPosition, matched[i].distanceMeters,
        matched[i].data.captureDirection)
      if (hit === null) {
        continue
      }
      if (!RouteService.isDirectionRelevant(hit.captureDirection, hit.dirEast, hit.dirNorth)) {
        continue
      }
      hits.push(hit)
    }
    hits.sort((x: RouteHit, y: RouteHit): number => x.arclenM - y.arclenM)
    return hits
  }

  /**
   * 单个点位相对某条路线是否"背向"（拍不到本行程方向）。
   * 供界面清单标注使用：清单列全部范围内设备，但要让用户看出哪些其实不会被拍。
   * 拍向缺失或"双向"（含南北双向/东西双向等写法）一律返回 false，按相关处理。
   */
  static isCameraFacingAway(polyline: Array<mapCommon.LatLng>,
    camera: mapCommon.LatLng, direction: string | undefined): boolean {
    if (direction === undefined || direction.length === 0
      || direction.indexOf('双向') >= 0) {
      return false
    }
    const hit: RouteHit | null = RouteService.closestOnPolyline(camera, polyline)
    if (hit === null) {
      return false
    }
    return !RouteService.isDirectionRelevant(direction, hit.dirEast, hit.dirNorth)
  }

  /**
   * 拍向与行进方向是否冲突（true = 这台设备可能拍到，要计入；false = 无关，不计入）。
   * 拍向缺失或"双向"时保守返回 true。
   * 夹角用向量点积算：拍向单位向量 · 行进方向单位向量 < cos(TURN_IRRELEVANT_DEG) 即视为背对。
   *
   * 双向按"含双向"判，不认精确值：数据源里双向有四种写法
   * （南北双向 277 / 东西双向 244 / 双向 83 / 西北双向 1），
   * 只匹配 '双向' 会让前三种掉进下面的 split('向') 分支——南北双向 还能歪打正着
   * 算成"南向北"，东西双向 却会因为前段两字是方位字而算出错误向量，
   * 西北双向 更是直接得到非法向量。双向点位本来就该只看距离，一律短路返回 true。
   */
  static isDirectionRelevant(direction: string | undefined,
    dirEast: number, dirNorth: number): boolean {
    if (direction === undefined || direction.length === 0) {
      return true
    }
    if (direction.indexOf('双向') >= 0 || direction.indexOf('均能拍到') >= 0) {
      return true
    }
    const seg: Array<string> = direction.split('向')
    if (seg.length !== 2) {
      return true
    }
    const vec: Array<number> = RouteService.bearingVector(seg[0], seg[1])
    if (vec.length !== 2) {
      return true
    }
    const dot: number = vec[0] * dirEast + vec[1] * dirNorth
    return dot > TURN_IRRELEVANT_COS
  }

  /**
   * 方位词对 → 单位向量（东分量, 北分量）。
   * 支持单字（北向南）与复合方位（东南向西北）：复合方位两字各占一半。
   */
  private static bearingVector(from: string, to: string): Array<number> {
    const a: Array<number> = RouteService.directionVector(from)
    const b: Array<number> = RouteService.directionVector(to)
    if (a.length !== 2 || b.length !== 2) {
      return []
    }
    let ex: number = b[0] - a[0]
    let ny: number = b[1] - a[1]
    const len: number = Math.sqrt(ex * ex + ny * ny)
    if (len === 0) {
      return []
    }
    return [ex / len, ny / len]
  }

  /** 单个方位（1~2 字）→ 单位方向向量（未归一，复合方位两字取平均） */
  private static directionVector(token: string): Array<number> {
    let ex: number = 0
    let ny: number = 0
    let n: number = 0
    for (let i = 0; i < token.length; i++) {
      const c: string = token.charAt(i)
      if (c === '东') {
        ex += 1
      } else if (c === '西') {
        ex -= 1
      } else if (c === '北') {
        ny += 1
      } else if (c === '南') {
        ny -= 1
      } else {
        return []
      }
      n++
    }
    if (n === 0) {
      return []
    }
    return [ex / n, ny / n]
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
    return RouteService.collectFailedClustersOnPolyline(route.polyline, pool)
  }

  /**
   * 同上，但直接收折线。页面在"没有拿到失败簇"时可以按当前路线兜底取一次，
   * 保证报失败时地图上一定有圈，不会出现"说失败了但什么都没标"。
   */
  static collectFailedClustersOnPolyline(polyline: Array<mapCommon.LatLng>,
    pool: Array<CameraCandidate>): Array<AvoidFailedCluster> {
    const route: RoutePlanItem = RouteService.wrapPolyline(polyline)
    const hits: Array<RouteHit> = RouteService.activeHitsOnRoute(route, pool)
    const all: Array<AvoidFailedCluster> = []
    for (let i = 0; i < hits.length; i++) {
      const radiusM: number = Math.min(AVOID_FAIL_CIRCLE_MAX_M,
        Math.max(AVOID_FAIL_CIRCLE_MIN_M, hits[i].cameraOffsetM + AVOID_FAIL_CIRCLE_PAD_M))
      all.push({
        center: hits[i].camera,
        cameraCount: 1,
        radiusM: radiusM
      })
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
   * 距起终点 <AVOID_MIN_END_DIST_M 的途经点跳过（防 navi 起终点过近报错）；
   * 途经点之间只需 ≥AVOID_MIN_WAYPOINT_GAP_M（原来复用 800 米，城区会把同簇
   * 相邻途经点全过滤掉）。已有 + 新增途经点总数不超过 navi 上限（5 个）。
   *
   * spread=false（"鼓包"）：每簇只在簇中心（弧长中位）放一个途经点。
   * spread=true（"平行走廊"）：沿簇跨度按 ~AVOID_GROUP_SPACING_M 铺开多个
   * 同侧途经点（每簇 ≤AVOID_MAX_WAYPOINTS_PER_GROUP 个，锚点取簇内距等分
   * 弧长最近的命中），把路线整段压到平行走廊上，而不是单点绕出又绕回。
   * angleDeg：偏移方向相对"正垂直"的倾角（度），正值朝行进方向倾斜、负值朝后方。
   * 垂直方向落不到路网（小区/公园/水面）时靠它换方向，由上层按角度档扫描。
   */
  private static buildDetourWaypoints(route: RoutePlanItem, pool: Array<CameraCandidate>,
    origin: mapCommon.LatLng, destination: mapCommon.LatLng, side: number,
    existingWaypoints: Array<mapCommon.LatLng>, spread: boolean,
    angleDeg: number, spec: RouteModeSpec): AvoidStrategy {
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
    for (let g = 0; g < groups.length && waypoints.length < maxNew; g++) {
      const group: AvoidGroup = groups[g]
      const spanM: number = group.hits[group.hits.length - 1].arclenM - group.hits[0].arclenM
      let count: number = 1
      if (spread) {
        count = Math.ceil(spanM / AVOID_GROUP_SPACING_M) + 1
        if (count > AVOID_MAX_WAYPOINTS_PER_GROUP) {
          count = AVOID_MAX_WAYPOINTS_PER_GROUP
        }
      } else if (spanM > AVOID_BUMP_GROUP_SPACING_M) {
        // 鼓包也铺开：跨度超过该阈值的簇拆成多个锚点，否则中间那一段压不住
        count = Math.ceil(spanM / AVOID_BUMP_GROUP_SPACING_M) + 1
        if (count > AVOID_MAX_WAYPOINTS_PER_GROUP) {
          count = AVOID_MAX_WAYPOINTS_PER_GROUP
        }
      }
      let groupWaypoints: number = 0
      for (let k = 0; k < count && waypoints.length < maxNew; k++) {
        // 锚点：鼓包模式默认取簇中心（弧长中位）；沿簇铺开时按等分弧长取最近命中。
        // 【鼓包为什么会失败】一簇只放一个途经点，navi 只保证"经过这个点"，
        // 集合点前后的路段依然从原路线走——簇跨度 2 公里、点位散在两头时，
        // 单点绕出又绕回，两头照样撞点，永远不可能把整条线压到 0 处。
        // 所以鼓包模式在簇跨度过长时也拆成多个锚点（AVOID_BUMP_GROUP_SPACING_M）。
        let anchor: RouteHit = group.center
        if (count > 1) {
          const targetArclenM: number = group.hits[0].arclenM + spanM * k / (count - 1)
          anchor = RouteService.nearestHitByArclen(group.hits, targetArclenM)
        }
        // 指定侧的偏移方向（局部平面米制）：垂直分量 = (north, east) 侧向单位向量，
        // 沿路分量 = 行进方向单位向量；按 angleDeg 两者合成一个偏角。
        const northSign: number = side > 0 ? anchor.dirEast : -anchor.dirEast
        const eastSign: number = side > 0 ? -anchor.dirNorth : anchor.dirNorth
        const angleRad: number = angleDeg * DEG_TO_RAD
        const perpRatio: number = Math.cos(angleRad)
        const alongRatio: number = Math.sin(angleRad)
        // 偏移档与净空门槛都来自当前模式：安全模式绕得更远、要求途经点更干净，
        // 激进模式贴得更近。鼓包用 spec.offsetCandidates，走廊用 spec.corridorOffsets。
        const offsetCandidates: Array<number> = spread
          ? spec.corridorOffsets : spec.offsetCandidates
        // 【关键修正】不再"取净空最大的档"。原来无论哪个方向，都在 600/1000/1500/2200/3200/4500
        // 里挑"离摄像头最远"的那一档——于是只要某个方向 4.5 公里外有个空点，就选 4.5 公里，
        // 把一个本该 600 米的小绕行推到 4.5 公里外，navi 重规划出来是条绕城高速，
        // 沿途撞更多点位，永远归零不了。这是"明明能绕开却怎么都绕不开"的头号原因。
        // 现在按档位从小到大取"第一个净空够用（≥ spec.waypointClearM）"的档，
        // 都不够理想时只兜底到 spec.offsetMaxTryM 以内最小净空达标档，绝不越推越远。
        let bestCand: mapCommon.LatLng | null = null
        let bestClear: number = -1
        for (let d = 0; d < offsetCandidates.length; d++) {
          const dist: number = offsetCandidates[d]
          // 垂直分量 + 沿行进方向的分量（斜向模式两者合成一个偏角）
          const northM: number = dist * northSign * perpRatio + dist * anchor.dirNorth * alongRatio
          const eastM: number = dist * eastSign * perpRatio + dist * anchor.dirEast * alongRatio
          const cand: mapCommon.LatLng = RouteService.offsetLatLng(anchor.point, northM, eastM)
          const clear: number = RouteService.nearestCameraDistanceM(cand, pool)
          if (bestCand === null) {
            bestCand = cand
            bestClear = clear
          }
          if (clear >= (spread ? spec.corridorSoftClearM : spec.waypointClearM)) {
            // 该方向第一个"净空够用"的最近档即采用：越近越贴近原路线，越容易被 navi 落地
            bestCand = cand
            bestClear = clear
            break
          }
          // 没达标：只记下更"干净"的近距离档（上限 spec.offsetMaxTryM）
          if (dist <= spec.offsetMaxTryM && clear > bestClear) {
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
        const nearEnd: boolean = distanceBetweenM(bestCand, origin) < AVOID_MIN_END_DIST_M ||
          distanceBetweenM(bestCand, destination) < AVOID_MIN_END_DIST_M
        if (nearEnd) {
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
          continue
        }
        waypoints.push(bestCand)
        groupWaypoints++
        if (bestClear < minClear) {
          minClear = bestClear
        }
      }
      if (groupWaypoints > 0) {
        groupsWithWaypoint++
      }
    }
    // 近端候选（距起终点 <AVOID_MIN_END_DIST_M，防 navi 报"起终点过近"）：
    //   1) 远处一个都没布上 → 直接用最干净的那个，总比整条不绕好；
    //   2) 远处布上了，但近端还有更干净的点 → 补 1 个，把"从家门口出来那几百米"
    //      这段也压下去。这段恰恰是城区撞点最密的地方，整段放弃会让侧线净空
    //      怎么都上不去，上层永远判不达标。
    // 只补 1 个：近端途经点越多，navi 越容易把路线往起点方向拽，绕出无意义的折返。
    if (deferredNearEnd.length > 0) {
      const nearClear: Array<number> = []
      for (let n = 0; n < deferredNearEnd.length; n++) {
        nearClear.push(RouteService.nearestCameraDistanceM(deferredNearEnd[n], pool))
      }
      const nearCands: Array<mapCommon.LatLng> = deferredNearEnd.slice()
        .sort((x: mapCommon.LatLng, y: mapCommon.LatLng): number =>
          RouteService.nearestCameraDistanceM(y, pool) - RouteService.nearestCameraDistanceM(x, pool))
      if (waypoints.length === 0) {
        const pick: mapCommon.LatLng = nearCands[0]
        waypoints.push(pick)
        minClear = RouteService.nearestCameraDistanceM(pick, pool)
        groupsWithWaypoint = 1
        logi('avoid build side ' + side + ': only near-end candidate available, using it')
      } else if (waypoints.length < maxNew
        && nearClear[0] > (minClear === Number.MAX_VALUE ? -1 : minClear)) {
        for (let n = 0; n < nearCands.length; n++) {
          let tooClose: boolean = false
          for (let w = 0; w < existingWaypoints.length; w++) {
            if (distanceBetweenM(nearCands[n], existingWaypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              tooClose = true
              break
            }
          }
          for (let w = 0; w < waypoints.length && !tooClose; w++) {
            if (distanceBetweenM(nearCands[n], waypoints[w]) < AVOID_MIN_WAYPOINT_GAP_M) {
              tooClose = true
            }
          }
          if (tooClose) {
            continue
          }
          const clear: number = RouteService.nearestCameraDistanceM(nearCands[n], pool)
          const beforeClear: number = minClear
          waypoints.push(nearCands[n])
          if (clear < minClear) {
            minClear = clear
          }
          const shown: string = beforeClear >= Number.MAX_VALUE / 2
            ? 'none' : Math.round(beforeClear) + 'm'
          logi('avoid build side ' + side + ': added near-end waypoint, clear='
            + Math.round(clear) + 'm (side min was ' + shown + ')')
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
   * 与 buildDetourWaypoints 的区别：只处理一个点、不聚类、不管间距去重，
   * 由调用方逐簇调用、每次只负责把当前这一簇推离路线。
   *
   * 偏移档取 spec.offsetCandidates，在"距起终点 ≥800 米"的档里挑净空最大的；
   * 所有档都落在 800 米内时，退回离起终点最远的那档（城区起点段本来就该绕，
   * 整簇放弃反而绕不开）。返回 null 表示该侧一个坐标都造不出来。
   */
  private static buildSingleDetour(anchor: RouteHit, side: number,
    pool: Array<CameraCandidate>, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, spec: RouteModeSpec): mapCommon.LatLng | null {
    const northSign: number = side > 0 ? anchor.dirEast : -anchor.dirEast
    const eastSign: number = side > 0 ? -anchor.dirNorth : anchor.dirNorth
    // 起终点 800 米内 navi 容易报"起终点过近"。这里不直接判死——城区起点段
    // 恰恰是最该绕的一段（这簇本来就在起点附近，放弃等于整簇不管）。
    // 改为：优先取 800 米外的档；各档都在 800 米内时，退回离起终点最远的那档。
    let safeCand: mapCommon.LatLng | null = null
    let safeClear: number = -1
    let fallbackCand: mapCommon.LatLng | null = null
    let fallbackScore: number = -1
    for (let d = 0; d < spec.offsetCandidates.length; d++) {
      const dist: number = spec.offsetCandidates[d]
      const cand: mapCommon.LatLng = RouteService.offsetLatLng(
        anchor.point, dist * northSign, dist * eastSign)
      const clear: number = RouteService.nearestCameraDistanceM(cand, pool)
      const endM: number = Math.min(distanceBetweenM(cand, origin),
        distanceBetweenM(cand, destination))
      if (endM >= AVOID_MIN_END_DIST_M) {
        if (safeCand === null || clear > safeClear) {
          safeCand = cand
          safeClear = clear
        }
        continue
      }
      // 全在保护区里时，取"离起终点最远"的那档（最不容易触发 navi 报错）
      if (endM > fallbackScore) {
        fallbackScore = endM
        fallbackCand = cand
      }
    }
    if (safeCand !== null) {
      return safeCand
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
   * 折线上距 p 最近的点：命中位置、从起点起的近似弧长、命中段行进方向单位向量（局部平面米制投影）。
   * camera/offsetM/direction 由调用方带入（p 就是摄像头本体时），用于红圈半径与拍向判定；
   * 不传则视为"纯几何投影"（内部调用只关心点与弧长的场景）。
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
    let arclen: number = 0
    let best: RouteHit | null = null
    let bestDist2: number = Number.MAX_VALUE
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
      if (dist2 < bestDist2) {
        bestDist2 = dist2
        best = {
          point: {
            latitude: p.latitude + cy / kLat,
            longitude: p.longitude + cx / kLon
          },
          arclenM: arclen + t * Math.sqrt(len2),
          dirEast: dx / Math.sqrt(len2),
          dirNorth: dy / Math.sqrt(len2),
          camera: camLatLng,
          // 调用方没给偏移量时用本次投影距离（p 就是摄像头本体的情况）
          cameraOffsetM: camOffset >= 0 ? camOffset : Math.sqrt(dist2),
          captureDirection: direction
        }
      }
      arclen += Math.sqrt(len2)
    }
    return best
  }

  /** 基准点向北/东偏移指定米数后的坐标（局部平面近似，小范围有效） */
  private static offsetLatLng(base: mapCommon.LatLng, northM: number, eastM: number): mapCommon.LatLng {
    const cosLat: number = Math.cos(base.latitude * DEG_TO_RAD)
    return {
      latitude: base.latitude + northM / (DEG_TO_RAD * EARTH_RADIUS_M),
      longitude: base.longitude + eastM / (cosLat * DEG_TO_RAD * EARTH_RADIUS_M)
    }
  }

  /** 候选点距全部在拍点位（已对齐，停拍不计）的最近距离（米） */
  private static nearestCameraDistanceM(cand: mapCommon.LatLng, pool: Array<CameraCandidate>): number {
    let min: number = Number.MAX_VALUE
    for (let i = 0; i < pool.length; i++) {
      const aligned: mapCommon.LatLng | null = pool[i].aligned
      if (aligned === null) {
        continue
      }
      const status: CameraPointStatus | undefined = pool[i].data.pointStatus
      if (status !== undefined && status === CameraPointStatus.INACTIVE) {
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
