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
