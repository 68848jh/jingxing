/**
 * 京行 - 风险聚类分析器
 *
 * 输入"路线上的在拍点位命中序列"（按弧长升序），输出风险簇划分。
 * 取代原来的固定间距聚类 AVOID_CLUSTER_GAP_M = 2500 米。
 *
 * 【为什么不用固定间距】
 * 固定 2500 把所有路段当同一种密度处理：
 *   - 点位稀疏的郊区段，两处相隔 2 公里其实是同一个走廊里的两个路口，被拆成两簇；
 *   - 点位密集的城区段，2.5 公里内挤了十几个点位，全塞进一簇只布一个途经点，
 *     中间那段根本压不住。
 * 改成按"当前命中点自身间距"推阈值：密的地方早拆簇、疏的地方晚拆簇。
 *
 * 【纯函数】本文件不做 IO、不碰网络、不依赖任何全局状态，
 * 同样的 RouteHit[] 输入必得同样的 RiskCluster[] 输出，便于单独验证。
 */

import { mapCommon } from '@kit.MapKit'

/**
 * 路线上的单次命中（与 RouteService.RouteHit 同构）。
 * 这里重新声明而不是 import，是为了让 RiskAnalyzer 不依赖 RouteService 的
 * 全部实现（RouteService 会 import 本文件，反向 import 会形成循环依赖）。
 * 结构完全一致，可以互相赋值。
 */
export interface RiskHit {
  /** 折线上的投影点 */
  point: mapCommon.LatLng
  /** 从起点沿折线到投影点的弧长（米） */
  arclenM: number
  /** 该段折线的行进方向单位向量（东分量） */
  dirEast: number
  /** 该段折线的行进方向单位向量（北分量） */
  dirNorth: number
  /** 摄像头本体坐标（对齐后） */
  camera: mapCommon.LatLng
  /** 摄像头到路线的实际距离（米） */
  cameraOffsetM: number
  /** 摄像头抓拍方向；无法解析为 undefined */
  captureDirection: string | undefined
  /** 命中点 → 摄像头本体 的单位向量（东分量）：判"是否正对镜头"用 */
  toCamEast: number
  /** 命中点 → 摄像头本体 的单位向量（北分量） */
  toCamNorth: number
}

/** 风险等级 */
export type RiskLevel = 'low' | 'medium' | 'high'

/** 一个风险簇 */
export interface RiskCluster {
  /** 簇标识：起始弧长取整，便于日志对照 */
  id: string
  /** 簇内全部命中（按弧长升序，原始对象引用，不复制、不丢弃） */
  hits: Array<RiskHit>
  /** 起始弧长（米） */
  startArclenM: number
  /** 结束弧长（米） */
  endArclenM: number
  /** 簇跨度（米）= endArclenM - startArclenM */
  spanM: number
  /** 簇内点位数 */
  hitCount: number
  /** 每公里点位数（本簇跨度内） */
  densityPerKm: number
  /** 相邻命中点间距的中位数（米）；单点位簇为 0 */
  medianGapM: number
  /** 相邻命中点间距最大值（米）；单点位簇为 0 */
  maxGapM: number
  /** 簇内路线方向变化角度（度，0~180）；用来判断这里是不是转弯段 */
  headingChangeDeg: number
  /** 本簇采用的动态聚类阈值（米） */
  adaptiveGapM: number
  /** 风险等级 */
  riskLevel: RiskLevel
}

/** 动态阈值下限（米）：再密的路段也至少隔 600 才拆，避免一簇一点位等于不聚类 */
const GAP_MIN_M: number = 600
/** 动态阈值上限（米）：与旧固定值对齐，稀疏路段不会因阈值过大吞掉整条线 */
const GAP_MAX_M: number = 2500
/** 中位数倍数：间距中位数的几倍算"明显断开" */
const MEDIAN_FACTOR: number = 2.5
/** 首个簇在算出动态阈值前使用的保守间距（米）：取上限，宁可少拆 */
const FIRST_GAP_M: number = GAP_MAX_M
/** 风险等级阈值：点位密度（个/公里） */
const DENSITY_HIGH_PER_KM: number = 8
const DENSITY_MEDIUM_PER_KM: number = 3
/** 风险等级阈值：簇内点位绝对值 */
const COUNT_HIGH: number = 5
const COUNT_MEDIUM: number = 3

