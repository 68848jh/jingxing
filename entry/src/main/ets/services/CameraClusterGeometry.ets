/**
 * 京行 - 摄像头簇几何预判
 *
 * 【职责】给定一条参考路线上的命中序列（已由 RiskAnalyzer 分好簇），
 * 为每个簇算出"该往哪一侧绕"这句结论：簇中心、簇的主方向、左/右侧净空、
 * 推荐绕行侧、需要往哪个方位发探测点。
 *
 * 【为什么需要它】
 * 旧流程是"盲试"：起点往 8 个方向各发一次 navi 请求，谁的结果好就用谁。
 * 8 个方向 × 每次 2~4 秒，扫描预算（AVOID_LEGACY_MAX_PLANS = 8）一眨眼就烧完，
 * 后面真正该做的按簇布点根本没机会执行。而且盲扫不知道"摄像头在哪一侧"，
 * 常常在绕着摄像头的那一侧反复试错。
 *
 * 本模块把"该绕哪边"从试错变成推算：
 *   - 簇中心 = 簇内摄像头的形心（不是路线上的点，是摄像头本体的位置）；
 *   - 主方向 = 簇内命中点的行进方向按弧长加权平均（长直路段稳定，转弯段可信度低）；
 *   - 左/右侧 = 相对主方向的法向两侧，各用一个"侧向探针"测净空；
 *   - 推荐侧 = 净空更大、且确实能躲开 RISK_RADIUS_M 的那一侧。
 *
 * 【纯函数】不做 IO、不发网络请求、不依赖全局状态。
 * 同样的 RiskCluster 输入必得同样的判断，便于单独验证与日志复现。
 */

import { mapCommon } from '@kit.MapKit'
import { CameraSpatialEngine } from './CameraSpatialEngine'
import { RiskCluster, RiskHit } from './RiskAnalyzer'

/** 风险半径（米）：与搜索器、评估器保持一致，横向探针要越过它才算"躲开" */
const RISK_RADIUS_M: number = 150
/**
 * 侧向探针距离（米）。
 *
 * 取 240（= 风险半径 × 1.6）：探针必须明显越过风险圈，才能说明
 * "那个方向上确实有一条能脱离摄像头的通道"。取 150 时探针恰好压在
 * 判定圈边界上，净空算出来永远在 0~5 米抖动，区分不出左右侧。
 */
const PROBE_SIDE_M: number = 240
/**
 * "小路尺度"侧向探针距离（米）。
 *
 * 【为什么必须另给一档近距探针】240 米是"整条街绕出去"的尺度，探针会被 navi 吸到
 * 隔一条街的路上，得到的是几公里的绕行——那不是用户要的。
 * 城区辅路、机非混行巷子的中心线通常在主路中线两侧 40~80 米，
 * 取 70 米正好落在"贴着的下一条路"上：navi 把探针吸到那条路，返回的折线就带着它，
 * 并入路网图后 A* 才能选"贴着走的小路"，而不是"绕出去"。
 */
const PROBE_NEAR_M: number = 70
/**
 * "贴边档"侧向探针距离（米）：主路旁边那条辅路。
 *
 * 【为什么必须比 NEAR 更近】NEAR=70 是按"辅路在主路中线两侧 40~80 米"设的，
 * 但实测城区辅路紧贴主路：主路中心线到辅路中心线只有 15~25 米
 * （路面边缘相距 5 米时，中心线间距约 15~17 米）。
 * 70 米的探针会**越过辅路**落到隔一条街的位置，navi 吸过去得到几公里绕行，
 * 而用户手动加的"就在旁边"的辅路点从来没被探到过。
 *
 * 取 22：落在"主路中心线 → 辅路中心线 15~25 米"这段区间的中部，
 * 同时明显大于主辅分界 CARRIAGEWAY_SIDE_WIDTH_M=10（判定侧认为"已经不在主路上"的距离），
 * 两侧判据方向一致：探针摆到辅路上，判定也认这条路不算撞上主路设备。
 * 太小（≤10）会被判成"还在主路上"，navi 直接吸回主路，等于没探。
 */
