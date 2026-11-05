import { MapEngine } from '../map/MapEngine'
import { makeLogger } from '../utils/AppLog'
import { resetNavTrackingState, NavTrackingState } from './MapNavState'
import { resetRoutePlanState, RoutePanelState } from './MapRouteState'

const log = makeLogger('MapNavActions')

export interface NavActionHost extends NavTrackingState, RoutePanelState {
  navStopFlag: boolean
  navTimer: number
  engine: MapEngine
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
