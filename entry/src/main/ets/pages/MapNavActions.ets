import { MapEngine } from '../map/MapEngine'
import { makeLogger } from '../utils/AppLog'
import { stopNavLocationWatch } from './MapNavFlow'
import { resetNavTrackingState, NavTrackingState } from './MapNavState'
import { resetRoutePlanState, RoutePanelState } from './MapRouteState'

const log = makeLogger('MapNavActions')

export interface NavActionHost extends NavTrackingState, RoutePanelState {
  navStopFlag: boolean
  navSessionSeq: number
  navTickBusy: boolean
  navTickOwner: number
  navTimer: number
  routePlanSeq: number
  engine: MapEngine
  applyRouteSelection(fit: boolean, planSeq: number): Promise<void>
  showToast(message: string, isError: boolean): void
}

export function stopNavTracking(page: NavActionHost, backToRoute: boolean): void {
  page.navStopFlag = true
  page.navSessionSeq += 1
  page.navTickOwner = 0
  page.navTickBusy = false
  // 退订连续定位：手动停止、退后台、页面销毁、关闭路线模式等所有停止导航的
  // 路径都汇聚到这里，订阅必须随之成对退掉，否则导航定位会话在后台持续耗电。
  stopNavLocationWatch()
  // 停止导航本身也使进行中的规划失效：导航描线与规划折线共用同一批句柄，
  // 旧规划的迟到回调若在此刻落地，会把刚画好的导航线冲掉
  page.routePlanSeq += 1
  if (page.navTimer !== -1) {
    clearInterval(page.navTimer)
    page.navTimer = -1
  }
  const wasActive: boolean = page.navActive
  resetNavTrackingState(page)
  if (wasActive) {
    log.i('nav stopped: traveled=' + Math.round(page.navTraveledM) + 'm')
  }
  if (backToRoute && page.routeItems.length > 0) {
    page.routePanelVisible = true
    page.routePanelCollapsed = false
    page.applyRouteSelection(false, page.routePlanSeq).catch((err: Object): void => {
      log.e('restore route view after nav threw: ' + String(err))
    })
  }
}

export function closeRouteMode(page: NavActionHost): void {
  stopNavTracking(page, false)
  // 代际 +1：关闭面板后，还在 await 中的旧规划不得再写回任何路线状态
  page.routePlanSeq += 1
  resetRoutePlanState(page)
  page.engine.clearRouteLines()
  page.engine.clearAvoidFailureCircles()
  page.engine.clearViaWaypointMarkers()
  page.engine.clearAvoidPointMarkers()
}