const PROBE_SHOULDER_M: number = 22
/**
 * 递进探针的距离档（米）：从簇中心沿法向依次外扩。
 *
 * 【为什么要一组档位，而不是一个固定值】固定 22 / 70 / 240 米全是**猜的**：
 * 22 米假设"辅路紧贴主路"，实测在育知东路完全不成立——那条路车行道本身就
 * 覆盖 ±22 米，探到 22 米还在同一条路上，navi 返回的路名仍是"育知东路"。
 * 70 米又跳过辅路、落到隔一条街。**真正的判据不是距离，是"路名变了没有"。**
 *
 * 所以这里只提供一组候选距离，由上层（RouteService）逐个当途经点去问 navi，
 * 用返回折线在探针处的**路名是否与主路不同**来决定"跨出去没有"：
 * 一旦路名变了就是找到了隔壁那条路，停；路名没变就继续往外一档。
 * 距离档从 12 米（判定口径）起，约按 1.6 倍递进，到 120 米覆盖"隔一条街"。
 */
const PROBE_LADDER_M: Array<number> = [12, 22, 35, 55, 80, 120]
/**
 * 主方向可信度阈值（度）：簇内方向变化小于它才算"直路段"。
 *
 * 取 45：城区路口转弯多在 90° 量级，45° 以内基本是缓弯或折线抖动，
 * 沿"平均方向"取法向仍然指向道路两侧；超过 45° 说明簇跨了一个转角，
 * 左右侧的说法本身就不成立，此时不硬给方向建议。
 */
const STRAIGHT_MAX_HEADING_DEG: number = 45
/**
 * "明显能绕开"的净空门槛（米）。
 *
 * 取 RISK_RADIUS_M + 30 = 180：探针自身离最近摄像头要超过风险圈 30 米，
 * 才算这条路真的躲开了，而不是贴着判定圈边缘走。
 */
const CLEAR_ENOUGH_M: number = RISK_RADIUS_M + 30
/**
 * 左右侧净空的最小差值（米）：差值不到它算"两侧一样"，不硬分左右。
 *
 * 取 40：城区平行道路间距常在 250~400 米，两侧探针净空差通常上百米；
 * 差值低于 40 说明两侧差不多远（比如摄像头就在路中央的宽路口），
 * 这时候报"左/右"是伪精确，交回给角度扫描试探更诚实。
 */
const SIDE_MARGIN_M: number = 40

/** 绕行侧：1 = 左（相对行进方向的左手侧），-1 = 右，0 = 分不出 / 两侧都不通 */
export type DetourSide = 1 | 0 | -1

/** 一个摄像头簇的几何预判结果 */
export interface ClusterBearing {
  /** 簇标识（沿用 RiskCluster.id） */
  clusterId: string
  /** 簇中心坐标：簇内摄像头的形心 */
  center: mapCommon.LatLng
  /** 主方向单位向量 [east, north]（按弧长加权平均的行进方向） */
  headingEast: number
  headingNorth: number
  /** 主方向的置信度（0~1）：1 = 直路，0 = 簇内方向混乱 */
  headingConfidence: number
  /** 左侧探针坐标与净空 */
  leftProbe: mapCommon.LatLng
  leftClearM: number
  /** 右侧探针坐标与净空 */
  rightProbe: mapCommon.LatLng
  rightClearM: number
  /** 左侧"小路尺度"探针（距簇中心 PROBE_NEAR_M）：贴着走的下一条路 */
  leftNearProbe: mapCommon.LatLng
  /** 右侧"小路尺度"探针 */
  rightNearProbe: mapCommon.LatLng
  /**
   * 左侧"贴边档"探针（距簇中心 PROBE_SHOULDER_M）：主路旁边那条辅路。
   *
   * 【为什么还要比 NEAR 更近一档】NEAR 档取 70 米，是按"辅路中心线在主路中线
   * 两侧 40~80 米"设的。但实测城区主干道辅路紧贴主路，中心线间距只有 15~25 米，
   * 70 米的探针直接越过了辅路、落到隔一条街的地方——navi 吸过去得到的是绕远，
   * 用户手动走的"旁边那条辅路"从来没被探到过（回龙观西大街 4757 就是这个）。
   * 这一档专治"辅路就在旁边，但探针跳过去了"。
   */
  leftShoulderProbe: mapCommon.LatLng
  /** 右侧"贴边档"探针 */
  rightShoulderProbe: mapCommon.LatLng
  /**
   * 左右两侧的**递进探针**：沿法向按 PROBE_LADDER_M 依次外扩的一组坐标。
   * 上层逐个拿去问 navi，**按"路名是否变化"停**，而不是按固定距离猜。
   * 这才是"找到隔壁那条路"的正确做法——距离是猜的，路名是事实。
   */
  leftLadderProbes: Array<mapCommon.LatLng>
  /** 右侧递进探针 */
  rightLadderProbes: Array<mapCommon.LatLng>
  /** 推荐绕行侧 */
  preferredSide: DetourSide
  /** 推荐侧的探针净空（分不出侧时为两侧较大值） */
  preferredClearM: number
  /** 推荐侧是否"明显能绕开"（净空 ≥ CLEAR_ENOUGH_M） */
  viable: boolean
  /** 一句人话结论，直接进日志 */
  reason: string
}

