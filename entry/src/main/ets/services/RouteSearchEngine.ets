/**
 * 京行 - 路网图搜索（A* + Yen K-最短路径）
 *
 * 【职责】在 RoadNetworkEngine 建的局部有向路网上，找 K 条"综合代价最低"的路线。
 *
 * 【为什么用 A* 而不是 Dijkstra】A* 用直线距离做启发，方向性明确，
 * 城区几万个顶点上图搜索通常只展开几百个节点；Dijkstra 会均匀铺开，
 * 同样的图要展开十倍以上的节点。启发函数用欧氏直线距离，是可采纳的
 * （永远不高估真实代价），因此 A* 得到的仍是精确最优解，不是近似解。
 *
 * 【为什么用 Yen 而不是 k-最短的 Eppstein】Yen 算法思路简单（偏离点 + 候选集），
 * 代码量小、易验证；Eppstein 快但实现复杂，一个索引写错就静默出错。
 * 本场景 K ≤ 5、图只有几万条边，Yen 的性能完全够。
 *
 * 【代价函数 g(n) = D(n) + T(n) + C(n) + R(n)】
 *   D(n) 里程代价：按"每米多少分"折算
 *   T(n) 时间代价：按"每秒多少分"折算，边的速度取所属源路线的真实均速
 *   C(n) 摄像头风险代价：四项叠加（穿透深度² + 接近 + 贴身 + 拍向对齐），
 *        让算法在**搜索阶段**就往绕开摄像头的方向走，而不是先求最短路再校验
 *   R(n) 转向惩罚：掉头重罚，左转轻罚（路口等待成本）
 * 四者单位统一为"代价分"，可相加比较。
 *
 * 【风险代价的分工】
 *   搜索（按边）：riskCostOfEdge —— 四项叠加 × 曝光折算，提供局部梯度；
 *   排序（按整条折线）：riskCostOfPath —— 每个点位只计一次，不受边切分影响。
 * 两处共用同一个 cameraRiskCost 公式，只是加权方式不同，避免"搜索时算一个价、
 * 排序时算另一个价"导致候选排序与搜索方向相反。
 *
 * 【三种避让强度，按"禁多少"分级】
 *   ① 软避让（默认）：经过摄像头不是"禁止"，而是"很贵"。
 *      城区路网稀疏，全禁很容易变成"无解"，软避让总能给出"最少经过几个"的最好答案。
 *   ② 定向禁行（bannedCameraIds）：只把**指定几个点位**设成禁区，其余点位照旧算软代价。
 *      这是"已经知道还剩哪几个点位没避开"时最有效的强度——禁的范围小，解空间大，
 *      搜出来的路线往往只比原路线多走一两百米。
 *   ③ 全局硬约束（hardAvoid）：所有风险边一律判死。
 *      只在"用户明确要求绝不能经过任何点位"时用；城区里它多数时候直接无解。
 */

import { mapCommon } from '@kit.MapKit'
import { RoadEdge, RoadNetworkEngine, RoadNode } from './RoadNetworkEngine'
import { pointToSegmentDistanceM } from './RouteGeometry'
import { CameraDirectionEngine } from './CameraDirectionEngine'
import { CameraCandidate } from './RouteService'
import { CameraSpatialEngine } from './CameraSpatialEngine'
import { LearningProfile, LearnedRiskArea } from './RouteLearningService'
import { yieldToUiIfDue } from '../utils/CoopYield'

/**
 * 里程代价权重（分/米）。
 * 取 1：里程是基准单位。1 米 = 1 分，让数字直观——日志里看到的代价约等于"米数"。
 */
const COST_PER_M: number = 1
/**
 * 时间代价权重（分/秒）。
 *
 * 取 0.35 的含义：多花 1 秒，等价于多走 0.35 米。
 * 城区 30km/h（8.3m/s）时，1 秒走 8.3 米却只值 3.5 分——
 * 也就是说算法宁可"多等几个红绿灯"，也不愿"多绕一段远路"。
 * 这是刻意的：用户的真实诉求是"别经过摄像头"，而不是"最快"；
 * 把时间权重压低，绕行方案才不会被时间惩罚扼杀。
 */
const COST_PER_S: number = 0.35
/**
 * 摄像头风险的基础权重（分/点）。
 *
 * 【为什么从 900 提到 1500】按旧值算，绕行 1 公里避开 1 个点位的账是：
 *   绕行代价 ≈ 1000（长度×1）+ 十几（时长×0.35）≈ 1016
 *   避开收益 = 900
 * 1016 > 900 → **不划算，算法选择不绕**。这正是用户反馈"明明能绕开却不绕"
 * 的数学原因：要绕 1 公里得同时避开 2 个以上点位才够本。
 * 提到 1500 后，绕 1 公里避开 1 个点位变成划算（1500 > 1016），
 * 但绕 2 公里（约 2016）仍不划算——保留"绕路可以，但别离谱"的上界。
 * 若仍嫌绕得太远，往下调到 1200 即可；嫌不绕，往上加。
 */
const COST_PER_CAMERA_HIT: number = 1500
/**
 * 接近摄像头的惩罚系数（分/米）。
 *
 * 取 4：在 150 米风险区边缘，接近惩罚约 4×150 = 600 分，约为单点位满额 1500 分的四成；
 * 距离越近，这项按 (1 - d/r) 线性累加，与下面的穿透深度二次项叠在一起，
 * 形成"越靠近越贵"的连续梯度。只靠穿透深度二次项时，140~150 米这一段
 * 代价几乎是平的，算法没有动力把"擦边 145 米"改成"绕到 200 米外"。
 */
const COST_NEAR_CAMERA_PER_M: number = 4
/**
 * 过近惩罚系数（分）：横向距离进入"贴身区"后的额外固定惩罚。
 *
 * 取 500：贴身区（RISK_RADIUS_M × NEAR_BAND_RATIO = 45 米内）压在镜头正下方，
 * 现实中必被拍、且往往连变道都来不及。单靠深度曲线在 d=45 米时只罚
 * 1500×(0.7)² ≈ 735 分，还不到"少绕 500 米"的量级，算法会选贴身而过。
 * 加这 500 分把贴身区的总代价顶到 1100 分以上，让"贴身"与"绕开"彻底拉开。
 */
const COST_TOO_CLOSE_PENALTY: number = 500
/** 贴身区占风险半径的比例：45/150 = 0.3，约等于两条车道的横向容差 */
const NEAR_BAND_RATIO: number = 0.3
/**
 * 正对拍向的惩罚系数（分）：夹角越接近正对，罚得越重。
 *
 * 取 400：夹角 0°（正对）额外罚满 400，60°（锥角边缘）罚 0。
 * d=100 米时正对约 767 分、60° 斜擦约 367 分——同一距离下差 2 倍出头，
 * 算法因此有"从侧面斜切过去"的偏好，而不是无差别回避。
 * （这个差值随距离缩小而收窄，它调的是偏好，不是命中判定。）
 */
const COST_FACING_ALIGN_PENALTY: number = 400
/** 单条边的风险代价上限（分）：防止一个点位被长边多次计入把代价拉爆。
 *  随 COST_PER_CAMERA_HIT 同步放大（1.8 倍关系）：单边最多叠到"一个半点位"的量级，
 *  再多就交给按整条路径的排序口径去判，不在边级别无限累加。 */
const COST_RISK_EDGE_CAP: number = 2700
/** 整条路径的风险代价上限（分）：路径可经过多个点位，封顶值应高于单边封顶。
 *  取 8 个点位的量级，防止极端绕圈（几十个点位）把代价拉爆，但不压低正常的多点位累加 */
const COST_RISK_PATH_CAP: number = COST_PER_CAMERA_HIT * 8
/** 用户曾成功避开区域的软代价满额（分/区）。
 *  实际还要乘学习权重（单案例 0.12）与距离梯度，因此只是轻微引导，
 *  不会压过真实摄像头风险，也不会把历史经验当成永久禁行区。 */
const COST_LEARNED_AREA: number = 900
/** 风险区影响半径（米）：搜索阶段做空间粗筛 + 软代价梯度的宽度。
 *  【这是"往哪绕"的引导半径，不是"会不会被拍"的判定半径】取 150 是为了让软代价
 *  在很远处就有梯度（见 cameraRiskCost 的 ②③④），否则算法只会在 12 米边缘打转。
 *  硬封锁**不能**用它——见 HARD_BLOCK_RADIUS_M。 */
