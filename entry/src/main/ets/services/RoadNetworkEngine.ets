/**
 * 京行 - 路网拓扑图引擎
 *
 * 【职责】用 Map Kit navi 返回过的真实路线折线，反向构建一张有向路网图，
 * 让规避算法能够"在路网上搜索"，而不是"不断盲试途经点让 navi 重算"。
 *
 * 【数据来源与能力边界，如实声明】
 * 华为 Map Kit 只给"路线折线"，不给路口连接关系和转向限制——没有全城路网拓扑，
 * 就没有全局最优的 A*。本引擎建的是**局部路网**：覆盖范围等于"跑过哪些路线"，
 * 路线没走过的地方图上就没有这条路。
 *
 * 这不是妥协，而是当前唯一有真实数据支撑的做法：
 * 盲布途经点 + 重规划（旧方案）本质是在一个"未知路网"上做黑盒搜索，
 * 每次尝试都要发一次网络请求、耗时 2~4 秒，18 次预算也就探十几个点；
 * 而把已经返回过的折线建成图之后，同一批数据能支撑上千次图搜索，
 * 结论立刻可算、可比较、可复现——这是"能算出育知路往南走同成街"的关键。
 *
 * 【建图规则】
 *   - 顶点：折线上的每个点位，按"约 NODE_MERGE_M 米内视为同一顶点"合并。
 *     为什么要合并：不同次规划返回的折线，同一个路口坐标会有几米到几十米的差异，
 *     不合并的话同一路口会分裂成好几个互不连通的顶点，图就断了。
 *   - 边：折线相邻两点连一条有向边（只有正向，因为路线本身是有向的——单行线、
 *     掉头限制都已经体现在 navi 返回的折线里了）。
 *   - 每段边的 roadName 来自 RouteSegment：用于日志诊断"这条路叫什么"，
 *     也用于将来按路名做转向限制（当前 navi 不提供，不臆造）。
 *
 * 【为什么顶点合并用网格哈希而不是两两比较】
 * 折线点数可达数万，两两比较是 O(n²)，城区大数据集直接卡死。
 * 网格哈希把查找压到 O(1)，合并精度由 NODE_MERGE_M 控制。
 */

import { mapCommon } from '@kit.MapKit'

const EARTH_RADIUS_M: number = 6371000
const DEG_TO_RAD: number = Math.PI / 180

/**
 * 顶点合并半径（米）。
 *
 * 取 12 米：
 *   - 太小（<5）：同一路口在不同次规划返回的坐标差异（实测 5~20 米）合并不掉，图断裂；
 *   - 太大（>30）：同一条路的相邻点位会被合并，短路段消失，搜索得不到"能往前走多远"。
 * 12 米大约是"一个路口的坐标抖动范围"，也远小于城区最短路段（通常 >30 米）。
 */
const NODE_MERGE_M: number = 12

/** 路网中的一个顶点（路口或路段内的加密点） */
export interface RoadNode {
  /** 顶点编号（图内唯一，重建后重新分配） */
  id: number
  /** 顶点坐标 */
  position: mapCommon.LatLng
  /** 从该顶点出发的边编号列表 */
  outEdges: Array<number>
}

/** 路网中的一条有向边 */
export interface RoadEdge {
  /** 边编号（图内唯一） */
  id: number
  /** 起点顶点编号 */
  from: number
  /** 终点顶点编号 */
  to: number
  /** 边长（米） */
  lengthM: number
  /** 该段所属路名（navi 未提供时为空串） */
  roadName: string
  /** 该段在源路线里的序号：用于估算行驶时长（不同路段速度不同） */
  sourceRouteIndex: number
}

/** 一条用来建图的源路线：折线 + 分段路名 */
export interface RoadSourceLine {
  /** 路线折线（底图坐标系） */
  polyline: Array<mapCommon.LatLng>
  /** 分段信息（可为空：只建几何不建路名） */
  segments?: Array<RoadSourceSegment>
  /** 这条路线整体平均速度（米/秒）：用于给边估时长 */
  avgSpeedMps: number
}

/** 源路线的分段（只保留建图需要的字段，不依赖 RouteService 的类型定义） */
export interface RoadSourceSegment {
  name: string
  start: mapCommon.LatLng
  end: mapCommon.LatLng
}

/** 一次图搜索的结果：顶点序列 + 总里程 */
export interface GraphPath {
  /** 顶点编号序列（首 = 起点顶点，尾 = 终点顶点） */
  nodes: Array<number>
  /** 总里程（米） */
  lengthM: number
}