/**
 * 按动态阈值把命中序列拆成风险簇。
 *
 * 拆分规则（顺序扫描，单趟）：
 *   1. 先看"当前簇已有点位"的间距中位数，算出动态阈值 G；
 *   2. 相邻两点的间距 > G 就断开，开新簇；
 *   3. 簇内点位少于 3 个时样本太少，中位数不可信，退回用首簇的保守阈值。
 *
 * 为什么不用"整条路线先算一次中位数再全局拆分"：
 * 一条穿城路线可能前半段郊区（间距 2 公里）、后半段城区（间距 200 米），
 * 全局中位数会被拉向中间值，两种路段都拆不对。所以阈值随簇演进。
 *
 * @param hits 命中序列，函数内部会先按弧长排序（不改入参数组）
 * @returns 风险簇数组，按起始弧长升序；空输入返回空数组
 */
export function analyzeRiskClusters(hits: Array<RiskHit>): Array<RiskCluster> {
  if (hits === undefined || hits === null || hits.length === 0) {
    return []
  }
  // 拷贝后排序：调用方复用同一个数组时不能被我们打乱顺序
  const sorted: Array<RiskHit> = hits.slice().sort(
    (x: RiskHit, y: RiskHit): number => x.arclenM - y.arclenM)

  const groups: Array<Array<RiskHit>> = []
  let current: Array<RiskHit> = [sorted[0]]

  for (let i = 1; i < sorted.length; i++) {
    const prev: RiskHit = sorted[i - 1]
    const cur: RiskHit = sorted[i]
    const gap: number = cur.arclenM - prev.arclenM
    const threshold: number = thresholdFor(current)
    if (gap > threshold) {
      groups.push(current)
      current = [cur]
    } else {
      current.push(cur)
    }
  }
  groups.push(current)

  const clusters: Array<RiskCluster> = []
  for (let g = 0; g < groups.length; g++) {
    clusters.push(buildCluster(groups[g]))
  }
  return clusters
}

/**
 * 当前簇的动态间距阈值。
 * 簇内不足 3 个点位时中位数样本太少（1 个点位算不出间距、2 个只有 1 个间距），
 * 一律退回上限，避免"第一个间距就决定了后面所有拆分"。
 */
function thresholdFor(group: Array<RiskHit>): number {
  if (group.length < 3) {
    return FIRST_GAP_M
  }
  const gaps: Array<number> = gapsOf(group)
  if (gaps.length === 0) {
    return FIRST_GAP_M
  }
  const median: number = medianOf(gaps)
  if (!isFinite(median) || median <= 0) {
    return FIRST_GAP_M
  }
  const raw: number = MEDIAN_FACTOR * median
  if (raw < GAP_MIN_M) {
    return GAP_MIN_M
  }
  if (raw > GAP_MAX_M) {
    return GAP_MAX_M
  }
  return raw
}

/** 相邻命中点间距（只保留正间距：重复弧长不参与中位数，否则会把阈值压到下限） */
function gapsOf(group: Array<RiskHit>): Array<number> {
  const gaps: Array<number> = []
  for (let i = 1; i < group.length; i++) {
    const gap: number = group[i].arclenM - group[i - 1].arclenM
    if (isFinite(gap) && gap > 0) {
      gaps.push(gap)
    }
  }
  return gaps
}

/** 中位数（内部会拷贝排序，不打乱入参） */
function medianOf(values: Array<number>): number {
  if (values.length === 0) {
    return 0
  }
  const sorted: Array<number> = values.slice().sort(
    (x: number, y: number): number => x - y)
  const mid: number = Math.floor(sorted.length / 2)
  if (sorted.length % 2 === 1) {
    return sorted[mid]
  }
  return (sorted[mid - 1] + sorted[mid]) / 2
}