const RISK_RADIUS_M: number = 150
/**
 * 硬封锁半径（米）：hardAvoid / 定向禁行把边判死时，判断"这条边被哪台设备封住"的范围。
 *
 * 【必须与判定口径同源，不能沿用 RISK_RADIUS_M=150】硬封锁是"这条边不许走"，
 * 它判的依据只能是"走这条边会不会被拍到"，也就是 CAPTURE_REACH_M=12。
 * 沿用 150 的后果是**封锁范围比判定宽 8 倍**：离设备 100 米、根本拍不到的辅路
 * 也被判死，于是图上 goalReachable=false、报"无解"，
 * 而实际上明明有干净的路。实测（14:43 育知路地铁站那条 2.2km）：
 * hits 1 -> 2、blocked 3 条路（育知东路4m / 育知路1m / 文华西路0.1m），
 * 三台设备 150 米圈连成片，把所有路封死，而它们的判定圈当时只有 18 米（现为 12 米）。
 *
 * 【为什么留一点余量（+2）】判定口径是"到设备的距离"，搜索是"边到设备的垂距"，
 * 两者在折线折点处有 1~2 米的离散误差；宁可多封 2 米，也不要放过真正会拍的边。
 */
const HARD_BLOCK_RADIUS_M: number = CameraDirectionEngine.captureReachM(undefined, 0) + 2
/**
 * 扇形在垂直于行进方向上的最大横向覆盖宽度（米）：12 × sin35° ≈ 6.88m。
 *
 * 【补的是哪一刀】搜索是边级 / 折线级判定，拿**几何垂足**当"车的位置"，而垂足恒在
 * 镜头正侧方（视野角 90°）。于是路侧 5~7 米的杆位——评估侧用扇形内入区点算，判命中；
 * 搜索侧被 facingAngleDeg 的第 ② 关判成"拍不到"直接放行。后果不只是少罚点钱：
 * 定向禁行与 hardAvoid 也在同一处 continue，"评估说要避开、搜索说拍不到"，
 * 变成禁了却不禁住的死循环。
 *
 * 【为什么横向阈值就够】直线轨迹与 35° 扇形的横向交点上限正是 12 × sin35°（切弦必交）：
 * 垂距在它以内，轨迹必然穿过扇形；超出它，直线与扇形几何相离，第 ② 关本来就该放行。
 * 比在 A* 内层求二次方程根（nearestZoneTOnSegment）便宜——这里是每边每次都跑的热循环。
 *
 * 【顺带消掉 4.8m 的阶跃】压线圈 4.8m 以内走不到第 ② 关、以外立刻 90° 放行，
 * 代价从 2886 分直落 0。补上这段宽容度后 0→6.88m 连续单调；6.88m 外的归零是
 * 几何真边界（再远直线确实碰不到扇形，评估侧同样判不命中），不是断层。
 */
const SECTOR_LATERAL_REACH_M: number =
  CameraDirectionEngine.captureReachM(undefined, 0) *
  Math.sin(CameraDirectionEngine.SECTOR_HALF_ANGLE_LIMIT_DEG * Math.PI / 180)
/**
 * 估时长用的兜底速度（米/秒）。
 *
 * 30km/h ≈ 8.3m/s，取 8 与历史口径一致。只在图里取不到该边的源速度时使用：
 * 边的时长应当按"它所属源路线的真实平均速度"算，否则搜索阶段的时长
 * 与路径重算（computePathMetrics 用平均速度）口径不同，代价不可比。
 */
const FALLBACK_SPEED_MPS: number = 8
/** 掉头惩罚（分）：路网图上"沿原边反向走回去"等于掉头，现实中代价极高 */
const COST_U_TURN: number = 3000
/** 左转惩罚（分）：无保护左转的等待成本，相对掉头轻得多 */
const COST_TURN_LEFT: number = 60
/** 右转惩罚（分）：通常无需等灯 */
const COST_TURN_RIGHT: number = 15
/**
 * 转向判定角度阈值（度）：进出边方向夹角超过它才算"转弯"。
 * 取 35 度：路网折线在弯道上会被切成很多小段，每段之间本来就有几度到十几度的
 * 方向差，阈值太小会把每段都判成一一次转弯，转向代价把里程代价淹没。
 */
const TURN_ANGLE_DEG: number = 35
/**
 * 允许预热边风险代价的最大边数。超过则改为 A* 按需计算（见 prewarmEdgeRisk）。
 * 取 4000：4000 × 60µs ≈ 240ms，是"预热能赚回来"的上限；
 * 再大的图预热成本会超过它省下的重复计算。
 */
const PREWARM_MAX_EDGES: number = 4000

/** 搜索参数 */
export interface RouteSearchOptions {
  /**
   * 是否启用硬约束（经过风险区直接判死）。
   * 默认 false（软避让）。用户明确要求"严格避让"时才传 true。
   */
  hardAvoid: boolean
  edgeHit?: (from: mapCommon.LatLng, to: mapCommon.LatLng, name: string, camera: CameraCandidate) => boolean
  /**
   * 搜索节点上限：防止在大图上无解搜索吃掉几百毫秒。
   * 超出上限返回当前最优（不保证最优），日志会标注 truncated。
   */
  maxExpand: number
  /**
   * 定向禁行的点位 id（空数组 = 不禁）。
   *
   * 【与 hardAvoid 的区别】hardAvoid 是"所有点位都禁"，城区里绝大多数情况直接无解；
   * 这里只禁调用方点名的几个——典型用法是"这条候选还剩这 3 个点位没避开，
   * 把它们设成禁区再搜一次"。禁的范围小，路网还有腾挪空间，
   * 搜出来的路线通常只多走一两百米，而不是绕出三公里。
   *
   * 【为什么按 id 而不是按坐标】点位 id 是评估引擎与搜索器唯一共享的身份标识，
   * 评估说"命中了 A、B"，搜索就禁 A、B，两边不可能对不上。
   * 按坐标要处理浮点误差，还会因为池子里有近似重复点位而漏禁。
   */
  bannedCameraIds: Array<string>
  /**
   * 用户手动规避成功案例沉淀出的搜索偏好。
   * 只调整里程/时间倍率并增加轻量软风险，不参与命中判定，更不会直接判规划成功。
   */
  learning?: LearningProfile
}

/** 一次搜索的结果 */
export interface SearchResult {
  /** 找到的路径；无解为 null */
  path: GraphPathEx | null
  /** 实际展开的节点数（诊断） */
  expanded: number
  /** 是否因节点上限被截断（诊断） */
  truncated: boolean
  /** 这条路径付出的总代价（分） */
  cost: number
}

/** 图路径（带代价与边序） */
export interface GraphPathEx {
  /** 顶点序列 */
  nodes: Array<number>
  /** 边序列（长度 = nodes.length - 1） */
  edges: Array<number>
  /** 总里程（米） */
  lengthM: number
  /** 估算行驶时长（秒） */
  durationS: number
  /** 风险代价部分（分）：单独拿出来供"软避让程度"诊断 */
  riskCost: number
  /** 总代价（分） */
  totalCost: number
  /** 沿路径穿过的风险区 tag（去重，日志/红圈用） */
  hitTags: Array<string>
}

/** K 最短路径搜索的结果（含截断/展开数/原因） */
export interface RouteSearchResult {
  /** 找到的 K 条路径 */
  paths: Array<GraphPathEx>
  /** 是否有任一 A* 因节点上限被截断 */
  truncated: boolean
  /** 累计展开的节点数（诊断） */
  expandedNodes: number
  /** 搜索结果原因：no_path（无路径）/ partial（被截断）/ found（完整找到） */
  reason: string
}

/** A* 开放集里的一个待展开项 */
interface OpenItem {
  node: number
  /** 到达该节点的实际代价 */
  g: number
  /** g + 启发值 */
  f: number
  /** 到达该节点的前驱边（-1 = 起点） */
  viaEdge: number
  /** 前驱节点的前驱边（回溯完整路径用，-1 = 起点） */
  prevViaEdge: number
  /** 入堆序号：由 OpenHeap.push 赋值，f/g 完全相同时按先进先出取（见 OpenHeap.before） */
  seq: number
}

/**
 * A* 开放集：二叉最小堆。
 *
 * 【为什么必须换掉数组】旧实现每次取 f 最小项都线性扫一遍整个开放集，
 * 取完再 splice 搬移元素——单次 A* 是 O(展开数²)。maxExpand = 3000 时
 * 最坏百万级比较，一次规划里 Yen 又要跑 6~10 次 A*，合计几百毫秒到一两秒，
 * 这段时间主线程产不出帧，转圈图标就停住（用户反馈的"卡顿"）。
 * 换堆后同样展开量降到约 3.5 万次比较，是这条链路上收益最大的一刀。
 *
 * 【排序规则必须和线性扫描逐字一致】f 升序 → g 降序 → 入堆序号升序。
 * 第三条不能省：线性扫描在 f、g 完全相同时取的是数组里最早出现的那个
 * （先入先出），堆若不补这一条就变成"任意顺序"，候选路线的取舍会和旧版不一致。
 */
class OpenHeap {
  private readonly items: Array<OpenItem> = []
  private seqCounter: number = 0

  size(): number {
    return this.items.length
  }

  push(item: OpenItem): void {
    item.seq = this.seqCounter++
    const a: Array<OpenItem> = this.items
    a.push(item)
    let i: number = a.length - 1
    while (i > 0) {
      const parent: number = (i - 1) >> 1
      if (!OpenHeap.before(a[i], a[parent])) {
        break
      }
      OpenHeap.swap(a, i, parent)
      i = parent
    }
  }