/** 预判整体结果：逐簇结论 + 给方向扫描用的探测方位建议 */
export interface BearingPlan {
  /** 逐簇预判（按"点位最多优先"排序后的顺序） */
  bearings: Array<ClusterBearing>
  /**
   * 建议探测的方位角（度，0 = 正北，顺时针）。
   * 只包含"有簇指向"的方位，已按出现次数去重排序——次数多者先探。
   */
  probeAzimuths: Array<number>
  /**
   * 与 probeAzimuths 同序的推荐侧探针坐标。
   * 上层拿它直接当 navi 途经点——这是唯一能把"横向小路"带进路网图的入口。
   */
  probePoints: Array<mapCommon.LatLng>
  /**
   * 与 probePoints 同序的归属信息：这个探针属于哪个簇（bearings 下标）。
   * 上层用它做"路名一变就停"——同簇同侧探出隔壁那条路后，更远的档不必再问。
   * -1 表示不是按簇摆的（方位扫描兜底），此时不能做跳过判断。
   */
  probeClusterOf: Array<number>
  /**
   * 与 probePoints 同序：+1 表示簇左侧，-1 表示右侧，0 表示居中/不限侧。
   * 与 probeClusterOf 一起构成"同一侧"的判定。
   */
  probeSideOf: Array<number>
  /** 有多少个簇给出了明确侧别（诊断） */
  decidedCount: number
  /** 汇总描述，直接进日志 */
  summary: string
}

/** 把命中点转成局部平面米制坐标：[east, north]（相对 origin） */
function toPlane(p: mapCommon.LatLng, origin: mapCommon.LatLng): Array<number> {
  const cosLat: number = Math.cos(origin.latitude * Math.PI / 180)
  const eastM: number = (p.longitude - origin.longitude) * cosLat * 111320
  const northM: number = (p.latitude - origin.latitude) * 111320
  return [eastM, northM]
}

/** 局部平面米制偏移 → 坐标 */
function fromPlane(origin: mapCommon.LatLng, eastM: number, northM: number): mapCommon.LatLng {
  const cosLat: number = Math.max(0.1, Math.cos(origin.latitude * Math.PI / 180))
  return {
    latitude: origin.latitude + northM / 111320,
    longitude: origin.longitude + eastM / (111320 * cosLat)
  }
}

/** 方位角（度，0 = 正北，顺时针）→ 单位向量 [east, north] */
function azimuthToVector(azimuthDeg: number): Array<number> {
  const rad: number = azimuthDeg * Math.PI / 180
  return [Math.sin(rad), Math.cos(rad)]
}

/** 单位向量 [east, north] → 方位角（度，0 = 正北，顺时针，范围 [0,360)） */
function vectorToAzimuth(east: number, north: number): number {
  const deg: number = Math.atan2(east, north) * 180 / Math.PI
  return deg < 0 ? deg + 360 : deg
}