/**
 * 局部路网图。
 *
 * 生命周期：每次规避规划建一次（数据来自本轮 navi 返回的全部折线）。
 * 不做跨会话缓存：路线数据只在一次规划内可靠，跨会话复用会把上一次行程的
 * 折线当成当前路网，起点周围可能根本没有边，搜索直接空跑。
 */
export class RoadNetworkEngine {
  private readonly nodes: Array<RoadNode> = []
  private readonly edges: Array<RoadEdge> = []
  /** 顶点合并网格：key = 格号串，value = 该格内的顶点编号 */
  private readonly nodeGrid: Map<string, Array<number>> = new Map<string, Array<number>>()
  /** 网格原点与格宽（度） */
  private readonly originLat: number
  private readonly originLon: number
  private readonly cellDeg: number
  /** 建图用了多少条源折线（诊断用） */
  sourceLineCount: number
  /** 每条源路线的平均速度（米/秒），下标 = sourceRouteIndex */
  private readonly sourceSpeed: Array<number>
  /**
   * 反向邻接表（懒建）：revFrom[v] = 指向 v 的边的起点，revEdge[v] = 对应的边编号。
   * 只用于连通性预检，不参与搜索代价计算。图建好后不变，所以只建一次。
   */
  private revFrom: Array<Array<number>> | null = null
  private revEdge: Array<Array<number>> | null = null

  constructor(lines: Array<RoadSourceLine>) {
    this.cellDeg = NODE_MERGE_M / (DEG_TO_RAD * EARTH_RADIUS_M)
    // 原点取全部折线的包围盒左下角外扩一格，保证格号非负
    let minLat: number = Number.MAX_VALUE
    let minLon: number = Number.MAX_VALUE
    let hasPoint: boolean = false
    for (let i = 0; i < lines.length; i++) {
      const line: Array<mapCommon.LatLng> = lines[i].polyline
      for (let k = 0; k < line.length; k++) {
        hasPoint = true
        if (line[k].latitude < minLat) {
          minLat = line[k].latitude
        }
        if (line[k].longitude < minLon) {
          minLon = line[k].longitude
        }
      }
    }
    this.originLat = hasPoint ? minLat - this.cellDeg : 0
    this.originLon = hasPoint ? minLon - this.cellDeg : 0
    this.sourceLineCount = lines.length
    // 源路线速度：navi 自己报的 distance/duration，是这条路真实通行速度的唯一来源。
    // 异常值（0、负数、非有限）在此归一为 0，由调用方回落到全图均值。
    this.sourceSpeed = []
    for (let i = 0; i < lines.length; i++) {
      const v: number = lines[i].avgSpeedMps
      this.sourceSpeed.push(Number.isFinite(v) && v > 1 ? v : 0)
    }

    for (let i = 0; i < lines.length; i++) {
      this.addLine(lines[i], i)
    }
  }

  /**
   * 增量并入一条源折线，不重建整张图。
   *
   * 【为什么必须增量】规避阶段每补一条 navi 路就并入一次图，实测「全量重建」
   * 的耗时随累计折线数超线性增长：81 → 123 → 226 → 367 → 520 → 707 → 1095 →
   * 1259ms，一次规划 8 次重建合计 4.4s，占整轮规划（9.4s）的 47%，
   * 而且每次都是一整块无帧的同步计算——这才是卡帧最狠的地方。
   *
   * 【结果与全量重建完全一致】vertexFor 的网格合并是顺序相关的，而增量并入的
   * 折线顺序与 sources 的追加顺序相同，所以顶点编号、边、合并结果都和
   * `new RoadNetworkEngine(sources)` 一模一样，只是不再重算已有折线。
   */
  addSourceLine(line: RoadSourceLine): void {
    const idx: number = this.sourceSpeed.length
    const v: number = line.avgSpeedMps
    this.sourceSpeed.push(Number.isFinite(v) && v > 1 ? v : 0)
    this.addLine(line, idx)
    this.sourceLineCount = this.sourceSpeed.length
    // 反向邻接缓存失效：下次连通性预检会按新边表重建（O(E)，比全量建图便宜两个数量级）
    this.revFrom = null
    this.revEdge = null
  }

  /** 顶点数（0 表示图是空的，搜索一律返回 null） */
  nodeCount(): number {
    return this.nodes.length
  }

  /** 边数 */
  edgeCount(): number {
    return this.edges.length
  }