  pop(): OpenItem | null {
    const a: Array<OpenItem> = this.items
    if (a.length === 0) {
      return null
    }
    const top: OpenItem = a[0]
    const last: OpenItem = a[a.length - 1]
    a.pop()
    if (a.length === 0) {
      return top
    }
    a[0] = last
    let i: number = 0
    while (true) {
      const left: number = i * 2 + 1
      if (left >= a.length) {
        break
      }
      const right: number = left + 1
      let best: number = left
      if (right < a.length && OpenHeap.before(a[right], a[left])) {
        best = right
      }
      if (!OpenHeap.before(a[best], a[i])) {
        break
      }
      OpenHeap.swap(a, i, best)
      i = best
    }
    return top
  }

  private static swap(a: Array<OpenItem>, i: number, j: number): void {
    const tmp: OpenItem = a[i]
    a[i] = a[j]
    a[j] = tmp
  }

  private static before(x: OpenItem, y: OpenItem): boolean {
    // 非有限 f（坐标异常时的 NaN）一律排到最后：线性扫描里它永远赢不了比较，
    // 堆里也必须一样，否则会把异常项优先展开
    const xf: number = isFinite(x.f) ? x.f : Number.MAX_VALUE
    const yf: number = isFinite(y.f) ? y.f : Number.MAX_VALUE
    if (xf !== yf) {
      return xf < yf
    }
    if (x.g !== y.g) {
      return x.g > y.g
    }
    return x.seq < y.seq
  }
}

/** 已确定的节点记录 */
interface SettledNode {
  g: number
  viaEdge: number
  /** 前驱节点的前驱边（回溯用） */
  prevViaEdge: number
}

/** 一条路径的完整代价统计（统一重算口径，主路径与偏离路径 共用） */
interface PathMetrics {
  lengthM: number
  durationS: number
  riskCost: number
  totalCost: number
  hitTags: Array<string>
}

/** 硬搜索边界上的一条阻断记录，仅用于无解诊断 */
interface HardEdgeBlock {
  cameraId: string
  detail: string
}

export class RouteSearchEngine {
  private readonly graph: RoadNetworkEngine
  private readonly index: CameraSpatialEngine
  private readonly options: RouteSearchOptions
  /**
   * 每条边所属源路线的平均速度（米/秒），建图后一次性缓存。
   *
   * 【为什么要缓存】edgeCost 是 A* 内层循环里调用最频繁的函数，
   * 每次现算平均值要遍历全部边（O(edgeCount)），一次搜索上万次调用就是千万级运算。
   * 图在一次规划内不变，速度表也就只算一次。
   */
  private readonly edgeSpeed: Array<number>
  /** 图内平均速度（取不到单边速度时的兜底，也是路径时长的重算基准） */
  private readonly avgSpeed: number
  /** 启发函数缩放（≤1）：保证在道路偏好倍率 <1 时启发值仍不高估 */
  private readonly heuristicScale: number
  /**
   * 状态键的进制（见 stateKey）：取 edgeCount + 2，保证 (node, viaEdge) 组合
   * 编码成整数后不会撞键。图在一次规划内不变，所以只算一次。
   */
  private readonly keyStride: number

  /**
   * 单边风险代价缓存（下标 = 边 id，-1 = 未算）。
   *
   * 【为什么必须缓存】A* 对同一条边会反复求代价（每次松弛一次），而
   * riskCostOfEdge 每次都要做一次空间查询 + 逐点位方位判定。实测 1960 次展开
   * 要 118ms（模拟器），是整个 A* 的主要开销；一条边在一次搜索里平均被算 2~3 遍，
   * Yen 的多轮 A* 之间还会重复算同一批边。
   * 边与摄像头索引在一次规划内完全不变，所以按边缓存是安全的；
   * hardAvoid 影响结论，但 options 在实例内固定，不会串味。
   */
  private readonly edgeRiskCache: Array<number>
  /**
   * 定向禁行的点位 id 集合（见 RouteSearchOptions.bannedCameraIds）。
   * 用 Set 而不是数组：A* 内层每条边每次松弛都要查，数组的线性查找会把
   * 单边代价从"几次比较"变成"几次比较 × 禁行点数"，是这条链路上的热点。
   */
  private readonly bannedCameras: Set<string>

  constructor(graph: RoadNetworkEngine, index: CameraSpatialEngine, options: RouteSearchOptions) {
    this.graph = graph
    this.index = index
    this.options = options
    this.avgSpeed = RouteSearchEngine.computeAverageSpeed(graph)
    this.heuristicScale = RouteSearchEngine.minRoadFactor(options)
    this.edgeSpeed = RouteSearchEngine.buildEdgeSpeedTable(graph, this.avgSpeed)
    this.keyStride = graph.edgeCount() + 2
    this.edgeRiskCache = new Array<number>(graph.edgeCount())
    this.edgeRiskCache.fill(-1)
    this.bannedCameras = new Set<string>()
    for (let i = 0; i < options.bannedCameraIds.length; i++) {
      this.bannedCameras.add(options.bannedCameraIds[i])
    }
  }

  /**
   * 单次 A* 搜索：从 fromNode 到 toNode，允许/禁止经过指定边与指定顶点。
   * bannedEdges / bannedNodes 是 Yen 算法用来"绕开上一次路径的某个偏离点"的。
   */
  private astar(fromNode: number, toNode: number, bannedEdges: Set<number>,
    bannedNodes: Set<number>, prefixNodes: Array<number> = [], prefixEdges: Array<number> = []): SearchResult {
    if (fromNode < 0 || toNode < 0 || this.graph.nodeCount() === 0) {
      return { path: null, expanded: 0, truncated: false, cost: Number.MAX_VALUE }
    }
    // 起终点为同一节点：返回零边路径，而不是混入"无路"失败分支——
    // 起始状态 viaEdge=-1，到达即 break 后 goalViaEdge<0 会被误判为失败
    if (fromNode === toNode) {
      const samePath: GraphPathEx = {
        nodes: [fromNode], edges: [], lengthM: 0, durationS: 0,
        riskCost: 0, totalCost: 0, hitTags: []
      }
      return { path: samePath, expanded: 0, truncated: false, cost: 0 }
    }
    const goal: RoadNode = this.graph.node(toNode)
    // 状态键 = (node, incomingEdge)：不同进入方向的路径转弯代价不同，不能按节点合并
    const settled: Map<number, SettledNode> = new Map<number, SettledNode>()
    const open: OpenHeap = new OpenHeap()
    open.push({
      node: fromNode, g: 0, f: this.heuristic(fromNode, goal),
      viaEdge: -1, prevViaEdge: -1, seq: 0
    })
    const bestG: Map<number, number> = new Map<number, number>()
    bestG.set(this.stateKey(fromNode, -1), 0)
    let expanded: number = 0
    let truncated: boolean = false
    let goalViaEdge: number = -1

    while (open.size() > 0) {
      if (expanded >= this.options.maxExpand) {
        truncated = true
        break
      }
      // 取 f 最小的开放项（f 相同时取 g 大的：更接近终点，减少无效展开）
      const cur: OpenItem | null = open.pop()
      if (cur === null) {
        break
      }
      // 迟到项：同一 (节点, 进入边) 状态可能被多次压入开放集，取到旧的直接跳过
      const curKey: number = this.stateKey(cur.node, cur.viaEdge)
      const curBest: number | undefined = bestG.get(curKey)
      if (curBest !== undefined && cur.g > curBest) {
        continue
      }
      settled.set(curKey, { g: cur.g, viaEdge: cur.viaEdge, prevViaEdge: cur.prevViaEdge })
      expanded++
      if (cur.node === toNode) {
        goalViaEdge = cur.viaEdge
        break
      }
      const node: RoadNode = this.graph.node(cur.node)
      for (let e = 0; e < node.outEdges.length; e++) {
        const edgeId: number = node.outEdges[e]
        if (bannedEdges.has(edgeId)) {
          continue
        }
        const edge: RoadEdge = this.graph.edge(edgeId)
        if (bannedNodes.has(edge.to)) {
          continue
        }
        // 偏离后的第一步也计入前缀驶入路口的转弯成本。
        const incoming: number = cur.viaEdge < 0 && prefixEdges.length > 0
          ? prefixEdges[prefixEdges.length - 1] : cur.viaEdge
        const edgeCost: number = this.edgeCost(edge, incoming)
        if (!isFinite(edgeCost)) {
          continue
        }
        const ng: number = cur.g + edgeCost
        const key: number = this.stateKey(edge.to, edgeId)
        const known: number | undefined = bestG.get(key)
        if (known !== undefined && ng >= known) {
          continue
        }
        bestG.set(key, ng)
        open.push({
          node: edge.to, g: ng,
          f: ng + this.heuristic(edge.to, goal), viaEdge: edgeId, prevViaEdge: cur.viaEdge, seq: 0
        })
      }
    }

    if (goalViaEdge < 0) {
      return { path: null, expanded: expanded, truncated: truncated, cost: Number.MAX_VALUE }
    }
    const path: GraphPathEx = this.rebuild(fromNode, toNode, goalViaEdge, settled, prefixNodes, prefixEdges)
    return { path: path, expanded: expanded, truncated: truncated, cost: path.totalCost }
  }

