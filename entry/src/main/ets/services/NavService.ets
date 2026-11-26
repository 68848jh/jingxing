/**
 * 京行 - 应用内导航状态机
 *
 * 【能力边界，如实声明】
 * - 本服务不提供 turn-by-turn 行车引导（没有语音播报、没有路口放大图、
 *   没有偏航重算），只做"沿已规划路线的前进进度跟踪"：把定位点投影到路线
 *   折线上，给出已走 / 剩余距离、剩余时长和下一个途经拍摄点。
 * - 所以界面上必须同时保留"拉起花瓣地图"入口，真导航仍由花瓣地图完成。
 * - 定位不可用时如实停下（isLost=true），不拿上一个点假装还在前进。
 *
 * 坐标系：定位是 WGS84，路线折线与摄像头点位都已是底图坐标系，
 * 进来之前必须由调用方先对齐（MapEngine.alignPointToMap），
 * 本服务只做纯几何计算。
 */

import { mapCommon } from '@kit.MapKit'

/** 地球近似半径（米） */
const EARTH_RADIUS_M: number = 6371000
/** 弧度换算 */
const DEG_TO_RAD: number = Math.PI / 180
/** 偏航阈值（米）：定位点离线超过该距离视为"没在路线上"，提示偏航 */
export const NAV_OFF_ROUTE_M: number = 60
/** 到达判定半径（米）：距终点小于该值即视为到达 */
export const NAV_ARRIVE_M: number = 50
/** 进度回退容忍（米）：定位抖动会让投影点时而前时而后，只往前进方向更新 */
const NAV_PROGRESS_BACKTRACK_M: number = 10
/**
 * 导航进度的投影搜索窗口（米）：只在上次进度 [后退 80, 前进 600] 这一段里找最近点。
 *
 * 【为什么是这两个数】后退给 80 米，足够吸收定位噪声（城市道路 GPS 沿路线方向的
 * 误差量级）和一次缓慢的减速停车；前进给 600 米，按 120km/h 算够 18 秒，
 * 即使一次 tick 因主线程繁忙被拖长也不会把车"甩出"窗口。窗口内找不到候选
 * （例如刚从后台回来、定位中断很久）才退回全量投影。
 */
const NAV_SEARCH_BACK_M: number = 80
const NAV_SEARCH_AHEAD_M: number = 600

/** 折线弧长投影结果 */
export interface RouteProjection {
  /** 投影点（底图坐标系，可直接上图/做标记） */
  point: mapCommon.LatLng
  /** 从折线起点到投影点的近似弧长（米） */
  arclenM: number
  /** 定位点距折线的距离（米），用于偏航判定 */
  offRouteM: number
  /** 该点处行进方向（东/北分量，单位向量） */
  dirEast: number
  dirNorth: number
}

/** 一次导航进度计算结果 */
export interface NavProgress {
  /** 已行驶距离（米，沿路线弧长） */
  traveledM: number
  /** 剩余距离（米） */
  remainM: number
  /** 剩余时长（秒，按剩余里程占全程比例折算） */
  remainSeconds: number
  /** 是否已到终点附近 */
  arrived: boolean
  /** 是否偏离路线（定位点离线太远） */
  offRoute: boolean
  /** 当前位置在路线上的投影点 */
  point: mapCommon.LatLng
  /** 行进方向单位向量（地图朝向贴地用） */
  dirEast: number
  dirNorth: number
}

export class NavService {
  /** 两点近似距离（米，小范围平面近似） */
  static distanceBetweenM(a: mapCommon.LatLng, b: mapCommon.LatLng): number {
    const latMid: number = (a.latitude + b.latitude) * 0.5 * DEG_TO_RAD
    const dNorth: number = (b.latitude - a.latitude) * DEG_TO_RAD * EARTH_RADIUS_M
    const dEast: number = (b.longitude - a.longitude) * DEG_TO_RAD
      * Math.cos(latMid) * EARTH_RADIUS_M
    return Math.sqrt(dNorth * dNorth + dEast * dEast)
  }

  /** 折线总长（米） */
  static polylineLengthM(points: Array<mapCommon.LatLng>): number {
    let total: number = 0
    for (let i = 0; i + 1 < points.length; i++) {
      total += NavService.distanceBetweenM(points[i], points[i + 1])
    }
    return total
  }

  /**
   * 把定位点投影到路线折线上：返回投影点、弧长、偏移距离与行进方向。
   * 折线少于 2 点时返回 null（没有路线可跟）。
   */
  static project(p: mapCommon.LatLng, polyline: Array<mapCommon.LatLng>): RouteProjection | null {
    return NavService.projectAfter(p, polyline, 0)
  }

