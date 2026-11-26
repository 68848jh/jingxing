import { mapCommon } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'

const EARTH_RADIUS_M: number = 6371000
const DEG_TO_RAD: number = Math.PI / 180

export function distanceBetweenM(a: mapCommon.LatLng, b: mapCommon.LatLng): number {
  const dLat: number = (b.latitude - a.latitude) * DEG_TO_RAD
  const dLon: number = (b.longitude - a.longitude) * DEG_TO_RAD
  const latMid: number = (a.latitude + b.latitude) * 0.5 * DEG_TO_RAD
  const dx: number = dLon * Math.cos(latMid)
  return Math.sqrt(dLat * dLat + dx * dx) * EARTH_RADIUS_M
}

export function pointToSegmentDistanceM(p: mapCommon.LatLng, a: mapCommon.LatLng, b: mapCommon.LatLng): number {
  const cosLat: number = Math.cos(p.latitude * DEG_TO_RAD)
  const ax: number = (a.longitude - p.longitude) * cosLat * DEG_TO_RAD * EARTH_RADIUS_M
  const ay: number = (a.latitude - p.latitude) * DEG_TO_RAD * EARTH_RADIUS_M
  const bx: number = (b.longitude - p.longitude) * cosLat * DEG_TO_RAD * EARTH_RADIUS_M
  const by: number = (b.latitude - p.latitude) * DEG_TO_RAD * EARTH_RADIUS_M
  const dx: number = bx - ax
  const dy: number = by - ay
  const len2: number = dx * dx + dy * dy
  if (len2 === 0) {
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

export function pointToPolylineDistanceM(p: mapCommon.LatLng, polyline: Array<mapCommon.LatLng>): number {
  if (polyline.length === 0) {
    return Number.MAX_VALUE
  }
  if (polyline.length === 1) {
    return distanceBetweenM(p, polyline[0])
  }
  let min: number = Number.MAX_VALUE
  for (let i = 0; i + 1 < polyline.length; i++) {
    const dist: number = pointToSegmentDistanceM(p, polyline[i], polyline[i + 1])
    if (dist < min) {
      min = dist
    }
  }
  return min
}

/** 把点吸附到折线上距它最近的位置（返回该位置的坐标）。
 *
 *  【为什么需要】规划途经点时用的是"从原路线垂直平移 N 米"的纯几何算法，
 *  平移落点不保证在路上——城区里 200 米外可能就是小区院子、绿地或河道。
 *  把这种坐标当途经点交给 navi，它会尽最大努力开进去，路线就穿小区绕一圈。
 *  先把落点吸附到已知路线的折线上，能保证途经点落在真实道路上。
 *
 *  polyline 为空时返回 null（调用方据此放弃该候选，不做无路可依的猜测）。 */
export function snapToPolyline(p: mapCommon.LatLng,
  polyline: Array<mapCommon.LatLng>): mapCommon.LatLng | null {
  if (polyline.length === 0) {
    return null
  }
  if (polyline.length === 1) {
    return polyline[0]
  }
  const cosLat: number = Math.cos(p.latitude * DEG_TO_RAD)
  let best: mapCommon.LatLng = polyline[0]
  let bestDist: number = Number.MAX_VALUE
  for (let i = 0; i + 1 < polyline.length; i++) {
    const a: mapCommon.LatLng = polyline[i]
    const b: mapCommon.LatLng = polyline[i + 1]
    // 以 p 为原点的局部平面坐标（米），投影到线段上取 t∈[0,1]
    const ax: number = (a.longitude - p.longitude) * cosLat * DEG_TO_RAD * EARTH_RADIUS_M
    const ay: number = (a.latitude - p.latitude) * DEG_TO_RAD * EARTH_RADIUS_M
    const bx: number = (b.longitude - p.longitude) * cosLat * DEG_TO_RAD * EARTH_RADIUS_M
    const by: number = (b.latitude - p.latitude) * DEG_TO_RAD * EARTH_RADIUS_M
    const dx: number = bx - ax
    const dy: number = by - ay
    const len2: number = dx * dx + dy * dy
    let t: number = 0
    if (len2 > 0) {
      t = -(ax * dx + ay * dy) / len2
      if (t < 0) {
        t = 0
      } else if (t > 1) {
        t = 1
      }
    }
    const cx: number = ax + t * dx
    const cy: number = ay + t * dy
    const dist: number = Math.sqrt(cx * cx + cy * cy)
    if (dist < bestDist) {
      bestDist = dist
      best = {
        latitude: a.latitude + (b.latitude - a.latitude) * t,
        longitude: a.longitude + (b.longitude - a.longitude) * t
      }
    }
  }
  return best
}

/** pointAtArclenOnPolyline 的结果：坐标 + 行进方向（局部平面单位向量） */
export interface PolylineArclenPoint {
  point: mapCommon.LatLng
  dirEast: number
  dirNorth: number
}

/** 折线上按弧长取点：返回该弧长处的坐标与切向（东/北分量，单位向量）。
 *  用于在参考路线上"等距"取锚点——只在命中点集合里挑会退化：
 *  一簇只有 3 个点位、要布 3 个锚点时，取出来的是同 3 个点，
 *  生成的途经点几乎重合，随后被最小间距全过滤，等于白布。
 *  按折线弧长插值才能得到真正沿路铺开的锚点序列。
 *  弧长超界时取端点（不外推），退化折线返回 null。 */
export function pointAtArclenOnPolyline(polyline: Array<mapCommon.LatLng>,
  targetArclenM: number): PolylineArclenPoint | null {
  if (polyline.length < 2) {
    return null
  }
  let walked: number = 0
  for (let i = 0; i + 1 < polyline.length; i++) {
    const a: mapCommon.LatLng = polyline[i]
    const segLen: number = distanceBetweenM(a, polyline[i + 1])
    if (walked + segLen >= targetArclenM || i + 2 === polyline.length) {
      const t: number = segLen <= 0 ? 0
        : Math.min(1, Math.max(0, (targetArclenM - walked) / segLen))
      const pt: mapCommon.LatLng = {
        latitude: a.latitude + (polyline[i + 1].latitude - a.latitude) * t,
        longitude: a.longitude + (polyline[i + 1].longitude - a.longitude) * t
      }
      // 切向用整段两端算，避免单段过短导致方向抖动
      const cosLat: number = Math.cos(pt.latitude * DEG_TO_RAD)
      const dxE: number = (polyline[i + 1].longitude - a.longitude) * cosLat
      const dyN: number = polyline[i + 1].latitude - a.latitude
      const len: number = Math.sqrt(dxE * dxE + dyN * dyN)
      if (len <= 0) {
        continue
      }
      return { point: pt, dirEast: dxE / len, dirNorth: dyN / len }
    }
    walked += segLen
  }
  return null
}

export function planErrorMessage(err: BusinessError): string {
  switch (err.code) {
    case 1002602001:
      return '起终点无法定位归属地，规划失败'
    case 1002602002:
      return '起终点跨区域，暂不支持规划'
    case 1002602004:
      return '起终点距离过远，超出规划上限'
    case 1002602005:
      return '起点或终点不支持驾车规划（可能在无路网区域）'
    case 1002602006:
      return '起终点过近（映射到同一路面位置），无需规划'
    case 1002600002:
      return '无法连接路径规划服务，请检查网络后重试'
    case 1002600003:
      return '地图服务鉴权失败，路线规划不可用'
    case 1002600006:
    case 1002600007:
      return '路径规划调用量已达上限，请稍后重试'
    default:
      return '路径规划失败（' + String(err.message ?? '') + '）'
  }
}
