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

import { GeoBounds, GeoPoint, MapMarkerData } from '../models/MapDataSource'

/** 单次渲染点位上限。超过就抽稀，避免把 6000+ 点全塞给 SDK。 */
export const MAX_RENDER_ITEMS: number = 1500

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
