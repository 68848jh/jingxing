import { UIContext } from '@kit.ArkUI'
import { BusinessError } from '@kit.BasicServicesKit'
import { MapEngine } from '../map/MapEngine'
import { MapMarkerData, MarkerKind } from '../models/MapDataSource'
import { makeLogger } from '../utils/AppLog'
import { MarkerSelectionState } from './MapSelectionState'

const log = makeLogger('MapMarkerActions')

/** 标记点编辑面板（管理员）：面板开合 + 正在编辑的点位 */
export interface MarkerEditState {
  editPanelVisible: boolean
  editingMarker: MapMarkerData | null
}

export interface MarkerActionHost extends MarkerEditState, MarkerSelectionState {
  engine: MapEngine
  getUIContext(): UIContext
  showToast(message: string, isError: boolean): void
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly?: boolean): void
}

/** 管理员：打开标记点编辑面板（仅用户添加的点位） */
export function openMarkerEditor(host: MarkerActionHost): void {
  if (host.selectedMarker === null || host.selectedMarker.kind !== MarkerKind.CUSTOM
    || host.selectedMarkerCompact) {
    return
  }
  host.editingMarker = host.selectedMarker
  host.editPanelVisible = true
}

/** 面板关闭（取消/保存后都走这里） */
export function closeMarkerEditor(host: MarkerActionHost): void {
  host.editPanelVisible = false
  host.editingMarker = null
}

/** 管理员：保存标记点编辑（名称/备注），成功后刷新信息卡 */
export function saveMarkerEdit(host: MarkerActionHost, title: string, description: string): void {
  host.editPanelVisible = false
  const editing: MapMarkerData | null = host.editingMarker
  host.editingMarker = null
  if (editing === null) {
    return
  }
  const name: string = title.trim()
  if (name.length === 0) {
    host.showToast('标记名称不能为空', true)
    return
  }
  if (!host.engine.isReady()) {
    host.showToast('地图尚未就绪，暂时无法保存', true)
    return
  }
  const updated: MapMarkerData = {
    id: editing.id,
    title: name,
    subtitle: editing.subtitle,
    position: editing.position,
    kind: editing.kind,
    verifyStatus: editing.verifyStatus,
    description: description.trim(),
    enforcementTypes: editing.enforcementTypes,
    pointStatus: editing.pointStatus,
    sourceLabel: editing.sourceLabel,
    updatedAt: Date.now()
  }
  host.engine.addMarkerData(updated).then((ok: boolean): void => {
    if (ok) {
      host.selectMarker(updated, false)
      host.showToast('已保存修改', false)
    } else {
      host.showToast('保存失败，请重试', true)
    }
  }).catch((err: BusinessError): void => {
    log.e('edit marker unexpected: ' + String(err))
    host.showToast('保存失败，请重试', true)
  })
}

/** 管理员：删除当前标记点（确认框二次确认后删除；仅用户添加的点位） */
export function requestDeleteMarker(host: MarkerActionHost): void {
  const marker: MapMarkerData | null = host.selectedMarker
  if (marker === null || marker.kind !== MarkerKind.CUSTOM || host.selectedMarkerCompact) {
    return
  }
  host.getUIContext().showAlertDialog({
    title: '删除标记点',
    message: '确定删除"' + marker.title + '"？删除后不可恢复。',
    primaryButton: {
      value: '取消',
      action: (): void => {}
    },
    secondaryButton: {
      value: '删除',
      action: (): void => {
        confirmDeleteMarker(host, marker.id)
      }
    },
    cancel: (): void => {}
  })
}

function confirmDeleteMarker(host: MarkerActionHost, id: string): void {
  if (host.engine.removeMarkerData(id)) {
    host.selectedMarker = null
    host.showToast('已删除标记点', false)
  } else {
    host.showToast('删除失败，请重试', true)
  }
}
