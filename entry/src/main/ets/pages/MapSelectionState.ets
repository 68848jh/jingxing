import { image } from '@kit.ImageKit'
import { MapMarkerData } from '../models/MapDataSource'

export interface MarkerInfoState {
  selectedMarkerAddress: string
  selectedMarkerRegion: string
  selectedMarkerStreet: string
  selectedMarkerRoad: string
  selectedMarkerDistanceM: number
  selectedMarkerFavorited: boolean
}

export interface MarkerSelectionState extends MarkerInfoState {
  selectedMarker: MapMarkerData | null
  selectedMarkerCompact: boolean
  selectedMarkerPlaceOnly: boolean
  selectedMarkerShotPixel: image.PixelMap | undefined
}

export function resetPlaceInfoState(state: MarkerInfoState): void {
  state.selectedMarkerAddress = ''
  state.selectedMarkerRegion = ''
  state.selectedMarkerStreet = ''
  state.selectedMarkerRoad = ''
  state.selectedMarkerDistanceM = -1
  state.selectedMarkerFavorited = false
}

export function dismissSelectedMarkerState(state: MarkerSelectionState): void {
  state.selectedMarker = null
  state.selectedMarkerCompact = false
  state.selectedMarkerPlaceOnly = false
  state.selectedMarkerShotPixel = undefined
  resetPlaceInfoState(state)
}