/** 由一个命中分组生成风险簇（补齐全部特征字段） */
function buildCluster(group: Array<RiskHit>): RiskCluster {
  const first: RiskHit = group[0]
  const last: RiskHit = group[group.length - 1]
  const startM: number = first.arclenM
  const endM: number = last.arclenM
  // 跨度不允许为负：弧长理论上升序，但输入异常时也要保证非负
  const spanM: number = endM > startM ? endM - startM : 0
  const gaps: Array<number> = gapsOf(group)
  const medianGap: number = gaps.length === 0 ? 0 : medianOf(gaps)
  let maxGap: number = 0
  for (let i = 0; i < gaps.length; i++) {
    if (gaps[i] > maxGap) {
      maxGap = gaps[i]
    }
  }
  // 密度按跨度算；单点位或跨度为 0 时返回 0，不产生 Infinity
  const density: number = spanM > 0 ? (group.length * 1000) / spanM : 0
  return {
    id: 'c' + Math.round(startM),
    hits: group,
    startArclenM: startM,
    endArclenM: endM,
    spanM: spanM,
    hitCount: group.length,
    densityPerKm: isFinite(density) ? density : 0,
    medianGapM: medianGap,
    maxGapM: maxGap,
    headingChangeDeg: headingChangeOf(group),
    adaptiveGapM: thresholdFor(group),
    riskLevel: riskLevelOf(group.length, density)
  }
}

/**
 * 簇内行进方向变化角度（度，0~180）。
 * 取首尾两段方向的夹角：它只是风险特征（转弯越多越容易撞侧向设备），
 * 不参与拆簇——拆簇只由间距决定，否则会出现"因为转弯而把一个连续密集段切开"。
 */
function headingChangeOf(group: Array<RiskHit>): number {
  if (group.length < 2) {
    return 0
  }
  const a: RiskHit = group[0]
  const b: RiskHit = group[group.length - 1]
  const dot: number = a.dirEast * b.dirEast + a.dirNorth * b.dirNorth
  const lenA: number = Math.sqrt(a.dirEast * a.dirEast + a.dirNorth * a.dirNorth)
  const lenB: number = Math.sqrt(b.dirEast * b.dirEast + b.dirNorth * b.dirNorth)
  if (lenA === 0 || lenB === 0) {
    return 0
  }
  let cos: number = dot / (lenA * lenB)
  if (cos > 1) {
    cos = 1
  } else if (cos < -1) {
    cos = -1
  }
  const deg: number = Math.acos(cos) * 180 / Math.PI
  return isFinite(deg) ? deg : 0
}

/** 风险等级：点位多或密度高即为高风险 */
function riskLevelOf(count: number, density: number): RiskLevel {
  if (count >= COUNT_HIGH || density >= DENSITY_HIGH_PER_KM) {
    return 'high'
  }
  if (count >= COUNT_MEDIUM || density >= DENSITY_MEDIUM_PER_KM) {
    return 'medium'
  }
  return 'low'
}

/**
 * 按"点位最多"排序（与旧 groups.sort 的用途一致：优先绕点位最密的那一段）。
 * 点位数量相同时按跨度降序——跨度大的那一簇中间更容易漏。
 */
export function sortClustersByWeight(clusters: Array<RiskCluster>): Array<RiskCluster> {
  return clusters.slice().sort((x: RiskCluster, y: RiskCluster): number => {
    if (y.hitCount !== x.hitCount) {
      return y.hitCount - x.hitCount
    }
    return y.spanM - x.spanM
  })
}

/** 诊断用摘要（写日志时一眼看出聚类结果怎么变的） */
export function describeClusters(clusters: Array<RiskCluster>): string {
  let s: string = 'clusters=' + clusters.length
  for (let i = 0; i < clusters.length; i++) {
    const c: RiskCluster = clusters[i]
    s += ' [' + i + ' ' + c.id + ': n=' + c.hitCount + ' span=' + Math.round(c.spanM)
      + 'm gap=' + Math.round(c.medianGapM) + '/' + Math.round(c.adaptiveGapM)
      + 'm ' + c.riskLevel + ']'
  }
  return s
}