  /** 从 settled 表回溯出完整路径（顶点序列 + 边序列 + 各项代价） */
  private rebuild(fromNode: number, toNode: number, goalViaEdge: number,
    settled: Map<number, SettledNode>, prefixNodes: Array<number>, prefixEdges: Array<number>): GraphPathEx {
    const nodeSeq: Array<number> = []
    const edgeSeq: Array<number> = []
    let cur: number = toNode
    let curViaEdge: number = goalViaEdge
    // 防御性上限：settled 里若出现环（理论上不可能），最多回溯边数次
    let guard: number = this.graph.edgeCount() + 2
    while (cur !== fromNode && guard > 0) {
      const rec: SettledNode | undefined = settled.get(this.stateKey(cur, curViaEdge))
      if (rec === undefined || rec.viaEdge < 0) {
        break
      }
      nodeSeq.push(cur)
      edgeSeq.push(curViaEdge)
      cur = this.graph.edge(curViaEdge).from
      curViaEdge = rec.prevViaEdge
      guard--
    }
    nodeSeq.push(fromNode)
    nodeSeq.reverse()
    edgeSeq.reverse()
    // 只评估拼接后的整条候选，避免重复计算偏离段。
    const edges: Array<number> = prefixEdges.length === 0 ? edgeSeq : prefixEdges.concat(edgeSeq)
    const metrics: PathMetrics = this.computePathMetrics(edges)
    return {
      nodes: prefixEdges.length === 0 ? nodeSeq : prefixNodes.slice(0, -1).concat(nodeSeq),
      edges: edges,
      lengthM: metrics.lengthM,
      durationS: metrics.durationS,
      riskCost: metrics.riskCost,
      totalCost: metrics.totalCost,
      hitTags: metrics.hitTags
    }
  }

  /**
   * 对完整边序列统一重算代价（里程 / 时长 / 风险 / 转弯 / 总代价 / 命中 tag）。
   * 主路径与偏离路径 都走它，保证两处口径一致。
   *
   * 【时长口径】逐边按"该边所属源路线的平均速度"累加，取不到才回落到全图均值。
   * 此前这里用全程统一平均速度，而 A* 的 edgeCost 用固定 8m/s，
   * 同一段路的时长在两处算出来不一样，总代价也就不可比。
   */
  private computePathMetrics(edgeSeq: Array<number>): PathMetrics {
    let lengthM: number = 0
    let durationS: number = 0
    let movementCost: number = 0
    let turnCost: number = 0
    const tags: Array<string> = []
    for (let i = 0; i < edgeSeq.length; i++) {
      const edge: RoadEdge = this.graph.edge(edgeSeq[i])
      lengthM += edge.lengthM
      durationS += edge.lengthM / this.speedOfEdge(edge)
      movementCost += this.baseMovementCost(edge)
      const prevEdge: number = i > 0 ? edgeSeq[i - 1] : -1
      turnCost += this.turnCostOf(prevEdge, edgeSeq[i])
      const edgeTags: Array<string> = this.hitTagsOfEdge(edge)
      for (let t = 0; t < edgeTags.length; t++) {
        if (tags.indexOf(edgeTags[t]) < 0) {
          tags.push(edgeTags[t])
        }
      }
    }
    const riskCost: number = this.riskCostOfPath(edgeSeq)
    // 与 A* 的 edgeCost 同口径：历史道路偏好也进入 Yen 候选比较，
    // 否则搜索阶段选出的偏好道路会在重算总代价时莫名失去优势。
    const totalCost: number = movementCost + riskCost + turnCost
    return {
      lengthM: lengthM,
      durationS: durationS,
      riskCost: riskCost,
      totalCost: totalCost,
      hitTags: tags
    }
  }

  /**
   * 整条路径的风险代价：把每个风险区投影到完整折线上，只按"最近一次穿越"计一次。
   *
   * 【为什么不再逐边累加】风险区附近的路网常被拆成多条小边，逐边累加会让同一台
   * 摄像头因为边拆分方式不同而被重复计费，代价随建图粒度漂移。投影到完整折线、
   * 每区只取最近距离计一次，代价不再依赖边怎么切。
   */
  private riskCostOfPath(edgeSeq: Array<number>): number {
    if (edgeSeq.length === 0) {
      return 0
    }
    // 经过 A* 的硬约束边已经逐边验过，不能用丢失路名的整线近似再次判死。
    if (this.options.hardAvoid && this.options.edgeHit !== undefined) {
      return 0
    }
    const points: Array<mapCommon.LatLng> = []
    points.push(this.graph.node(this.graph.edge(edgeSeq[0]).from).position)
    for (let i = 0; i < edgeSeq.length; i++) {
      points.push(this.graph.node(this.graph.edge(edgeSeq[i]).to).position)
    }
    // 路径 bbox 外扩 RISK_RADIUS_M，用空间索引只查附近摄像头（风险区可达数千，全量遍历会卡死）
    let minLat: number = points[0].latitude
    let maxLat: number = points[0].latitude
    let minLon: number = points[0].longitude
    let maxLon: number = points[0].longitude
    for (let i = 1; i < points.length; i++) {
      if (points[i].latitude < minLat) {
        minLat = points[i].latitude
      }
      if (points[i].latitude > maxLat) {
        maxLat = points[i].latitude
      }
      if (points[i].longitude < minLon) {
        minLon = points[i].longitude
      }
      if (points[i].longitude > maxLon) {
        maxLon = points[i].longitude
      }
    }
    const dLat: number = RISK_RADIUS_M / 111320
    const dLon: number = RISK_RADIUS_M / (111320 * Math.max(0.1, Math.cos(minLat * Math.PI / 180)))
    const nearby = this.index.queryBox(minLat - dLat, maxLat + dLat, minLon - dLon, maxLon + dLon, true)
    let cost: number = 0
    for (let i = 0; i < nearby.length; i++) {
      const cam = nearby[i]
      if (this.options.edgeHit !== undefined && this.bannedCameras.has(cam.candidate.data.id)) {
        continue
      }
      const near: Array<number> = this.nearestSegment(cam.position, points)
      const d: number = near[0]
      if (d >= RISK_RADIUS_M) {
        continue
      }
      // 镜头→车 的方位：投影点相对摄像头的位置。与 riskCostOfEdge 同口径传参，
      // 否则同一台摄像头在两处会得到不同的锥角判定（一条判命中、一条判不命中）。
      const cosLat: number = Math.cos(cam.position.latitude * Math.PI / 180)
      const camToCarE: number = (near[4] - cam.position.longitude) * cosLat
      const camToCarN: number = near[3] - cam.position.latitude
      const angle: number = RouteSearchEngine.facingAngleForRisk(
        cam.candidate.data.captureDirection, near[1], near[2], camToCarE, camToCarN, d)
      if (angle >= CameraDirectionEngine.FACING_CONE_LIMIT_DEG) {
        continue
      }
      // 定向禁行：只禁调用方点名的点位。判定顺序与评估引擎一致（距离 → 朝向 → 禁行），
      // 所以"评估说命中"必然意味着"搜索也禁"，不会出现"禁了却没禁住"。
      // 判死范围同样收在 HARD_BLOCK_RADIUS_M（判定口径）内，见该常量说明。
      if (this.bannedCameras.has(cam.candidate.data.id)) {
        if (d < HARD_BLOCK_RADIUS_M) {
          return Number.POSITIVE_INFINITY
        }
        continue
      }
      if (this.options.hardAvoid) {
        if (d >= HARD_BLOCK_RADIUS_M) {
          continue
        }
        return Number.POSITIVE_INFINITY
      }
      cost += RouteSearchEngine.cameraRiskCost(d, angle)
    }
    return Math.min(cost, COST_RISK_PATH_CAP)
  }

  /**
   * 风险与硬封锁用的拍向夹角：轨迹必然穿过扇形时只按行进方向算（跳过视野角第 ② 关）。
   *
   * 【为什么不能直接调 facingAngleDeg】搜索拿几何垂足当"车的位置"，垂足恒在正侧方 90°，
   * 第 ② 关会把**真实会被拍到的路侧点位**判成"拍不到"：评估判命中、搜索放行，
   * 定向禁行于是禁了却不禁住。垂距在 SECTOR_LATERAL_REACH_M 以内时轨迹必然穿过扇形，
   * 此时"垂足在侧方"是采样点的假象，不是几何事实，直接走第 ① 关。
   *
   * 三点（按边 / 按折线 / 硬阻断诊断）必须同口径，否则同一台点位在三处得到不同角度。
   */
  private static facingAngleForRisk(direction: string | undefined,
    dirEast: number, dirNorth: number,
    camToCarEast: number, camToCarNorth: number, distanceM: number): number {
    if (distanceM <= SECTOR_LATERAL_REACH_M && CameraDirectionEngine.hasCaptureSector(direction)) {
      return CameraDirectionEngine.facingAngleDeg(direction, dirEast, dirNorth)
    }
    return CameraDirectionEngine.facingAngleDeg(direction, dirEast, dirNorth,
      camToCarEast, camToCarNorth, distanceM)
  }

