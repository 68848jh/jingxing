/**
 * 京行 - 步行路线"横向通道"探针
 *
 * 【要解决什么】驾车 navi 基本只返回主干道，胡同、支路、园区路永远不出现，
 * 所以本地路网图里也没有它们——A* 连选项都没有。这是规避失败的主因
 * （见 docs/design/路网几何实测.md 第六、九节）。
 *
 * 【为什么用步行路线找通道】步行路线会走胡同、支路、人行通道，正是缺的那批路。
 * 实测（第十节）：城区长距离 OD 上，步行折线有 20~64% 的长度偏离
 * "本轮所有驾车折线"，偏离量 70~160m——就是"隔一个街区走"的形状。
 * 骑行折线与驾车备选完全重合（off=0），没有任何额外信息，所以不用。
 *
 * 【只当途经点，几何不入图】步行折线里混着步行街、过街天桥、公园内部道路，
 * 直接并进图会让 A* 拼出"开车走天桥"。实测（第十一节）8 条通道只有 2 条
 * 车真能开，但判据很干净：可驾的驾车里程恰好等于步行里程（1.00x），
 * 不可驾的要绕 2.5~7.7 倍。所以做法是——把通道中点当**强制途经点**
 * 交给 navi 算一次完整路线，让 navi 自己决定走不走得通：
 * 走得通就交付，走不通算出来的里程会畸变，被 `deliveryImproves` 挡掉。
 * 这样既不需要把几何并进图，也不需要给边打置信度、不需要"低置信边回 navi 复核"。
 */
import { common } from '@kit.AbilityKit'
import { mapCommon, navi } from '@kit.MapKit'
import { distanceBetweenM, pointToPolylineDistanceM } from './RouteGeometry'

/**
 * 折线上"算新几何"的偏离阈值（米）。
 *
 * 取 30：同一段路的人行道 / 非机动车道与车行道相差通常 5~20 米，
 * 会被这个阈值挡在外面（那本来就不是"新路"）；拐进胡同时偏离几十到几百米。
 */
const NEW_GEOM_MIN_M: number = 30

/** 一次步行探测的结果 */
export interface RoadDiscoveryStat {
  /** 接口是否成功返回折线 */
  ok: boolean
  /** 失败原因，用于日志 */
  detail: string
  /** 折线总长（米） */
  lineM: number
  /** 偏离参照组超过阈值的那部分长度（米）——即"图上可能没有的路" */
  newGeomM: number
  /** newGeomM / lineM */
  newRatio: number
  /** 折线离参照组最远的距离（米） */
  maxOffsetM: number
  /**
   * 最长那段连续偏移的中点；没有偏移时为 null。
   *
   * 取"最长连续段的中点"而不是"maxOffset 那个点"：maxOffset 常落在折返点
   * 或掉头处，拿它当途经点会要求车在原地掉头，验证结果没有意义。
   */
  devMid: mapCommon.LatLng | null
  /** 最长连续偏移段沿步行折线的长度（米）——这条通道人走要多少米 */
  devLenM: number
  /** 最长偏移段的长度（米），不管它够不够长：没有可用通道时用它解释"为什么没试" */
  longestRunM: number
}

export class WalkRoadDiscovery {
  /**
   * 问一次步行路线，挑出**离目标点最近**的那段横向通道。
   *
   * @param refs 参照折线组：本轮 navi 给过的全部驾车折线，用来判断"是不是图上已有的路"。
   *   只拿基准一条当参照会把"步行走了另一条主干道"也算成新路——那条路驾车 navi
   *   一样能返回，属于假阳性（实测 c6328 从 36% 降到 18%）。
   * @param target 目标点（簇中心）。窗口有 3km 长，步行折线在窗口另一头的偏离
   *   离簇可能有一公里多，拿它当途经点等于让用户绕到别处去。所以按"离簇最近"
   *   挑，而不是按"最长"挑。
   * @param minRunM 通道的最短长度：比这更短的偏移只是绕隔离带、过人行横道
   */
  static async probeWalk(context: common.Context, from: mapCommon.LatLng,
    to: mapCommon.LatLng, refs: Array<Array<mapCommon.LatLng>>,
    target: mapCommon.LatLng | null, minRunM: number): Promise<RoadDiscoveryStat> {
    const params: navi.RouteParams = {
      origins: [{ latitude: from.latitude, longitude: from.longitude }],
      destination: { latitude: to.latitude, longitude: to.longitude },
      language: 'zh_CN'
    }
    let result: navi.RouteResult
    try {
      result = await navi.getWalkingRoutes(context, params)
    } catch (err) {
      return WalkRoadDiscovery.empty(String(err))
    }
    // navi 在边界场景会返回 routes 为 undefined 的骨架响应，逐层判空
    if (result === undefined || result === null || result.routes === undefined
      || result.routes === null || result.routes.length === 0) {
      return WalkRoadDiscovery.empty('no route')
    }
    const r0: navi.Route = result.routes[0]
    if (r0 === undefined || r0 === null || r0.overviewPolyline === undefined
      || r0.overviewPolyline === null || r0.overviewPolyline.length < 2) {
      return WalkRoadDiscovery.empty('no polyline')
    }
    return WalkRoadDiscovery.measure(r0.overviewPolyline, refs, target, minRunM)
  }

