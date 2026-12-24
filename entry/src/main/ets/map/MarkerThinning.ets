/**
 * 点位网格抽稀（两套底图共用）
 *
 * 【为什么要单独一个文件】原本写在 `MapEngine` 里（private static），
 * 抽稀口径单独一份便于复用与单测，避免散落在多处各写一套。
 *
 * 【语义】把 bounds 划成约 limit 个网格，每格只保留第一个落进来的点位。
 * 保留的是原始数据点（不是合成点），id/分类/点击行为全部不变；
 * 放大到街道级、视口点数降回阈值以下即恢复全量。
 * 格子按经纬度等分，中低缩放级别下足够均匀——点位与范围的坐标系差值
 * （WGS84 vs GCJ02 ≈ 数百米）远小于格子尺寸（公里级），不影响"每格一点"。
 *
 * 【格子大小按视口算，网格原点钉在绝对坐标上】
 * 格子尺寸跟着视口走是故意的：越缩小格子越大、点位越稀，否则 6000 点会挤成一片。
 * 但网格原点**不能**跟着视野的西南角走——那样每平移一点，所有格子整体错位，
 * 同一片区域的代表点就换了一批，拖图时点位一顿一顿、增量复用也全部失效。
 * 钉在 (0,0) 上之后，平移只改变"哪些格子进入视野"，格子本身不动。
 */

import { CameraClass, cameraClassOf, GeoBounds, GeoPoint, MapMarkerData, MarkerKind } from '../models/MapDataSource'

/** 单次渲染点位上限（兼容旧接口保留）。 */
export const MAX_RENDER_ITEMS: number = 1500

/**
 * 离散 LOD 档位：
 *   - TIER_0_OVERVIEW（全城概览，zoom < 10.6）：粗固定网格（0.030° ≈ 3.3km，全城约 650 点）；
 *   - TIER_1_DISTRICT（城区中观，10.6 <= zoom < 12.2）：中固定网格（0.011° ≈ 1.2km，全城约 1870 点）；
 *   - TIER_2_FULL（街道详图，zoom >= 12.2）：全量展示（6400+ 点）。
 *
 * 满足严格包含关系 Tier 0 ⊂ Tier 1 ⊂ Tier 2：放大时已展示点位 100% 原地保留，只渐进浮现新增点位，不发生换点闪跳。
 */
export const LOD_TIER_OVERVIEW: number = 0
export const LOD_TIER_DISTRICT: number = 1
export const LOD_TIER_FULL: number = 2

const LOD_CELL_OVERVIEW_DEG: number = 0.030
const LOD_CELL_DISTRICT_DEG: number = 0.011

/** 切档缩放阈值与滞回半宽（防止手势停在临界缩放值附近来回抖动切档） */
const ZOOM_THRESHOLD_T0_T1: number = 10.6
const ZOOM_THRESHOLD_T1_T2: number = 12.2
const ZOOM_HYSTERESIS: number = 0.12
const GRID_LNG_STRIDE: number = 100000

/**
 * 根据当前 zoom 与上一档位（prevTier < 0 表示首次判定无滞回）计算目标 LOD 档位。
 */
export function resolveLodTier(zoom: number, prevTier: number, routeVisible: boolean = false): number {
  // 路线总览优先保证折线可见。仅调整背景图标，街道级恢复全量，命中圈始终独立绘制。
  const displayZoom: number = routeVisible ? zoom - 2.5 : zoom
  if (prevTier < 0) {
    if (displayZoom < ZOOM_THRESHOLD_T0_T1) {
      return LOD_TIER_OVERVIEW
    }
    if (displayZoom < ZOOM_THRESHOLD_T1_T2) {
      return LOD_TIER_DISTRICT
    }
    return LOD_TIER_FULL
  }
  if (prevTier === LOD_TIER_OVERVIEW) {
    if (displayZoom >= ZOOM_THRESHOLD_T1_T2 + ZOOM_HYSTERESIS) {
      return LOD_TIER_FULL
    }
    if (displayZoom >= ZOOM_THRESHOLD_T0_T1 + ZOOM_HYSTERESIS) {
      return LOD_TIER_DISTRICT
    }
    return LOD_TIER_OVERVIEW
  }
  if (prevTier === LOD_TIER_DISTRICT) {
    if (displayZoom >= ZOOM_THRESHOLD_T1_T2 + ZOOM_HYSTERESIS) {
      return LOD_TIER_FULL
    }
    if (displayZoom < ZOOM_THRESHOLD_T0_T1 - ZOOM_HYSTERESIS) {
      return LOD_TIER_OVERVIEW
    }
    return LOD_TIER_DISTRICT
  }
  // prevTier === LOD_TIER_FULL
  if (displayZoom < ZOOM_THRESHOLD_T0_T1 - ZOOM_HYSTERESIS) {
    return LOD_TIER_OVERVIEW
  }
  if (displayZoom < ZOOM_THRESHOLD_T1_T2 - ZOOM_HYSTERESIS) {
    return LOD_TIER_DISTRICT
  }
  return LOD_TIER_FULL
}