  /** 取顶点（调用方保证 id 合法） */
  node(id: number): RoadNode {
    return this.nodes[id]
  }

  /** 取边（调用方保证 id 合法） */
  edge(id: number): RoadEdge {
    return this.edges[id]
  }

  /**
   * 该边所属源路线的平均速度（米/秒）；取不到返回 0，由调用方回落到全图均值。
   *
   * 【为什么要按源路线取】同一次 navi 规划返回的折线，其 distance/duration
   * 就是这段路真实的通行速度。用全图统一平均速度会让高速路段和拥堵小路同价，
   * 时间代价也就失去了区分能力。
   */
  edgeSpeedMps(id: number): number {
    if (id < 0 || id >= this.edges.length) {
      return 0
    }
    const idx: number = this.edges[id].sourceRouteIndex
    if (idx < 0 || idx >= this.sourceSpeed.length) {
      return 0
    }
    return this.sourceSpeed[idx]
  }

  /**
   * 把一条源折线压进图里：
   * 逐点取"最近的已存在顶点（12 米内）或新建顶点"，相邻两点之间加一条有向边。
   *
   * 【为什么要按段判定路名】navi 的 roads 段是有序的，段的起终点就是路口。
   * 建边时不知道当前点落在哪一段里，就用"点到段中点距离最近"来归属——
   * 路名只用于日志与将来扩展，归属错一段不影响拓扑正确性，
   * 因此这里用最省事的近似，不做事先的分段对齐。
   */
  private addLine(line: RoadSourceLine, routeIdx: number): void {
    const poly: Array<mapCommon.LatLng> = line.polyline
    if (poly.length < 2) {
      return
    }
    // 首点允许合并正常路口；图只生成搜索建议，平行路/立交是否可行驶由最终 navi 复核。
    // 首点强制路名会把同一路口拆成多个节点，导致原有候选路径消失。
    let prevNodeId: number = this.vertexFor(poly[0], '')
    for (let i = 0; i + 1 < poly.length; i++) {
      const name: string = RoadNetworkEngine.roadNameAt(poly[i], poly[i + 1], line.segments)
      const cur: number = this.vertexFor(poly[i + 1], name)
      const lenM: number = RoadNetworkEngine.planeDistM(poly[i], poly[i + 1])
      // 自环（合并到同一顶点）丢弃：零长度边会让最短路算法出现无意义的循环
      if (cur !== prevNodeId && lenM > 0.5) {
        const edgeId: number = this.edges.length
        this.edges.push({
          id: edgeId, from: prevNodeId, to: cur, lengthM: lenM,
          roadName: name, sourceRouteIndex: routeIdx
        })
        this.nodes[prevNodeId].outEdges.push(edgeId)
      }
      prevNodeId = cur
    }
  }

  /**
   * 取一个坐标对应的顶点：12 米内已有则复用，否则新建。
   *
   * 【合并约束】纯按距离合并无法区分平行路、立交与真实路口：
   * 两条平行路的折线点相距 <12 米时被并成同一顶点，A 路的入边与 B 路的
   * 出边共享顶点——图搜索就得到一条现实中不存在的"换道连接"。
   * 因此附加路名约束：双方都带路名且路名不同的点不合并
   * （真实路口两侧路段通常同名或至少一方缺路名；平行路/立交路名不同）。
   * 路名缺失（空串）时不阻断合并，保持原有兼容性。
   */
  private vertexFor(p: mapCommon.LatLng, roadName: string): number {
    const col: number = Math.floor((p.longitude - this.originLon) / this.cellDeg)
    const row: number = Math.floor((p.latitude - this.originLat) / this.cellDeg)
    const merge2: number = NODE_MERGE_M * NODE_MERGE_M
    // 查 3×3 邻域：两个点的真实距离可能小于 12 米却落在相邻格里，
    // 只查本格会漏掉本该合并的顶点（格子边界附近的点尤其容易）
    for (let dc = -1; dc <= 1; dc++) {
      for (let dr = -1; dr <= 1; dr++) {
        const bucket: Array<number> | undefined = this.nodeGrid.get((col + dc) + ',' + (row + dr))
        if (bucket === undefined) {
          continue
        }
        for (let b = 0; b < bucket.length; b++) {
          const exist: RoadNode = this.nodes[bucket[b]]
          if (RoadNetworkEngine.planeDist2M(exist.position, p) > merge2) {
            continue
          }
          if (roadName !== '' && this.nodeNameConflict(exist.id, roadName)) {
            // 平行路/立交：距离够近但不是同一条路，不合并
            continue
          }
          return exist.id
        }
      }
    }
    const id: number = this.nodes.length
    this.nodes.push({ id: id, position: { latitude: p.latitude, longitude: p.longitude }, outEdges: [] })
    const key: string = col + ',' + row
    const bucket: Array<number> | undefined = this.nodeGrid.get(key)
    if (bucket === undefined) {
      this.nodeGrid.set(key, [id])
    } else {
      bucket.push(id)
    }
    return id
  }