  /**
   * 单次"穿过某摄像头风险区"的代价，搜索与重算共用同一个公式。
   *
   * 【四项叠加，缺一不可】
   *   ① 穿透深度（二次）：(1-d/r)²，越靠中心越陡，逼算法真正绕开而非擦边；
   *   ② 接近惩罚（线性）：(1-d/r)，让 140~150 米这段"平的尾巴"也有梯度，
   *      否则算法认为"贴到 145 米"和"站在 150 米边界"一样便宜；
   *   ③ 贴身惩罚（阶跃）：d < 45 米时再加固定额，压住"从镜头正下方过"这种极端解，
   *      单靠 ① 在贴身区只有 400 多分，还不够抵"少绕 500 米"；
   *   ④ 拍向对齐惩罚（线性）：夹角 0°（正对）罚满，60°（锥角边缘）罚 0，
   *      让算法在"斜切掠过"和"正对穿过"之间也有偏好。
   *
   * 此前只有 ①，缺 ②③④；③ 尤其关键——城区里"贴着摄像头下方走"是最常见的
   * 失败形态，而它在本公式之外还能被"少绕 500 米"的里程优势奖励。
   */
  private static cameraRiskCost(distanceM: number, angleDeg: number): number {
    const depth: number = 1 - distanceM / RISK_RADIUS_M
    if (depth <= 0) {
      return 0
    }
    let cost: number = COST_PER_CAMERA_HIT * depth * depth
    cost += COST_NEAR_CAMERA_PER_M * RISK_RADIUS_M * depth
    if (distanceM < RISK_RADIUS_M * NEAR_BAND_RATIO) {
      cost += COST_TOO_CLOSE_PENALTY
    }
    const align: number = 1 - angleDeg / CameraDirectionEngine.FACING_CONE_LIMIT_DEG
    cost += COST_FACING_ALIGN_PENALTY * Math.max(0, align)
    return cost
  }

  /**
   * 找 p 到折线的最近段，返回 [距离, 段方向东, 段方向北, 投影点纬度, 投影点经度]。
   * 投影点用于"镜头→车"的方位判定，必须与距离同源，否则锥角判定会与距离矛盾。
   */
  private nearestSegment(p: mapCommon.LatLng, points: Array<mapCommon.LatLng>): Array<number> {
    let bestD: number = Number.MAX_VALUE
    let bestDirE: number = 0
    let bestDirN: number = 0
    let bestLat: number = p.latitude
    let bestLon: number = p.longitude
    const cosLat: number = Math.cos(p.latitude * Math.PI / 180)
    for (let i = 0; i + 1 < points.length; i++) {
      const d: number = pointToSegmentDistanceM(p, points[i], points[i + 1])
      if (d < bestD) {
        bestD = d
        const de: number = (points[i + 1].longitude - points[i].longitude) * cosLat
        const dn: number = points[i + 1].latitude - points[i].latitude
        const len: number = Math.sqrt(de * de + dn * dn)
        if (len > 0) {
          bestDirE = de / len
          bestDirN = dn / len
        } else {
          bestDirE = 0
          bestDirN = 0
        }
        // 投影点：把 p 投到该段上（限制在段内，避免延长线外出现幽灵投影）
        const segLat: number = points[i + 1].latitude - points[i].latitude
        const segLon: number = (points[i + 1].longitude - points[i].longitude) * cosLat
        const segLen2: number = segLat * segLat + segLon * segLon
        let t: number = 0
        if (segLen2 > 1e-12) {
          const pLat: number = p.latitude - points[i].latitude
          const pLon: number = (p.longitude - points[i].longitude) * cosLat
          t = (pLat * segLat + pLon * segLon) / segLen2
          t = Math.max(0, Math.min(1, t))
        }
        bestLat = points[i].latitude + segLat * t
        bestLon = points[i].longitude + segLon * t / cosLat
      }
    }
    return [bestD, bestDirE, bestDirN, bestLat, bestLon]
  }

  /**
   * 状态键：节点 + 进入边，避免不同进入方向的路径被错误合并。
   *
   * 【为什么用数字而不是 "node,edge" 字符串】A* 内层每次 push / lookup 都要
   * 拼一次字符串再哈希，3000 次展开 × 每节点数条出边 = 上万次字符串分配，
   * 是仅次于开放集选点的第二个热点。编码成单个整数后 Map<number, …> 直接
   * 按数值哈希，零分配。
   * viaEdge = -1（起点）偏移成 0，保证键非负；keyStride = edgeCount + 2，
   * 使 (viaEdge + 1) ∈ [0, edgeCount + 1]，不同组合不会撞键。
   */
  private stateKey(nodeId: number, viaEdge: number): number {
    return nodeId * this.keyStride + (viaEdge + 1)
  }

  /** 路网平均速度（米/秒）：按边长加权，图为空时回落到兜底速度 */
  private static computeAverageSpeed(graph: RoadNetworkEngine): number {
    if (graph.edgeCount() === 0) {
      return FALLBACK_SPEED_MPS
    }
    let sum: number = 0
    let n: number = 0
    for (let i = 0; i < graph.edgeCount(); i++) {
      const e: RoadEdge = graph.edge(i)
      if (e.lengthM > 0) {
        sum += e.lengthM
        n++
      }
    }
    return n > 0 ? Math.max(4, sum / Math.max(1, sum / FALLBACK_SPEED_MPS)) : FALLBACK_SPEED_MPS
  }

  /**
   * 逐边速度表：每条边取"它所属源路线的平均速度"。
   *
   * 【为什么按源路线取】同一条边来自哪次 navi 规划是已知的（sourceRouteIndex），
   * 那次规划自己报的 distance/duration 就是这段路的真实通行速度。
   * 用全图统一平均速度会让高速路段和拥堵小路同价，时间代价失去区分度。
   * 源速度缺失或异常（≤0、非有限值）时回落到全图均值。
   */
  private static buildEdgeSpeedTable(graph: RoadNetworkEngine, avgSpeed: number): Array<number> {
    const table: Array<number> = []
    for (let i = 0; i < graph.edgeCount(); i++) {
      const v: number = graph.edgeSpeedMps(i)
      table.push(v > 0 ? v : avgSpeed)
    }
    return table
  }

  /** 单条边的估速（米/秒）：查缓存表，越界或非法值回落到全图均值 */
  private speedOfEdge(edge: RoadEdge): number {
    const s: number = edge.id >= 0 && edge.id < this.edgeSpeed.length ? this.edgeSpeed[edge.id] : this.avgSpeed
    return Number.isFinite(s) && s > 1 ? s : FALLBACK_SPEED_MPS
  }

  /**
   * 启发函数：到终点的直线距离 × COST_PER_M。
   * 只算里程部分、不算时间与风险——启发必须"可采纳"（不高估），
   * 把未知的时间/风险也加进来就变成高估，A* 就不再保证最优。
   */
  private heuristic(nodeId: number, goal: RoadNode): number {
    const n: RoadNode = this.graph.node(nodeId)
    return RoadNetworkEngine.planeDistM(n.position, goal.position) * COST_PER_M * this.heuristicScale
  }

  /**
   * 启发函数缩放：道路偏好倍率最低可到 0.78，实际每米代价可低于 COST_PER_M。
   * 若启发值仍按 1 计，会高估剩余代价（不可采纳），A* 可能错过真正最优。
   * 没有学习样本或倍率都 ≥ 1 时恒为 1，与旧算法逐值一致。
   */
  private static minRoadFactor(options: RouteSearchOptions): number {
    const learning: LearningProfile | undefined = options.learning
    if (learning === undefined) {
      return 1
    }
    let m: number = 1
    learning.roadFactors.forEach((v: number) => {
      if (v < m) {
        m = v
      }
    })
    return m > 0 ? m : 1
  }

  /** 单条边的总代价（里程 + 时间 + 风险 + 转向）；硬约束下穿越风险区返回 Infinity */
  private edgeCost(edge: RoadEdge, prevEdgeId: number): number {
    const risk: number = this.riskCostOfEdge(edge)
    if (!isFinite(risk)) {
      return Number.POSITIVE_INFINITY
    }
    return this.baseMovementCost(edge) + risk + this.turnCostOf(prevEdgeId, edge.id)
  }

  /**
   * 里程 + 时间代价，并应用用户成功路线沉淀出的路名倍率。
   * 路名为空或没有学习样本时倍率恒为 1，结果与旧算法逐值一致。
   */
  private baseMovementCost(edge: RoadEdge): number {
    const durationS: number = edge.lengthM / this.speedOfEdge(edge)
    const raw: number = edge.lengthM * COST_PER_M + durationS * COST_PER_S
    const learning: LearningProfile | undefined = this.options.learning
    if (learning === undefined || edge.roadName.length === 0) {
      return raw
    }
    const factor: number | undefined = learning.roadFactors.get(edge.roadName)
    return factor === undefined ? raw : raw * factor
  }