/**
 * 侧向探针的净空：探针点到"最近点位"的距离。
 *
 * 【必须把周边点位一起算进来，否则这是个自证循环】
 * 探针本来就摆在距簇中心 PROBE_SIDE_M（240 米）的位置上，只对簇内点位量距离，
 * 结果恒等于 240 —— 左右两侧永远相等，`decidedCount` 恒为 0，
 * 预判层等于完全失效（实测日志：`[c3289 无法分侧(conf=1.00 L/240m R/240m)]`，
 * 之后每次都退回"从起点盲扫 8 个方位"）。
 *
 * 真正要问的是："往这一侧绕出去以后，附近还有没有别的点位等着我"。
 * 所以净空必须对**周边所有活跃点位**取最小距离：一侧空、另一侧 60 米外还有一台，
 * 两侧才拉得开差距，推荐侧才有意义。
 *
 * @param others 周边活跃点位坐标（已对齐到底图坐标系）。可为空，为空时退化为只看簇内。
 */
function clearanceOfProbe(probe: mapCommon.LatLng, cluster: RiskCluster,
  others: Array<mapCommon.LatLng>): number {
  let minD2: number = Number.MAX_VALUE
  for (let i = 0; i < cluster.hits.length; i++) {
    // planeDist2M 返回的是**平方距离**（函数名里的 2 就是平方），必须开方才是米。
    // 直接当米用会让净空虚高成千上万倍，"明显能绕开"的门槛完全失效。
    const d2: number = CameraSpatialEngine.planeDist2M(probe, cluster.hits[i].camera)
    if (d2 < minD2) {
      minD2 = d2
    }
  }
  for (let i = 0; i < others.length; i++) {
    const d2: number = CameraSpatialEngine.planeDist2M(probe, others[i])
    if (d2 < minD2) {
      minD2 = d2
    }
  }
  return minD2 === Number.MAX_VALUE ? 0 : Math.sqrt(minD2)
}

/**
 * 对一个簇做几何预判。
 *
 * @param cluster 风险簇（RiskAnalyzer 产出）
 * @param azimuthBiasDeg 附加方位偏转（度）：绕行方向在"正侧向"基础上再偏一点，
 *        用于探测点不必严格垂直时的微调；0 = 正侧向
 */
