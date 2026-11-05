import { RoutePlanItem } from '../services/RouteService'
import { makeLogger } from '../utils/AppLog'
import { resetNavTrackingState } from './MapNavState'
import { resetRoutePlanState } from './MapRouteState'

const log = makeLogger('MapNavActions')

export interface NavActionHost {
  navStopFlag: boolean
  navTimer: number
  navActive: boolean
  navTraveledM: number
  routeItems: Array<RoutePlanItem>
  routeSelectedIndex: number
  routePanelVisible: boolean
  engine: any
  applyRouteSelection(fit: boolean): Promise<void>
  showToast(message: string, isError: boolean): void
}

export function stopNavTracking(page: NavActionHost, backToRoute: boolean): void {
  page.navStopFlag = true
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
    page.applyRouteSelection(false).catch((err: Object): void => {
      log.e('restore route view after nav threw: ' + String(err))
    })
  }
}

export function closeRouteMode(page: NavActionHost): void {
  stopNavTracking(page, false)
  resetRoutePlanState(page)
  page.engine.clearRouteLines()
  page.engine.clearAvoidFailureCircles()
}