  /**
   * 一条边的风险代价。
   *
   * 逐风险区判"边与该点横向距离 d"，d 与拍向夹角一起送进 cameraRiskCost
   * 算四项叠加的代价（穿透深度 + 接近 + 贴身 + 拍向对齐）。
   *
   * 【与 riskCostOfPath 的关系】这里按边累加、并按边长度做曝光折算；
   * 重算时按整折线投影、每点位只计一次。两者刻意不同源：
   *   - 搜索阶段要的是"局部梯度"，一条短边只蹭到风险区边缘就该罚得少，
   *     所以乘 exposure 因子（边越短、真正处于风险区内的路程越少）；
   *   - 排序阶段要的是"这条路线总共有几个点位有风险"，投影口径不受边切分影响。
   * 之前两边都乘/都不乘 exposure 的做法互相矛盾，现统一为"只有按边口径乘"。
   */
  /**
   * 预热边风险代价：把"每条边一次空间查询"的固有工作量提前、分批算完。
   *
   * 【为什么要预热而不是留在 A* 里现算】A* 每展开一个节点就要给它的出边算一次
   * 风险代价，每次都是一次空间查询 + 逐点位方位判定（实测约 60µs/边，模拟器）。
   * 一条 2000 边的路线要展开近 2000 次，于是这 116ms 全部挤在 A* 内部一次性爆发，
   * 中间没有任何让帧点——转圈图标就冻住。总量消不掉（每条边本来就要算一次），
   * 但可以挪到搜索开始前按批算，每 160 条让一帧（约 10ms/批），
   * A* 内部退化成纯查表，单次搜索从 116ms 降到十几毫秒。
   *
   * 硬约束搜索不预热：它的风险代价大多是 Infinity，会在少数展开后立即剪枝，
   * 预热整张图反而是浪费。
   */
  async prewarmEdgeRisk(): Promise<void> {
    if (this.options.hardAvoid) {
      return
    }
    // 【大图不预热】预热是 O(E) 次空间查询（约 60µs/边），16000 条边就是约 1 秒，
    // 而一次规划里 soft / hard / banned 三档搜索各建一个实例，等于付三遍。
    // A* 本身只碰它真正展开的那些边（maxExpand 上限 3000，实际常是几百），
    // 按需算再缓存，总工作量反而小一个量级；代价是这一块变成较长的同步段，
    // 但调用方在搜索前已经让过一帧，比"预热三遍"划算得多。
    if (this.graph.edgeCount() > PREWARM_MAX_EDGES) {
      return
    }
    const n: number = this.graph.edgeCount()
    let batch: number = 0
    for (let i = 0; i < n; i++) {
      if (this.edgeRiskCache[i] >= 0) {
        continue
      }
      this.edgeRiskCache[i] = this.computeRiskCostOfEdge(this.graph.edge(i))
      batch++
      if (batch >= 160) {
        batch = 0
        await yieldToUiIfDue('edge-risk')
      }
    }
  }

  private riskCostOfEdge(edge: RoadEdge, hardBlocks?: Array<HardEdgeBlock>): number {
    // 诊断路径（收集硬阻断明细）不走缓存：它需要每次现场拼 detail
    if (hardBlocks !== undefined) {
      return this.computeRiskCostOfEdge(edge, hardBlocks)
    }
    const cached: number = this.edgeRiskCache[edge.id]
    if (cached >= 0) {
      return cached
    }
    const v: number = this.computeRiskCostOfEdge(edge)
    this.edgeRiskCache[edge.id] = v
    return v
  }

  private computeRiskCostOfEdge(edge: RoadEdge, hardBlocks?: Array<HardEdgeBlock>): number {
    const from: mapCommon.LatLng = this.graph.node(edge.from).position
    const to: mapCommon.LatLng = this.graph.node(edge.to).position
    const dir: Array<number> = this.edgeDir(edge)
    // 空间索引粗筛：只查边附近的摄像头，替代遍历全部风险区（风险区可达数千）
    const mid: mapCommon.LatLng = {
      latitude: (from.latitude + to.latitude) * 0.5,
      longitude: (from.longitude + to.longitude) * 0.5
    }
    const near = this.index.queryRadius(mid, RISK_RADIUS_M + edge.lengthM * 0.5, true)
    let cost: number = 0
    for (let i = 0; i < near.length; i++) {
      const cam = near[i].camera
      const d: number = RoadNetworkEngine.edgeOffsetM(cam.position, from, to)
      if (d >= RISK_RADIUS_M) {
        continue
      }
      // 加宽半径仅粗筛。硬避让和定向禁行使用与最终验收相同的扇形投影及主辅路规则。
      if (this.options.edgeHit !== undefined && (this.options.hardAvoid || this.bannedCameras.has(cam.candidate.data.id))) {
        if (d <= HARD_BLOCK_RADIUS_M && this.options.edgeHit(from, to, edge.roadName, cam.candidate)) {
          if (hardBlocks !== undefined) {
            hardBlocks.push({ cameraId: cam.candidate.data.id, detail: 'edge=' + edge.id + ' shared-match' })
          }
          return Number.POSITIVE_INFINITY
        }
        continue
      }
      // 车相对镜头的方位（镜头→车）：镜头视野锥角要用。
      //
      // 【必须用最近投影点，不能用边中点】一条 200 米的边穿过单向摄像头时，
      // 中点可能落在镜头前方 90 米（判成正对，误封一条本该能走的边），
      // 也可能落在镜头身后 90 米（方向算成 180°，超过 60° 锥角直接放行——
      // 而这条边其实正压在镜头上）。投影点与上面 edgeOffsetM 用的是同一套
      // 平面投影，保证"距离"和"方向"几何同源。
      const proj: mapCommon.LatLng = RoadNetworkEngine.edgeNearestPoint(cam.position, from, to)
      const cosLat: number = Math.cos(proj.latitude * Math.PI / 180)
      const camToCarE: number = (proj.longitude - cam.position.longitude) * cosLat
      const camToCarN: number = proj.latitude - cam.position.latitude
      const angle: number = RouteSearchEngine.facingAngleForRisk(
        cam.candidate.data.captureDirection, dir[0], dir[1], camToCarE, camToCarN, d)
      // 按边口径的锥角判定只服务于硬封锁 / 定向禁行（"这条边会不会被拍"）；
      // 软代价改用弦长归一口径、自己在垂足处判锥角，所以这里不能直接 continue——
      // 否则远离垂足的边（按边最近点判在镜头身后）整段不计费，真命中只被付一半。
      const segBlocked: boolean = angle >= CameraDirectionEngine.FACING_CONE_LIMIT_DEG
      if (segBlocked) {
        if (this.options.hardAvoid || this.bannedCameras.has(cam.candidate.data.id)) {
          continue
        }
        cost += RouteSearchEngine.softChordCost(cam.position, cam.candidate.data.captureDirection,
          from, to, dir[0], dir[1], edge.lengthM)
        continue
      }
      if (this.bannedCameras.has(cam.candidate.data.id)) {
        // 定向禁行同样只在"真会被拍"的范围里判死（见 HARD_BLOCK_RADIUS_M）。
        // 之前这里没有距离判断，禁行范围 = 150 米，把干净的路一起封了。
        if (d < HARD_BLOCK_RADIUS_M) {
          return Number.POSITIVE_INFINITY
        }
        continue
      }
      if (this.options.hardAvoid) {
        // 超出判定口径的边不算"会撞上"，不封锁——否则封锁圈比判定圈大 8 倍，
        // 图上所有可行路一起判死，算法只能报无解。
        if (d >= HARD_BLOCK_RADIUS_M) {
          continue
        }
        if (hardBlocks !== undefined) {
          // 同一边同时计算现有中点口径和最近投影口径，定位硬阻断是否来自视野误判
          const projected: Array<number> = this.nearestSegment(cam.position, [from, to])
          const projectedCosLat: number = Math.cos(cam.position.latitude * Math.PI / 180)
          const projectedE: number = (projected[4] - cam.position.longitude) * projectedCosLat
          const projectedN: number = projected[3] - cam.position.latitude
          const projectedAngle: number = RouteSearchEngine.facingAngleForRisk(
            cam.candidate.data.captureDirection, dir[0], dir[1],
            projectedE, projectedN, projected[0])
          const projectedPoint: mapCommon.LatLng = {
            latitude: projected[3], longitude: projected[4]
          }
          const midShiftM: number = RoadNetworkEngine.planeDistM(mid, projectedPoint)
          hardBlocks.push({
            cameraId: cam.candidate.data.id,
            detail: 'edge=' + edge.id + '(' + edge.from + '>' + edge.to + ')'
              + ' road=' + (edge.roadName.length > 0 ? edge.roadName : '(无名)')
              + ' cam=' + cam.candidate.data.id
              + ' dir=' + (cam.candidate.data.captureDirection ?? '(none)')
              + ' d=' + d.toFixed(1) + 'm'
              + ' midAngle=' + angle.toFixed(1)
              + ' projAngle=' + projectedAngle.toFixed(1)
              + ' midShift=' + midShiftM.toFixed(1) + 'm'
          })
        }
        return Number.POSITIVE_INFINITY
      }
      cost += RouteSearchEngine.softChordCost(cam.position, cam.candidate.data.captureDirection,
        from, to, dir[0], dir[1], edge.lengthM)
    }
    cost += this.learnedAreaCost(mid)
    return Math.min(cost, COST_RISK_EDGE_CAP)
  }