  /**
   * 一条折线偏离参照折线组的最大距离（米）。
   *
   * 用途：判断"车有没有真的拐进那条通道"。**不能用"折线到途经点的距离"代替**——
   * 实测 navi 会把请求的途经点坐标原样插进 `overviewPolyline`，那个距离恒为 0，
   * 什么也判不出来。
   */
  static maxDeviation(poly: Array<mapCommon.LatLng>,
    refs: Array<Array<mapCommon.LatLng>>): number {
    let maxM: number = 0
    for (let i = 0; i < poly.length; i++) {
      let offM: number = Number.MAX_VALUE
      for (let k = 0; k < refs.length; k++) {
        const d: number = pointToPolylineDistanceM(poly[i], refs[k])
        if (d < offM) {
          offM = d
        }
      }
      if (offM !== Number.MAX_VALUE && offM > maxM) {
        maxM = offM
      }
    }
    return maxM
  }

  /** 探测结果的一行摘要：`walk 18%(577/3127m,off112m,cor319m)` */
  static brief(stat: RoadDiscoveryStat): string {
    if (!stat.ok) {
      return 'walk fail(' + stat.detail + ')'
    }
    const runM: number = stat.devMid === null ? stat.longestRunM : stat.devLenM
    return 'walk ' + Math.round(stat.newRatio * 100) + '%('
      + Math.round(stat.newGeomM) + '/' + Math.round(stat.lineM) + 'm,off'
      + Math.round(stat.maxOffsetM) + 'm'
      + (runM > 0 ? ',run' + Math.round(runM) + 'm' : '') + ')'
  }

  /** 逐段量偏离：到参照折线组的最近距离超过阈值的段长计入"新几何" */
  private static measure(poly: Array<mapCommon.LatLng>,
    refs: Array<Array<mapCommon.LatLng>>, target: mapCommon.LatLng | null,
    minRunM: number): RoadDiscoveryStat {
    let lineM: number = 0
    let newGeomM: number = 0
    let maxOffsetM: number = 0
    // 连续偏移段：start/end 下标 + 累计长度
    let runStart: number = -1
    let runLen: number = 0
    const runStarts: Array<number> = []
    const runEnds: Array<number> = []
    const runLens: Array<number> = []
    for (let i = 0; i + 1 < poly.length; i++) {
      const segM: number = distanceBetweenM(poly[i], poly[i + 1])
      lineM += segM
      // 到最近一条参照折线的距离：任何一条覆盖了就算"图上已有"
      let offM: number = Number.MAX_VALUE
      for (let k = 0; k < refs.length; k++) {
        const d: number = pointToPolylineDistanceM(poly[i], refs[k])
        if (d < offM) {
          offM = d
        }
      }
      if (offM === Number.MAX_VALUE) {
        offM = 0
      }
      if (offM > maxOffsetM) {
        maxOffsetM = offM
      }
      if (offM > NEW_GEOM_MIN_M) {
        newGeomM += segM
        if (runStart < 0) {
          runStart = i
          runLen = 0
        }
        runLen += segM
      } else if (runStart >= 0) {
        runStarts.push(runStart)
        runEnds.push(i)
        runLens.push(runLen)
        runStart = -1
      }
    }
    if (runStart >= 0) {
      runStarts.push(runStart)
      runEnds.push(poly.length - 1)
      runLens.push(runLen)
    }

    // 选段：够长的候选里，取中点离目标点最近的那条；没有目标点就取最长
    let pick: number = -1
    let pickScore: number = Number.MAX_VALUE
    let longest: number = -1
    let longestLen: number = 0
    for (let r = 0; r < runLens.length; r++) {
      if (runLens[r] > longestLen) {
        longestLen = runLens[r]
        longest = r
      }
      if (runLens[r] < minRunM) {
        continue
      }
      const midIdx: number = Math.floor((runStarts[r] + runEnds[r]) / 2)
      const score: number = target === null ? -runLens[r]
        : distanceBetweenM(poly[midIdx], target)
      if (score < pickScore) {
        pickScore = score
        pick = r
      }
    }
    // 没有够长的通道：把最长的偏移段报出来（便于对照"为什么没试"），但不给途经点
    let devMid: mapCommon.LatLng | null = null
    let devLenM: number = 0
    let reportedLenM: number = 0
    if (longest >= 0) {
      reportedLenM = longestLen
    }
    if (pick >= 0) {
      devLenM = runLens[pick]
      // 途经点取"这段通道上离簇最近的那个顶点"，不是取中点：
      // 通道可能有两公里长，中点离簇能有一公里，逼车绕到那么远的地方没有意义。
      let bestIdx: number = runStarts[pick]
      if (target !== null) {
        let bestD: number = Number.MAX_VALUE
        for (let v = runStarts[pick]; v <= runEnds[pick]; v++) {
          const d: number = distanceBetweenM(poly[v], target)
          if (d < bestD) {
            bestD = d
            bestIdx = v
          }
        }
      } else {
        bestIdx = Math.floor((runStarts[pick] + runEnds[pick]) / 2)
      }
      devMid = poly[bestIdx]
    }
    return {
      ok: true,
      detail: '',
      lineM: lineM,
      newGeomM: newGeomM,
      newRatio: lineM > 0 ? newGeomM / lineM : 0,
      maxOffsetM: maxOffsetM,
      devMid: devMid,
      devLenM: devLenM,
      longestRunM: reportedLenM
    }
  }

  private static empty(detail: string): RoadDiscoveryStat {
    return {
      ok: false, detail: detail, lineM: 0, newGeomM: 0, newRatio: 0,
      maxOffsetM: 0, devMid: null, devLenM: 0, longestRunM: 0
    }
  }
}