/** 网格代表点优先级（数值越小越优先保留）：自定义/A类红点 > B类橙点 > D类蓝点 > C类灰点 */
function markerLodPriority(data: MapMarkerData): number {
  if (data.kind === MarkerKind.CUSTOM) {
    return 0
  }
  switch (cameraClassOf(data)) {
    case CameraClass.A_INNER_PERMIT:
      return 1
    case CameraClass.B_PEAK_HOURS:
      return 2
    case CameraClass.D_OUTER_PERMIT_REGION:
      return 3
    case CameraClass.C_STOPPED_OR_CASE:
    default:
      return 4
  }
}

/** 经纬度映射为 53-bit 安全整数网格键，零字符串拼接与 GC 分配 */
function packGridKey(lat: number, lng: number, cellDeg: number): number {
  const latIdx: number = Math.floor((lat + 90) / cellDeg)
  const lngIdx: number = Math.floor((lng + 180) / cellDeg)
  return latIdx * GRID_LNG_STRIDE + lngIdx
}

/**
 * 一次性预构建三档严格嵌套的索引数组 [tier0Indices, tier1Indices, tier2Indices]。
 * 入参为对齐后的点位列表，返回各档保留的下标数组（升序，保持稳定绘制次序）。
 */
export function buildNestedLodIndexTiers(src: Array<MapMarkerData>): Array<Array<number>> {
  const n: number = src.length
  const tier2: Array<number> = new Array<number>(n)
  for (let i = 0; i < n; i++) {
    tier2[i] = i
  }
  if (n === 0) {
    return [[], [], []]
  }

  const prio: Int32Array = new Int32Array(n)
  for (let i = 0; i < n; i++) {
    prio[i] = markerLodPriority(src[i])
  }

  // 1. 选出 Tier 0（每格保留优先级最高的首个点）
  const best0: Map<number, number> = new Map<number, number>()
  for (let i = 0; i < n; i++) {
    const pos: GeoPoint = src[i].position
    const key0: number = packGridKey(pos.latitude, pos.longitude, LOD_CELL_OVERVIEW_DEG)
    const cur: number | undefined = best0.get(key0)
    if (cur === undefined || prio[i] < prio[cur]) {
      best0.set(key0, i)
    }
  }
  const pickedFlag: Uint8Array = new Uint8Array(n)
  const tier0: Array<number> = []
  best0.forEach((idx: number) => {
    pickedFlag[idx] = 1
  })
  for (let i = 0; i < n; i++) {
    if (pickedFlag[i] === 1) {
      tier0.push(i)
    }
  }

  // 2. 选出 Tier 1：先把 Tier 0 已选点位钉进细网格（不可被替换，严格保证 Tier 0 ⊂ Tier 1）
  const locked1: Set<number> = new Set<number>()
  for (let i = 0; i < tier0.length; i++) {
    const pos: GeoPoint = src[tier0[i]].position
    locked1.add(packGridKey(pos.latitude, pos.longitude, LOD_CELL_DISTRICT_DEG))
  }
  const best1: Map<number, number> = new Map<number, number>()
  for (let i = 0; i < n; i++) {
    if (pickedFlag[i] === 1) {
      continue
    }
    const pos: GeoPoint = src[i].position
    const key1: number = packGridKey(pos.latitude, pos.longitude, LOD_CELL_DISTRICT_DEG)
    if (locked1.has(key1)) {
      continue
    }
    const cur: number | undefined = best1.get(key1)
    if (cur === undefined || prio[i] < prio[cur]) {
      best1.set(key1, i)
    }
  }
  best1.forEach((idx: number) => {
    pickedFlag[idx] = 1
  })
  const tier1: Array<number> = []
  for (let i = 0; i < n; i++) {
    if (pickedFlag[i] === 1) {
      tier1.push(i)
    }
  }

  return [tier0, tier1, tier2]
}

export function thinByGrid(src: MapMarkerData[], bounds: GeoBounds, limit: number): MapMarkerData[] {
  const latSpan: number = Math.max(bounds.northeast.latitude - bounds.southwest.latitude, 1e-9)
  const lngSpan: number = Math.max(bounds.northeast.longitude - bounds.southwest.longitude, 1e-9)
  const cell: number = Math.sqrt((latSpan * lngSpan) / limit)
  if (!(cell > 0)) {
    return src
  }
  const picked: Map<string, MapMarkerData> = new Map<string, MapMarkerData>()
  for (let i = 0; i < src.length; i++) {
    const p: GeoPoint = src[i].position
    const key: string = Math.floor(p.latitude / cell) + '|' + Math.floor(p.longitude / cell)
    if (!picked.has(key)) {
      picked.set(key, src[i])
    }
  }
  const out: MapMarkerData[] = []
  picked.forEach((v: MapMarkerData) => {
    out.push(v)
  })
  return out
}