  /**
   * 已有顶点的全部入边/出边路名与 roadName 冲突（双方都非空且不同）时返回 true。
   * 任何一边缺路名都按不冲突处理：navi 的分段路名覆盖不全，
   * 拿不全的信息去拆点只会把真实路口拆断。
   */
  private nodeNameConflict(nodeId: number, roadName: string): boolean {
    for (let i = 0; i < this.edges.length; i++) {
      const e: RoadEdge = this.edges[i]
      if (e.from !== nodeId && e.to !== nodeId) {
        continue
      }
      if (e.roadName !== '' && e.roadName !== roadName) {
        return true
      }
    }
    return false
  }

  /**
   * 连通性预检：在给定禁边/禁点约束下，from 能否到达 to。
   *
   * 【为什么值得做】A* 在"根本到不了"的情况下，必须把整个可达状态空间探完
   * 才能确认失败。实测这类失败搜索每次要 3000 次状态展开、80~130ms（模拟器）；
   * 而一次反向 BFS 只遍历一遍边表（几千次比较），快一到两个数量级。
   *
   * 【语义等价，不改变结果】顶点级都不可达时，状态级 (顶点, 进入边) 必然也不可达；
   * 反过来本函数返回 true 时仍然交给 A* 去搜。所以它只把"注定无解"的搜索提前判掉，
   * 不会让原本能搜到的路线消失。
   *
   * @param bannedEdges 本次搜索禁止经过的边（Yen 的偏离点约束），null = 无约束
   * @param bannedNodes 本次搜索禁止进入的顶点，null = 无约束
   */
  canReach(from: number, to: number, bannedEdges: Set<number> | null,
    bannedNodes: Set<number> | null): boolean {
    if (from === to) {
      return true
    }
    if (from < 0 || to < 0 || from >= this.nodes.length || to >= this.nodes.length) {
      return false
    }
    if (this.revFrom === null || this.revEdge === null) {
      this.ensureReverse()
    }
    const rf: Array<Array<number>> = this.revFrom !== null ? this.revFrom : []
    const re: Array<Array<number>> = this.revEdge !== null ? this.revEdge : []
    const seen: Set<number> = new Set<number>()
    const queue: Array<number> = [to]
    seen.add(to)
    let head: number = 0
    while (head < queue.length) {
      const cur: number = queue[head]
      head++
      const froms: Array<number> = rf[cur]
      const eids: Array<number> = re[cur]
      for (let i = 0; i < froms.length; i++) {
        if (bannedEdges !== null && bannedEdges.has(eids[i])) {
          continue
        }
        const prev: number = froms[i]
        // 起点本身不做禁点判定：A* 只检查"要进入的顶点"是否被禁，起点总是允许展开
        if (prev === from) {
          return true
        }
        if (bannedNodes !== null && bannedNodes.has(prev)) {
          continue
        }
        if (seen.has(prev)) {
          continue
        }
        seen.add(prev)
        queue.push(prev)
      }
    }
    return false
  }

  /** 懒建反向邻接表（边数 + 顶点数规模，一次 O(E)） */
  private ensureReverse(): void {
    if (this.revFrom !== null && this.revEdge !== null) {
      return
    }
    const rf: Array<Array<number>> = []
    const re: Array<Array<number>> = []
    for (let i = 0; i < this.nodes.length; i++) {
      rf.push([])
      re.push([])
    }
    for (let e = 0; e < this.edges.length; e++) {
      const edge: RoadEdge = this.edges[e]
      rf[edge.to].push(edge.from)
      re[edge.to].push(edge.id)
    }
    this.revFrom = rf
    this.revEdge = re
  }

