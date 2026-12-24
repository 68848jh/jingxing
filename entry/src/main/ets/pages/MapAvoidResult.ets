import { AvoidPlanOutcome, AVOID_WAYPOINT_LIMIT, RouteFailureReason } from '../services/RouteService'

function reasonHint(reason: RouteFailureReason | undefined): string {
  switch (reason) {
    case RouteFailureReason.DEGRADED_COMPLEX_ROUTE:
      return '路线较复杂，已优先保留基础路线；'
    case RouteFailureReason.SEARCH_TRUNCATED:
      return '搜索未完成，当前结果可能不是最优；'
    case RouteFailureReason.WAYPOINT_REJECTED:
      return '绕行候选未满足途经点要求；'
    case RouteFailureReason.INVALID_ROUTE:
      return '绕行候选存在异常，已保留原路线；'
    default:
      return ''
  }
}

/** 剩余数取自当前展示的路线。保留途经点的提示优先于一般降级原因。 */
export function avoidFailureText(outcome: AvoidPlanOutcome | null, label: string, remaining: number,
  triedBases: number, viaCount: number, viaRejected: boolean, hasAvoidPoints: boolean): string {
  const prefix: string = viaCount > 0 ? '已按 ' + viaCount + ' 个途经点规划；' : ''
  const suffix: string = viaCount >= AVOID_WAYPOINT_LIMIT
    ? '。途经点已占满 ' + AVOID_WAYPOINT_LIMIT + ' 个名额，无法再布绕行点；可删除部分途经点后重试' : ''
  const count: string = '仍有 ' + remaining + (hasAvoidPoints ? ' 处在拍点位/避让点' : ' 处在拍点位')
  let result: string = ''
  if (viaRejected) {
    result = '绕行候选未经过所选途经点，已保留原途经点路线' + (remaining > 0 ? '；' + count + '没能避开' : '')
  } else if (remaining === 0) {
    result = (outcome?.degradedReason ?? ('规避失败（' + label + '）')) + '，当前路线未通过交付验证，请重试'
  } else if (outcome?.degradedReason !== undefined) {
    result = outcome.degradedReason + '；' + count + '（地图红圈标出）'
  } else {
    result = reasonHint(outcome?.failureReason) + '规避失败（' + label + '）：' + count
      + '没能避开（地图红圈标出），已按 ' + triedBases + ' 条基准方案尝试，暂未找到通过验证的规避路线'
  }
  return prefix + result + suffix
}
