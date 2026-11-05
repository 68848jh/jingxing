import { MatchedCamera } from '../services/RouteService'

export interface NavTrackingState {
  navActive: boolean
  navArrived: boolean
  navRemainM: number
  navRemainS: number
  navTraveledM: number
  navTotalM: number
  navOffRoute: boolean
  navLocating: boolean
  navWarn: string
  navNextCamera: MatchedCamera | null
}

export function prepareNavTrackingState(state: NavTrackingState, totalMeters: number, totalSeconds: number): void {
  state.navActive = true
  state.navArrived = false
  state.navRemainM = totalMeters
  state.navRemainS = totalSeconds
  state.navTraveledM = 0
  state.navTotalM = totalMeters
  state.navOffRoute = false
  state.navLocating = true
  state.navWarn = ''
  state.navNextCamera = null
}

export function resetNavTrackingState(state: NavTrackingState): void {
  state.navActive = false
  state.navArrived = false
  state.navRemainM = 0
  state.navRemainS = 0
  state.navTraveledM = 0
  state.navTotalM = 0
  state.navOffRoute = false
  state.navLocating = false
  state.navWarn = ''
  state.navNextCamera = null
}