  /**
   * 软代价的"弦长归一"口径：同一台点位整条直路只付一次，与建图时边切多碎无关。
   *
   * 【为什么改】旧口径逐边累加 cameraRiskCost × (0.6 + 0.4×min(1, 边长/150))，
   * 0.6 的下限让每条短边都近乎满额：同一台点位被切成 N 条边就付约 N 倍。
   * 合成路网回放（tools/bench_avoid_cost.py）里，同一条干净短路在 20m 切碎时
   * 被多算到 +3000m 的"绕远干净路"反超，50/100/250m 切碎时又选对——
   * 选路结果取决于折线顶点疏密，而不是几何。
   *
   * 【做法】代价取"该直线到点位的垂距"（= 路径级口径的最近距离）算一次，
   * 再乘 "边落在风险圆内的长度 / 整条弦长"。直路各边分摊之和恰为 1。
   * 【不能用边到点位的最近距离】远离垂足的边最近距离大，各边相加成了沿路积分，
   * 会把真命中低估到约一半。锥角也在垂足处判，与 riskCostOfPath 同口径。
   */
  private static softChordCost(camPos: mapCommon.LatLng, direction: string | undefined,
    from: mapCommon.LatLng, to: mapCommon.LatLng,
    dirEast: number, dirNorth: number, lengthM: number): number {
    if (lengthM <= 0) {
      return 0
    }
    const kLat: number = Math.PI / 180 * 6371000
    const kLon: number = Math.cos(camPos.latitude * Math.PI / 180) * kLat
    // 以摄像头为原点的边起点平面坐标（东/北米）
    const ax: number = (from.longitude - camPos.longitude) * kLon
    const ay: number = (from.latitude - camPos.latitude) * kLat
    // 点位在边起点系下沿边方向的投影 t（米）与垂距
    const t: number = -(ax * dirEast + ay * dirNorth)
    const lineD: number = Math.abs(ax * dirNorth - ay * dirEast)
    if (lineD >= RISK_RADIUS_M) {
      return 0
    }
    const half: number = Math.sqrt(RISK_RADIUS_M * RISK_RADIUS_M - lineD * lineD)
    const lo: number = Math.max(0, t - half)
    const hi: number = Math.min(lengthM, t + half)
    if (hi <= lo) {
      return 0
    }
    const frac: number = Math.min(1, (hi - lo) / (2 * half))
    // 垂足（相对摄像头的东/北米）→ 与 facingAngleForRisk 同口径的 "镜头→车" 方向
    const footE: number = ax + dirEast * t
    const footN: number = ay + dirNorth * t
    const angle: number = RouteSearchEngine.facingAngleForRisk(
      direction, dirEast, dirNorth, footE / kLat, footN / kLat, lineD)
    if (angle >= CameraDirectionEngine.FACING_CONE_LIMIT_DEG) {
      return 0
    }
    return RouteSearchEngine.cameraRiskCost(lineD, angle) * frac
  }

  /**
   * 历史成功规避区域的轻量软代价。
   * 只给搜索一个"用户在这里绕开过"的梯度；不返回 Infinity，也不改变真实命中数。
   */
  private learnedAreaCost(mid: mapCommon.LatLng): number {
    const learning: LearningProfile | undefined = this.options.learning
    if (learning === undefined) {
      return 0
    }
    let cost: number = 0
    for (let i = 0; i < learning.riskAreas.length; i++) {
      const area: LearnedRiskArea = learning.riskAreas[i]
      const d: number = RoadNetworkEngine.planeDistM(mid, area.center)
      if (d < area.radiusM) {
        cost += COST_LEARNED_AREA * area.weight * (1 - d / area.radiusM)
      }
    }
    return cost
  }

  /** 该边命中的风险区 tag（供日志与红圈） */
  private hitTagsOfEdge(edge: RoadEdge): Array<string> {
    const tags: Array<string> = []
    const from: mapCommon.LatLng = this.graph.node(edge.from).position
    const to: mapCommon.LatLng = this.graph.node(edge.to).position
    const mid: mapCommon.LatLng = {
      latitude: (from.latitude + to.latitude) * 0.5,
      longitude: (from.longitude + to.longitude) * 0.5
    }
    const near = this.index.queryRadius(mid, RISK_RADIUS_M + edge.lengthM * 0.5, true)
    for (let i = 0; i < near.length; i++) {
      const cam = near[i].camera
      if (RoadNetworkEngine.edgeOffsetM(cam.position, from, to) < RISK_RADIUS_M) {
        tags.push(cam.candidate.data.id)
      }
    }
    return tags
  }

  /**
   * 转向代价：根据进出边的方向夹角判定。
   * 掉头（夹角 >150°）重罚、左转中罚、右转轻罚。
   *
   * 【判定左右转】用二维叉积的符号：入边方向 × 出边方向 > 0 表示左转
   * （数学坐标系 y 轴朝北，叉积为正 = 逆时针 = 左转）。
   */
  private turnCostOf(prevEdgeId: number, edgeId: number): number {
    if (prevEdgeId < 0) {
      return 0
    }
    const prev: RoadEdge = this.graph.edge(prevEdgeId)
    const cur: RoadEdge = this.graph.edge(edgeId)
    if (prev.to === cur.from && prev.from === cur.to) {
      // 原路返回 = 掉头
      return COST_U_TURN
    }
    const a: Array<number> = this.edgeDir(prev)
    const b: Array<number> = this.edgeDir(cur)
    const dot: number = a[0] * b[0] + a[1] * b[1]
    const angleDeg: number = Math.acos(Math.max(-1, Math.min(1, dot))) * 180 / Math.PI
    if (angleDeg < TURN_ANGLE_DEG) {
      return 0
    }
    const cross: number = a[0] * b[1] - a[1] * b[0]
    return cross > 0 ? COST_TURN_LEFT : COST_TURN_RIGHT
  }

  /** 边的单位方向向量 [east, north] */
  private edgeDir(edge: RoadEdge): Array<number> {
    const from: mapCommon.LatLng = this.graph.node(edge.from).position
    const to: mapCommon.LatLng = this.graph.node(edge.to).position
    const cosLat: number = Math.cos(from.latitude * Math.PI / 180)
    const de: number = (to.longitude - from.longitude) * cosLat
    const dn: number = to.latitude - from.latitude
    const len: number = Math.sqrt(de * de + dn * dn)
    if (len <= 0) {
      return [0, 0]
    }
    return [de / len, dn / len]
  }

  /**
   * 在整条路径上挑偏离点：唯一出边必然已被禁用，偏离预算只用于有分支的路口；
   * 点太多时也在完整路径范围内抽样，不再固定截取起点侧前 8 个顶点。
   */
  private selectSpurIndices(path: GraphPathEx, maxCount: number,
    excluded: Set<number>): Array<number> {
    const out: Array<number> = []
    const count: number = path.nodes.length - 1
    if (count <= 0 || maxCount <= 0) {
      return out
    }
    const junctions: Array<number> = []
    for (let i = 0; i < count; i++) {
      if (!excluded.has(i) && this.graph.node(path.nodes[i]).outEdges.length > 1) {
        junctions.push(i)
      }
    }
    const take: number = Math.min(maxCount, junctions.length)
    for (let i = 0; i < take; i++) {
      const pos: number = take === 1 ? 0 : Math.round(i * (junctions.length - 1) / (take - 1))
      out.push(junctions[pos])
    }
    return out
  }