  /** 找距 p 最近的顶点（用于把起点/终点/摄像头挂到图上）；超出 maxM 返回 -1 */
  nearestNode(p: mapCommon.LatLng, maxM: number): number {
    if (this.nodes.length === 0) {
      return -1
    }
    const col: number = Math.floor((p.longitude - this.originLon) / this.cellDeg)
    const row: number = Math.floor((p.latitude - this.originLat) / this.cellDeg)
    // 逐圈外扩搜索：先搜 1 圈、2 圈……直到找到候选或超出 maxM 对应的圈数。
    // 不能只搜固定几圈——城区路线稀疏时 12 米格子里可能一个顶点都没有，
    // 固定圈数会误判"这附近没有路"。
    const maxCells: number = Math.ceil(maxM / NODE_MERGE_M) + 1
    let bestId: number = -1
    let bestDist2: number = maxM * maxM
    for (let ring = 0; ring <= maxCells; ring++) {
      let foundInRing: boolean = false
      for (let dc = -ring; dc <= ring; dc++) {
        for (let dr = -ring; dr <= ring; dr++) {
          // 只处理当前圈的边框（内圈已经搜过）
          if (ring > 0 && Math.abs(dc) !== ring && Math.abs(dr) !== ring) {
            continue
          }
          const bucket: Array<number> | undefined = this.nodeGrid.get((col + dc) + ',' + (row + dr))
          if (bucket === undefined) {
            continue
          }
          foundInRing = true
          for (let b = 0; b < bucket.length; b++) {
            const n: RoadNode = this.nodes[bucket[b]]
            const d2: number = RoadNetworkEngine.planeDist2M(n.position, p)
            if (d2 < bestDist2) {
              bestDist2 = d2
              bestId = n.id
            }
          }
        }
      }
      // 找到之后再多搜一圈确认：相邻圈里可能有更近的顶点，
      // 只搜到第一个命中的圈就停，容易挑到"刚好被格边界切开"的次优顶点
      if (bestId >= 0 && !foundInRing) {
        break
      }
    }
    return bestId
  }

  /** 点到某条边的横向距离（米）：把边当线段做投影 */
  static edgeOffsetM(p: mapCommon.LatLng, from: mapCommon.LatLng, to: mapCommon.LatLng): number {
    const cosLat: number = Math.cos(p.latitude * DEG_TO_RAD)
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = cosLat * DEG_TO_RAD * EARTH_RADIUS_M
    const ax: number = (from.longitude - p.longitude) * kLon
    const ay: number = (from.latitude - p.latitude) * kLat
    const bx: number = (to.longitude - p.longitude) * kLon
    const by: number = (to.latitude - p.latitude) * kLat
    const dx: number = bx - ax
    const dy: number = by - ay
    const len2: number = dx * dx + dy * dy
    if (len2 <= 0) {
      return Math.sqrt(ax * ax + ay * ay)
    }
    let t: number = -(ax * dx + ay * dy) / len2
    if (t < 0) {
      t = 0
    } else if (t > 1) {
      t = 1
    }
    const cx: number = ax + t * dx
    const cy: number = ay + t * dy
    return Math.sqrt(cx * cx + cy * cy)
  }

  /** 两点平面距离（米） */
  static planeDistM(a: mapCommon.LatLng, b: mapCommon.LatLng): number {
    return Math.sqrt(RoadNetworkEngine.planeDist2M(a, b))
  }

  static planeDist2M(a: mapCommon.LatLng, b: mapCommon.LatLng): number {
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = Math.cos(a.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
    const dy: number = (b.latitude - a.latitude) * kLat
    const dx: number = (b.longitude - a.longitude) * kLon
    return dx * dx + dy * dy
  }

  /** 一段边归属的路名：取"段中点距边中点最近"的那一段 */
  private static roadNameAt(a: mapCommon.LatLng, b: mapCommon.LatLng,
    segments?: Array<RoadSourceSegment>): string {
    if (segments === undefined || segments.length === 0) {
      return ''
    }
    const midLat: number = (a.latitude + b.latitude) * 0.5
    const midLon: number = (a.longitude + b.longitude) * 0.5
    let best: string = ''
    let bestDist2: number = Number.MAX_VALUE
    for (let i = 0; i < segments.length; i++) {
      const s: RoadSourceSegment = segments[i]
      const segMidLat: number = (s.start.latitude + s.end.latitude) * 0.5
      const segMidLon: number = (s.start.longitude + s.end.longitude) * 0.5
      const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
      const kLon: number = Math.cos(midLat * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
      const dy: number = (segMidLat - midLat) * kLat
      const dx: number = (segMidLon - midLon) * kLon
      const d2: number = dx * dx + dy * dy
      if (d2 < bestDist2) {
        bestDist2 = d2
        best = s.name
      }
    }
    return best
  }
}