function bearingOfCluster(cluster: RiskCluster,
  others: Array<mapCommon.LatLng>): ClusterBearing {
  // ── ① 簇中心：摄像头本体的形心 ────────────────────────────────
  // 用摄像头坐标而不是路线上的投影点：我们要绕开的是摄像头，
  // 而不是"路线上离摄像头最近的那个点"，后者在辅路场景会偏到几十米外。
  const firstHit: RiskHit = cluster.hits[0]
  const origin: mapCommon.LatLng = firstHit.camera
  let sumE: number = 0
  let sumN: number = 0
  for (let i = 0; i < cluster.hits.length; i++) {
    const pl: Array<number> = toPlane(cluster.hits[i].camera, origin)
    sumE += pl[0]
    sumN += pl[1]
  }
  const n: number = Math.max(1, cluster.hits.length)
  const center: mapCommon.LatLng = fromPlane(origin, sumE / n, sumN / n)

  // ── ② 主方向：按弧长加权平均的行进方向 ──────────────────────
  // 简单算术平均会让"折线在弯道上被切成很多小段"的那一侧占主导；
  // 按相邻命中点的弧长差加权，才等于"车实际沿哪条线开过来的平均朝向"。
  let wSum: number = 0
  let hE: number = 0
  let hN: number = 0
  for (let i = 0; i < cluster.hits.length; i++) {
    const h: RiskHit = cluster.hits[i]
    let w: number = 1
    if (i > 0) {
      const gap: number = h.arclenM - cluster.hits[i - 1].arclenM
      w = isFinite(gap) && gap > 0 ? gap : 1
    }
    hE += h.dirEast * w
    hN += h.dirNorth * w
    wSum += w
  }
  let headingE: number = 0
  let headingN: number = 0
  if (wSum > 0) {
    const len: number = Math.sqrt(hE * hE + hN * hN)
    if (len > 1e-9) {
      headingE = hE / len
      headingN = hN / len
    }
  }
  // 方向退化（点位上没有有效行进方向）：退化为"从起点指向簇中心"，
  // 至少给一个可用的左右侧基准，而不是直接放弃
  if (headingE === 0 && headingN === 0) {
    const pl: Array<number> = toPlane(center, origin)
    const len: number = Math.sqrt(pl[0] * pl[0] + pl[1] * pl[1])
    if (len > 1e-9) {
      headingE = pl[0] / len
      headingN = pl[1] / len
    } else {
      headingE = 1
      headingN = 0
    }
  }
  // 置信度：簇内方向变化越小越可信
  const confidence: number = Math.max(0,
    1 - cluster.headingChangeDeg / STRAIGHT_MAX_HEADING_DEG)

  // ── ③ 左右侧探针：相对主方向的法向 ──────────────────────────
  // 左手侧 = 行进方向逆时针转 90°。平面坐标 (east, north) 下，
  // 北向 heading (0,1) 的左侧应为西 (-1,0)：旋转公式 (e,n) → (-n, e)。
  // 此前写成 (n,-e) 得到的是东侧——北向的"左侧"被放到了东边，
  // 推荐侧、探针目标、左右投票全部反向。
  //
  // 【探针必须从簇中心坐标起算】sumE/sumN 已经是相对 origin 的形心偏移，
  // 若再交给 fromPlane(origin, ...) 就等于把偏移当绝对坐标又加了一次——
  // 实测探针被推到 94 公里外，净空恒为"到摄像头的绝对距离"，
  // 左右侧永远相等（L/94409m R/94412m），预判完全失效。
  const leftE: number = -headingN
  const leftN: number = headingE
  const leftProbe: mapCommon.LatLng = fromPlane(center,
    leftE * PROBE_SIDE_M, leftN * PROBE_SIDE_M)
  const rightProbe: mapCommon.LatLng = fromPlane(center,
    -leftE * PROBE_SIDE_M, -leftN * PROBE_SIDE_M)
  const leftClear: number = clearanceOfProbe(leftProbe, cluster, others)
  const rightClear: number = clearanceOfProbe(rightProbe, cluster, others)
  // 近距探针：同样从簇中心起算，只是半径小到"下一条路"的尺度
  const leftNearProbe: mapCommon.LatLng = fromPlane(center,
    leftE * PROBE_NEAR_M, leftN * PROBE_NEAR_M)
  const rightNearProbe: mapCommon.LatLng = fromPlane(center,
    -leftE * PROBE_NEAR_M, -leftN * PROBE_NEAR_M)
  // 贴边探针：主路旁边那条辅路（见 PROBE_SHOULDER_M 说明）
  const leftShoulderProbe: mapCommon.LatLng = fromPlane(center,
    leftE * PROBE_SHOULDER_M, leftN * PROBE_SHOULDER_M)
  const rightShoulderProbe: mapCommon.LatLng = fromPlane(center,
    -leftE * PROBE_SHOULDER_M, -leftN * PROBE_SHOULDER_M)
  // 递进探针：沿法向按 PROBE_LADDER_M 依次外扩，两侧都生成。
  // 上层用它做"路名一变就停"的扫描，见 PROBE_LADDER_M 的说明。
  const leftLadderProbes: Array<mapCommon.LatLng> = []
  const rightLadderProbes: Array<mapCommon.LatLng> = []
  for (let li = 0; li < PROBE_LADDER_M.length; li++) {
    const rM: number = PROBE_LADDER_M[li]
    leftLadderProbes.push(fromPlane(center, leftE * rM, leftN * rM))
    rightLadderProbes.push(fromPlane(center, -leftE * rM, -leftN * rM))
  }

  // ── ④ 推荐侧 ────────────────────────────────────────────────
  // 规则：两侧净空差不足 SIDE_MARGIN_M 就不硬分（0）；
  //      否则取净空大的那一侧，并检查它是否"明显能绕开"。
  let preferredSide: DetourSide = 0
  let preferredClear: number = 0
  const diff: number = leftClear - rightClear
  if (Math.abs(diff) >= SIDE_MARGIN_M) {
    preferredSide = diff > 0 ? 1 : -1
    preferredClear = diff > 0 ? leftClear : rightClear
  } else {
    preferredClear = leftClear > rightClear ? leftClear : rightClear
  }
  // 转弯段的左右侧说法本身不成立：置信度太低时把侧别降级为 0，
  // 但保留探针净空供上层判断"这一簇是不是根本没通道"
  if (confidence < 0.25) {
    preferredSide = 0
  }
  const viable: boolean = preferredClear >= CLEAR_ENOUGH_M
  let reason: string = ''
  if (preferredSide === 0) {
    reason = '无法分侧(conf=' + confidence.toFixed(2) + ' L/'
      + Math.round(leftClear) + 'm R/' + Math.round(rightClear) + 'm)'
  } else if (viable) {
    reason = (preferredSide > 0 ? '左' : '右') + '侧可绕('
      + Math.round(preferredClear) + 'm, ' + Math.round(Math.abs(diff)) + 'm 优势)'
  } else {
    reason = (preferredSide > 0 ? '左' : '右') + '侧较大但不足('
      + Math.round(preferredClear) + 'm < ' + CLEAR_ENOUGH_M + 'm)'
  }
  return {
    clusterId: cluster.id,
    center: center,
    headingEast: headingE,
    headingNorth: headingN,
    headingConfidence: confidence,
    leftProbe: leftProbe,
    leftClearM: leftClear,
    rightProbe: rightProbe,
    rightClearM: rightClear,
    leftNearProbe: leftNearProbe,
    rightNearProbe: rightNearProbe,
    leftShoulderProbe: leftShoulderProbe,
    rightShoulderProbe: rightShoulderProbe,
    leftLadderProbes: leftLadderProbes,
    rightLadderProbes: rightLadderProbes,
    preferredSide: preferredSide,
    preferredClearM: preferredClear,
    viable: viable,
    reason: reason
  }
}