  /**
   * 硬搜索无解时，从起点沿干净边遍历一次，列出封住可达边界的摄像头和边。
   * 只在失败诊断时调用，不参与选路，也不改变任何风险判定。
   */
  diagnoseHardFailure(fromNode: number, toNode: number): string {
    if (!this.options.hardAvoid || fromNode < 0 || toNode < 0) {
      return 'not_hard_search'
    }
    const reached: Set<number> = new Set<number>()
    const queue: Array<number> = [fromNode]
    const blocks: Array<HardEdgeBlock> = []
    let cleanEdges: number = 0
    let head: number = 0
    while (head < queue.length) {
      const nodeId: number = queue[head++]
      if (reached.has(nodeId)) {
        continue
      }
      reached.add(nodeId)
      const node: RoadNode = this.graph.node(nodeId)
      for (let i = 0; i < node.outEdges.length; i++) {
        const edge: RoadEdge = this.graph.edge(node.outEdges[i])
        const edgeBlocks: Array<HardEdgeBlock> = []
        const risk: number = this.riskCostOfEdge(edge, edgeBlocks)
        if (!Number.isFinite(risk)) {
          for (let b = 0; b < edgeBlocks.length; b++) {
            blocks.push(edgeBlocks[b])
          }
          continue
        }
        cleanEdges++
        if (!reached.has(edge.to)) {
          queue.push(edge.to)
        }
      }
    }
    const counts: Map<string, number> = new Map<string, number>()
    const cameraIds: Array<string> = []
    for (let i = 0; i < blocks.length; i++) {
      const id: string = blocks[i].cameraId
      if (!counts.has(id)) {
        cameraIds.push(id)
        counts.set(id, 0)
      }
      counts.set(id, (counts.get(id) ?? 0) + 1)
    }
    let cameraSummary: string = ''
    for (let i = 0; i < cameraIds.length; i++) {
      if (i > 0) {
        cameraSummary += ','
      }
      cameraSummary += cameraIds[i] + '=' + (counts.get(cameraIds[i]) ?? 0)
    }
    let samples: string = ''
    const sampleCount: number = Math.min(6, blocks.length)
    for (let i = 0; i < sampleCount; i++) {
      samples += ' | ' + blocks[i].detail
    }
    return 'from=' + fromNode + ', to=' + toNode
      + ', cleanReached=' + reached.size + '/' + this.graph.nodeCount()
      + ', goalReachable=' + reached.has(toNode)
      + ', cleanEdges=' + cleanEdges
      + ', boundaryBlocks=' + blocks.length
      + ', cameras=[' + cameraSummary + ']' + samples
  }

  /**
   * Yen 算法：找 K 条从 fromNode 到 toNode 的最短路径（按总代价）。
   *
   * 流程：
   *   1) 求第一条最短路 P0，放进结果集 A；
   *   2) 对 A 中最后一条路径 Pk 的每个偏离点 i（除终点）：
   *        - 把 Pk 上第 i 个顶点作为"偏离点"；
   *        - 临时禁用：Pk 在第 i 个点上选的那条出边（避免走出同一条路），
   *          以及 A 里所有"前 i 个顶点与 Pk 完全相同"的路径在该点之后走的边；
   *        - 从偏离点求一次 A*，拼上 Pk 的前缀，得到候选路径；
   *   3) 候选集里取代价最小的作为 P(k+1)。
   *
   * 【为什么要做去重】不同偏离点可能拼出同一条路径，不去重会导致
   * "5 条候选其实是 1 条"，备选列表看起来丰富，实际没有选择空间。
   */
  async searchKShortest(fromNode: number, toNode: number, k: number): Promise<RouteSearchResult> {
    const out: Array<GraphPathEx> = []
    let truncated: boolean = false
    let expandedNodes: number = 0
    if (!Number.isInteger(k) || k <= 0 || !Number.isInteger(fromNode) || !Number.isInteger(toNode)
      || fromNode < 0 || toNode < 0 || fromNode >= this.graph.nodeCount() || toNode >= this.graph.nodeCount()) {
      return { paths: out, truncated: truncated, expandedNodes: 0, reason: 'invalid' }
    }
    // 连通性预检：起终点在图上根本不连通时，A* 要把整个可达集探完才能确认失败
    // （实测 3000 次展开 / 80~130ms）。反向 BFS 一次就能得出同一结论，快一到两个数量级。
    if (!this.graph.canReach(fromNode, toNode, null, null)) {
      return { paths: out, truncated: truncated, expandedNodes: 0, reason: 'no_path' }
    }
    // 主路径 A* 本身也是一整块同步计算（复杂图 50~200ms）。构造搜索器
    // （边速表 O(E)）刚做完，这里再让一帧，避免"建表 + 首次 A*"连成一大块。
    // 先把整张图的边风险代价分批预热，A* 内部就只剩查表（见 prewarmEdgeRisk）。
    await this.prewarmEdgeRisk()
    await yieldToUiIfDue('first-astar')
    const first: SearchResult = this.astar(fromNode, toNode, new Set<number>(), new Set<number>())
    expandedNodes += first.expanded
    truncated = truncated || first.truncated
    if (first.path === null) {
      return {
        paths: out, truncated: truncated, expandedNodes: expandedNodes,
        reason: truncated ? 'partial' : 'no_path'
      }
    }
    out.push(first.path)
    // 候选池：每次迭代都从池里取最小代价，取完补新的
    const candidates: Array<GraphPathEx> = []
    const seen: Set<string> = new Set<string>()
    seen.add(RouteSearchEngine.pathKey(first.path))
    // 偏离点覆盖整条路径；总预算跨所有 Yen 轮次共享，避免大图耗时随路径数线性膨胀
    const maxSpurPerPath: number = 8
    let spurBudget: number = k * maxSpurPerPath
    let guard: number = k * 4

    while (out.length < k && guard > 0 && spurBudget > 0) {
      guard--
      const prev: GraphPathEx = out[out.length - 1]
      const attemptedSpurs: Set<number> = new Set<number>()
      const totalSpurs: number = prev.nodes.length - 1
      let addedCandidates: number = 0
      // 一批采样点没有产生新候选时，继续试下一批不同偏离点；
      // 不能带着剩余预算直接 break，否则长路径仍可能永远只有 1path。
      while (addedCandidates === 0 && spurBudget > 0 && attemptedSpurs.size < totalSpurs) {
        const batchSize: number = Math.min(maxSpurPerPath, spurBudget)
        const spurIndices: Array<number> = this.selectSpurIndices(prev, batchSize, attemptedSpurs)
        if (spurIndices.length === 0) {
          break
        }
        for (let s = 0; s < spurIndices.length && spurBudget > 0; s++) {
          const i: number = spurIndices[s]
          if (attemptedSpurs.has(i)) {
            continue
          }
          attemptedSpurs.add(i)
          const spurNode: number = prev.nodes[i]
          const prefixNodes: Array<number> = prev.nodes.slice(0, i + 1)
          const prefixEdges: Array<number> = prev.edges.slice(0, i)
          const bannedEdges: Set<number> = new Set<number>()
          const bannedNodes: Set<number> = new Set<number>()
          // ① 禁掉"已有结果里前缀相同"的那条出边：迫使本次从偏离点换一条路走
          for (let r = 0; r < out.length; r++) {
            const other: GraphPathEx = out[r]
            if (other.nodes.length <= i + 1) {
              continue
            }
            if (RouteSearchEngine.samePrefix(other.nodes, prefixNodes)) {
              bannedEdges.add(other.edges[i])
            }
          }
          // ② 禁掉前缀上的顶点（除偏离点本身）：避免绕回已经走过的路形成环
          for (let p = 0; p < i; p++) {
            bannedNodes.add(prefixNodes[p])
          }
          spurBudget--
          // 偏离点搜索带禁边/禁点约束，同样先做连通性预检：禁掉前缀顶点后大多不可达，
          // 每个这样的 A* 都要白跑 3000 次展开。预检判死就直接跳过该偏离点。
          if (!this.graph.canReach(spurNode, toNode, bannedEdges, bannedNodes)) {
            continue
          }
          // Yen 一轮里会对多个偏离点各跑一次 A*，全部在同一个同步块里。
          // 复杂图上 8 个偏离点就是几百毫秒无帧——每次 A* 前先让一帧。
          await yieldToUiIfDue('yen-spur')
          const spurResult: SearchResult = this.astar(spurNode, toNode, bannedEdges, bannedNodes,
            prefixNodes, prefixEdges)
          expandedNodes += spurResult.expanded
          if (spurResult.truncated) {
            truncated = true
          }
          if (spurResult.path === null) {
            continue
          }
          const merged: GraphPathEx = spurResult.path
          const key: string = RouteSearchEngine.pathKey(merged)
          if (seen.has(key)) {
            continue
          }
          seen.add(key)
          candidates.push(merged)
          addedCandidates++
        }
      }
      if (candidates.length === 0) {
        break
      }
      // 取候选池中代价最小的
      let bestIdx: number = 0
      for (let c = 1; c < candidates.length; c++) {
        if (candidates[c].totalCost < candidates[bestIdx].totalCost) {
          bestIdx = c
        }
      }
      const next: GraphPathEx = candidates[bestIdx]
      candidates.splice(bestIdx, 1)
      out.push(next)
    }
    if (spurBudget === 0 && out.length < k) {
      truncated = true
    }
    return {
      paths: out,
      truncated: truncated,
      expandedNodes: expandedNodes,
      reason: truncated ? 'partial' : 'found'
    }
  }

  private static samePrefix(a: Array<number>, prefix: Array<number>): boolean {
    if (a.length < prefix.length) {
      return false
    }
    for (let i = 0; i < prefix.length; i++) {
      if (a[i] !== prefix[i]) {
        return false
      }
    }
    return true
  }

  private static pathKey(p: GraphPathEx): string {
    return p.nodes.join('-')
  }
}
