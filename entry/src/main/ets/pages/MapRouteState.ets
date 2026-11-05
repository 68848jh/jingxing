import { mapCommon } from '@kit.MapKit'
import { MapMarkerData } from '../models/MapDataSource'
import {
  AvoidFailedCluster,
  CameraCandidate,
  MatchedCamera,
  RoutePlanItem
} from '../services/RouteService'

export interface RoutePanelState {
  selectedMarker: MapMarkerData | null
  routePanelVisible: boolean
  routeLoading: boolean
  routeItems: Array<RoutePlanItem>
  routeSelectedIndex: number
  routeCameras: Array<MatchedCamera>
  routeOriginLabel: string
  routeDestinationName: string
  routeMessage: string
  routeResultText: string
  routeResultOk: boolean
  routeTarget: MapMarkerData | null
  routeCameraPool: Array<CameraCandidate>
  routeFailedClusters: Array<AvoidFailedCluster>
  routeOriginOverride: mapCommon.LatLng | null
  editingEnd: string
  editSuggestions: Array<string>
}

export function prepareRoutePlanningState(
  state: RoutePanelState,
  target: MapMarkerData,
  keepOrigin: boolean
): void {
  state.selectedMarker = null
  state.routePanelVisible = true
  state.routeLoading = true
  state.routeMessage = ''
  state.routeResultText = ''
  state.routeResultOk = false
  state.routeItems = []
  state.routeCameras = []
  state.routeSelectedIndex = 0
  state.routeDestinationName = target.title
  state.routeCameraPool = []
  state.routeFailedClusters = []
  state.editingEnd = ''
  state.editSuggestions = []
  state.routeTarget = target
  if (!keepOrigin) {
    state.routeOriginLabel = ''
    state.routeOriginOverride = null
  }
}

export function resetRoutePlanState(state: RoutePanelState): void {
  state.routePanelVisible = false
  state.routeLoading = false
  state.routeItems = []
  state.routeCameras = []
  state.routeMessage = ''
  state.routeResultText = ''
  state.routeResultOk = false
  state.routeTarget = null
  state.routeCameraPool = []
  state.routeFailedClusters = []
  state.routeOriginOverride = null
  state.routeOriginLabel = ''
  state.editingEnd = ''
  state.editSuggestions = []
}