/**
 * 对一整批簇做预判，并汇总出"该往哪些方位发探测点"。
 *
 * @param clusters 已按"点位最多优先"排好序的簇（sortClustersByWeight 的输出）
 * @param origin 行程起点（算探测方位时的参考点）
 * @param destination 行程终点
 * @returns 逐簇结论 + 方位建议
 *
 * 【探测方位怎么算】对每个"能分侧且能绕开"的簇，取"从起点指向该簇推荐侧探针"
 * 的方位角，四舍五入到 45° 的整数倍。这样得到的方位是**有依据的**，
 * 不再是 8 个方向平摊；上层只探这几个方位，省下的预算留给按簇布点。
 */
export function planClusterBearings(clusters: Array<RiskCluster>,
  origin: mapCommon.LatLng, destination: mapCommon.LatLng,
  others: Array<mapCommon.LatLng>): BearingPlan {
  const bearings: Array<ClusterBearing> = []
  const azimuthVotes: Map<number, number> = new Map<number, number>()
  let decided: number = 0
  for (let i = 0; i < clusters.length; i++) {
    const b: ClusterBearing = bearingOfCluster(clusters[i], others)
    bearings.push(b)
    if (b.preferredSide === 0) {
      continue
    }
    decided++
    // 只用"能绕开"的簇投票：绕不开的簇也去探，只会得到又一条贴线的路线
    if (!b.viable) {
      continue
    }
    const target: mapCommon.LatLng = b.preferredSide > 0 ? b.leftProbe : b.rightProbe
    const pl: Array<number> = toPlane(target, origin)
    const az: number = vectorToAzimuth(pl[0], pl[1])
    // 吸附到 45° 整数倍：探测方位不需要那么精确，取整后同侧多簇会合并成一次探测。
    // 取模必须对"乘完再取整"的结果做，否则 360° 会漏成一个单独的方位。
    const snapped: number = Math.round(az / 45) * 45 % 360
    const prev: number | undefined = azimuthVotes.get(snapped)
    azimuthVotes.set(snapped, (prev === undefined ? 0 : prev) + 1)
  }
  // 按票数降序排（票数相同按方位角升序，保证结果可复现）
  const azimuths: Array<number> = []
  azimuthVotes.forEach((_votes: number, az: number) => {
    azimuths.push(az)
  })
  azimuths.sort((x: number, y: number): number => {
    const vx: number = azimuthVotes.get(x) === undefined ? 0 : (azimuthVotes.get(x) as number)
    const vy: number = azimuthVotes.get(y) === undefined ? 0 : (azimuthVotes.get(y) as number)
    if (vy !== vx) {
      return vy - vx
    }
    return x - y
  })
  // 探针点列表：上层按顺序拿它当 navi 途经点，预算用完即止。
  //
  // 【分三档，贴边在前】这是"走通旁边辅路"和"整条街绕出去"的分水岭：
  //   ⓪ 贴边档（PROBE_SHOULDER_M=22）：主路紧挨着的那条辅路。
  //      navi 把探针吸到辅路，折线只多走十几米就绕开了点位——这正是用户
  //      手动加途经点时做的事，只是算法从没试过这么近的距离。
  //   ① 近距档（PROBE_NEAR_M=70）：再往外一条路——机非混行巷子、平行小街。
  //   ② 远距档（PROBE_SIDE_M=240）：隔一条街，得到的是几公里的绕行。
  // 用户要的是⓪：能避开就行，不是越绕越好。三档严格按 ⓪①② 排，
  // 预算用完即止——所以预算一定先花在"最贴近、最可能直接解决问题"的那档上。
  //
  // 【同一档内按"轮"取，不按簇取完再取下一个簇】探测预算只有 2 次。
  // 按簇取会把预算全花在权重最高的那个簇上，后面几个簇一次都问不到——
  // 实测 2 次预算全打在 c1532 上，真正卡住交付的 4757 一次没探过。
  // 按轮展开后，2 次预算能覆盖 2 个簇。
  const probePoints: Array<mapCommon.LatLng> = []
  const probeClusterOf: Array<number> = []
  const probeSideOf: Array<number> = []
  const pushProbe = (p: mapCommon.LatLng, cluster: number, side: number): void => {
    probePoints.push(p)
    probeClusterOf.push(cluster)
    probeSideOf.push(side)
  }
  // ── ⓪ 递进档（最优先，按"路名变化"停）─────────────────────────
  // 这是取代"固定 22/70/240 米"的做法：距离全是猜的，只有"跨出这条路"才是真的。
  // 每个簇按推荐侧排两侧，同侧按距离档由近到远。上层拿到后逐个问 navi，
  // 一旦返回折线在探针处的路名与主路不同，就说明找到隔壁那条路了，后续更远的档不必再问。
  // 所以这里只需要把顺序排对：**近的在前、推荐侧在前**，让预算花在最有希望的位置上。
  const ladderClusters: Array<Array<mapCommon.LatLng>> = []
  const ladderSides: Array<Array<number>> = []
  for (let i = 0; i < bearings.length; i++) {
    const b: ClusterBearing = bearings[i]
    const seq: Array<mapCommon.LatLng> = []
    const sides: Array<number> = []
    const pushSide = (leftFirst: boolean): void => {
      const first: Array<mapCommon.LatLng> =
        leftFirst ? b.leftLadderProbes : b.rightLadderProbes
      const second: Array<mapCommon.LatLng> =
        leftFirst ? b.rightLadderProbes : b.leftLadderProbes
      const firstFlag: number = leftFirst ? 1 : -1
      // 两侧交替按距离档推进：先近档的两侧，再远档的两侧
      for (let r = 0; r < PROBE_LADDER_M.length; r++) {
        if (r < first.length) {
          seq.push(first[r])
          sides.push(firstFlag)
        }
        if (r < second.length) {
          seq.push(second[r])
          sides.push(-firstFlag)
        }
      }
    }
    if (b.preferredSide > 0) {
      pushSide(true)
    } else if (b.preferredSide < 0) {
      pushSide(false)
    } else {
      pushSide(b.leftClearM >= b.rightClearM)
    }
    ladderClusters.push(seq)
    ladderSides.push(sides)
  }
  let ladderRounds: number = 0
  for (let i = 0; i < ladderClusters.length; i++) {
    if (ladderClusters[i].length > ladderRounds) {
      ladderRounds = ladderClusters[i].length
    }
  }
  for (let round = 0; round < ladderRounds; round++) {
    for (let i = 0; i < ladderClusters.length; i++) {
      if (round < ladderClusters[i].length) {
        pushProbe(ladderClusters[i][round], i, ladderSides[i][round])
      }
    }
  }
  // 贴边档（原 ⓪'，固定 22 米）已并入上面的递进档第 2 档，不再重复推入。
  // ── ① 近距档 ────────────────────────────────────────────────
  // 每个簇的近距候选：分得出侧就只探那一侧；分不出侧就两侧都给，净空大的在前。
  //
  // 【为什么分不出侧就两侧都探】分不出侧恰恰说明"哪一侧有可走的路"几何上判断不了
  // ——那正是该问 navi 的问题。原来这里退回"从起点沿方位走 600 米"，落点跟簇无关，
  // 探完还是同一批走廊；贴着摄像头两侧各探一次，navi 会把探针吸到那一侧最近的道路上，
  // 那条路的折线随即进图，A* 才有"小路"这个选项。
  const nearClusters: Array<Array<mapCommon.LatLng>> = []
  const nearSides: Array<Array<number>> = []
  for (let i = 0; i < bearings.length; i++) {
    const b: ClusterBearing = bearings[i]
    const pair: Array<mapCommon.LatLng> = []
    const sides: Array<number> = []
    if (b.preferredSide > 0) {
      pair.push(b.leftNearProbe)
      sides.push(1)
    } else if (b.preferredSide < 0) {
      pair.push(b.rightNearProbe)
      sides.push(-1)
    } else if (b.leftClearM >= b.rightClearM) {
      pair.push(b.leftNearProbe)
      sides.push(1)
      pair.push(b.rightNearProbe)
      sides.push(-1)
    } else {
      pair.push(b.rightNearProbe)
      sides.push(-1)
      pair.push(b.leftNearProbe)
      sides.push(1)
    }
    nearClusters.push(pair)
    nearSides.push(sides)
  }
  let nearRounds: number = 0
  for (let i = 0; i < nearClusters.length; i++) {
    if (nearClusters[i].length > nearRounds) {
      nearRounds = nearClusters[i].length
    }
  }
  for (let round = 0; round < nearRounds; round++) {
    for (let i = 0; i < nearClusters.length; i++) {
      if (round < nearClusters[i].length) {
        pushProbe(nearClusters[i][round], i, nearSides[i][round])
      }
    }
  }
  // ── ② 远距档 ────────────────────────────────────────────────
  // 同样按轮展开；只在分得出侧时才给（分不出侧时给远距探针等于赌一侧，
  // 赌错就是几公里的绕行，不如不给）。
  for (let i = 0; i < bearings.length; i++) {
    const b: ClusterBearing = bearings[i]
    if (b.preferredSide > 0) {
      pushProbe(b.leftProbe, i, 1)
    } else if (b.preferredSide < 0) {
      pushProbe(b.rightProbe, i, -1)
    }
  }

  let summary: string = 'clusters=' + clusters.length + ' decided=' + decided
    + ' probeAz=[' + azimuths.join(',') + ']'
  for (let i = 0; i < bearings.length; i++) {
    summary += ' [' + bearings[i].clusterId + ' ' + bearings[i].reason + ']'
  }
  return {
    bearings: bearings, probeAzimuths: azimuths, probePoints: probePoints,
    probeClusterOf: probeClusterOf, probeSideOf: probeSideOf,
    decidedCount: decided, summary: summary
  }
}

/** 方位角 → 方位名（日志可读性） */
export function azimuthLabel(azimuthDeg: number): string {
  const names: Array<string> = ['北', '东北', '东', '东南', '南', '西南', '西', '西北']
  const idx: number = Math.round(((azimuthDeg % 360) + 360) % 360 / 45) % 8
  return names[idx]
}

/** 方位角 → 单位向量（对外暴露，供上层构造探测点） */
export function vectorOfAzimuth(azimuthDeg: number): Array<number> {
  return azimuthToVector(azimuthDeg)
}