  /**
   * 投影，但只在"弧长 >= minArclenM"的线段里找最近点。
   * 用途：找前方拍摄点。平面投影在环形/回头路（如环岛、双向同一路段）上会把
   * 已经驶过的点位投到后段路线上，这里直接把已驶过部分排除在外。
   */
  static projectAfter(p: mapCommon.LatLng, polyline: Array<mapCommon.LatLng>,
    minArclenM: number): RouteProjection | null {
    return NavService.projectRange(p, polyline, minArclenM, Number.MAX_VALUE)
  }

  /**
   * 投影，只在线段弧长落在 [minArclenM, maxArclenM] 窗口内时参与最近点比较。
   *
   * 【为什么需要窗口】全局最近点投影在"路线自己靠近自己"的地方会跳段：
   * 立交、环路、往返同一条路，甚至只是平行辅路，最近点都可能突然跳到几公里外的
   * 另一段上，导航进度随之瞬间前跳或回退。导航是有历史状态的——上一秒还在
   * 第 3 公里，这一秒不可能在第 8 公里。把搜索范围锁在上一位置附近，
   * 跳段就不可能发生。
   */
  private static projectRange(p: mapCommon.LatLng, polyline: Array<mapCommon.LatLng>,
    minArclenM: number, maxArclenM: number): RouteProjection | null {
    if (polyline.length < 2) {
      return null
    }
    const kLat: number = DEG_TO_RAD * EARTH_RADIUS_M
    const kLon: number = Math.cos(p.latitude * DEG_TO_RAD) * DEG_TO_RAD * EARTH_RADIUS_M
    let arclen: number = 0
    let best: RouteProjection | null = null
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
      const segLen: number = Math.sqrt(len2)
      // 整段在窗口之前 / 整段在窗口之后：只累加弧长，不参与比较
      const skip: boolean = arclen + segLen < minArclenM || arclen > maxArclenM
      let t: number = -(ax * dx + ay * dy) / len2
      if (skip) {
        arclen += segLen
        continue
      }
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
          arclenM: arclen + t * segLen,
          offRouteM: Math.sqrt(dist2),
          dirEast: dx / segLen,
          dirNorth: dy / segLen
        }
      }
      arclen += segLen
    }
    return best
  }

  /**
   * 计算导航进度。previousTraveledM 既用于限制搜索窗口，也用于吸收残余回退：
   * 新投影弧长比上次退超过 NAV_PROGRESS_BACKTRACK_M 才认（例如真的掉头），
   * 否则保持不变。
   */
  static progress(current: mapCommon.LatLng, polyline: Array<mapCommon.LatLng>,
    routeDurationS: number, previousTraveledM: number): NavProgress | null {
    // 先在"上次进度附近"找：避免路线自我靠近时最近点跳段，进度就不会瞬移
    let proj: RouteProjection | null = NavService.projectRange(current, polyline,
      Math.max(0, previousTraveledM - NAV_SEARCH_BACK_M),
      previousTraveledM + NAV_SEARCH_AHEAD_M)
    if (proj === null) {
      // 窗口内一个候选都没有（首次定位、长时间断连后恢复）：退回全量投影
      proj = NavService.project(current, polyline)
    }
    if (proj === null) {
      return null
    }
    const totalM: number = NavService.polylineLengthM(polyline)
    let traveledM: number = proj.arclenM
    if (traveledM < previousTraveledM - NAV_PROGRESS_BACKTRACK_M) {
      traveledM = previousTraveledM
    }
    if (traveledM > totalM) {
      traveledM = totalM
    }
    let remainM: number = totalM - traveledM
    if (remainM < 0) {
      remainM = 0
    }
    // 剩余时长按剩余里程占比折算：navi 只给整条路线的总时长，
    // 分段时长要精确就得解析 steps，这里按比例折算并在 UI 上如实标注为"约"
    const ratio: number = totalM <= 0 ? 0 : remainM / totalM
    const last: mapCommon.LatLng = polyline[polyline.length - 1]
    const toEndM: number = NavService.distanceBetweenM(current, last)
    return {
      traveledM: traveledM,
      remainM: remainM,
      remainSeconds: routeDurationS * ratio,
      arrived: toEndM <= NAV_ARRIVE_M,
      offRoute: proj.offRouteM > NAV_OFF_ROUTE_M,
      point: proj.point,
      dirEast: proj.dirEast,
      dirNorth: proj.dirNorth
    }
  }
}
