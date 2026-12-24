import { mapCommon } from '@kit.MapKit'
import { MapMarkerData } from '../models/MapDataSource'
import { dismissSelectedMarkerState, MarkerSelectionState } from './MapSelectionState'
import {
  AvoidFailedCluster,
  CameraCandidate,
  MatchedCamera,
  RoutePlanItem
} from '../services/RouteService'

/**
 * 起点「跟随定位」时的角色名。
 *
 * 【为什么不是具体地址】起点行回答的是"起点是什么"，不是"起点在哪条街"。
 * 默认起点是跟着用户走的动态值，写成一条固定街道名会被读成"用户指定了育知路
 * 30号院"，而且用户一走动这个名字就过时了。
 *
 * 【为什么后面还带地址】只写「我的位置」看不出自己站在哪条路上（用户反馈过）。
 * 所以拼成「我的位置 · 育知路 30号院」：角色在前说明"这是动态的"，
 * 地址在后说明"具体在哪"。手改起点（长按选点 / 搜索 / 设为起点）不加前缀——
 * 那是用户指定的固定点，地址就是它的身份。
 *
 * 【词统一用「我的位置」】与蓝点卡片标题（MapEngine 的 marker title）、
 * 编辑态「使用我的位置」按钮同一个词，三处不再各叫一套。
 */
export const ORIGIN_FOLLOW_LABEL: string = '我的位置'
/** 角色名与地址之间的分隔符：中点比括号、破折号都短，一行能多放两三个字 */
export const ORIGIN_FOLLOW_SEP: string = ' · '

/** 判断起点标签是否还处于"跟随定位"状态（空串也算，刚重置时还没写回） */
export function isFollowOriginLabel(label: string): boolean {
  return label === '' || label.startsWith(ORIGIN_FOLLOW_LABEL)
}

/**
 * 把「跟随定位」的起点名转成固定点名称，供调换起终点时用。
 *
 * 【为什么要剥前缀】调换后旧起点变成终点，而终点是一个写死的坐标，
 * 不再跟着用户走。留着「我的位置」前缀会让人以为终点会动；传给花瓣地图的
 * destinationName 也不该带这种动态语义。
 * 只剩角色名（没反查到地址）时保留原样——「终点：我的位置」读起来是对的。
 */
export function toFixedPointName(label: string): string {
  if (!label.startsWith(ORIGIN_FOLLOW_LABEL)) {
    return label
  }
  let rest: string = label.substring(ORIGIN_FOLLOW_LABEL.length).trim()
  if (rest === '') {
    return ORIGIN_FOLLOW_LABEL
  }
  if (rest.startsWith('·')) {
    rest = rest.substring(1).trim()
  }
  return rest !== '' ? rest : ORIGIN_FOLLOW_LABEL
}

export interface RoutePanelCollapseState {
  routePanelVisible: boolean
  /** 信息卡打开时临时收起路线面板；路线数据与地图折线仍保留 */
  routePanelCollapsed: boolean
}

export interface RoutePanelState extends MarkerSelectionState, RoutePanelCollapseState {
  selectedMarker: MapMarkerData | null
  routeLoading: boolean
  /** 「等待用户点开始规划」状态：面板已开但还没真正算路 */
  routeAwaitingConfirm: boolean
  routeItems: Array<RoutePlanItem>
  routeSelectedIndex: number
  routeCameras: Array<MatchedCamera>
  routeOriginLabel: string
  routeDestinationName: string
  routeMessage: string
  routeResultText: string
  routeResultOk: boolean
  routeManualDetourAvailable: boolean
  routeTarget: MapMarkerData | null
  routeCameraPool: Array<CameraCandidate>
  routeFailedClusters: Array<AvoidFailedCluster>
  routeOriginOverride: mapCommon.LatLng | null
  /**
   * 用户手动长按添加的途经点（底图坐标系，按添加顺序经过）。
   * 非空时作为"固定途经点"参与规划与自动规避：navi 按途经点算路，
   * 规避算法在剩余名额内继续布绕行点（见
   * MapPage.planRouteForSelected），摄像头比对仍照做并如实展示。
   * 与 routeOriginOverride 同寿命：整条线重开（keepOrigin=false）时清空，
   * 改终点/切模式等重算时保留。
   */
  routeViaWaypoints: Array<mapCommon.LatLng>
  /**
   * 用户长按地图设置的避让点（底图坐标系）。语义：路线不要从这里经过——
   * 规划时并入摄像头比对池副本参与规避（150 米口径，与在拍点位同判据），
   * 但不占 navi 途经点名额、不作为固定途经点传给 navi；
   * 面板"途经拍摄点"徽标与列表仍只统计真实摄像头（见 planRouteForSelected）。
   * 与 routeViaWaypoints 同寿命：整条线重开（keepOrigin=false）时清空，
   * 改终点/切模式等重算时保留。
   */
  routeAvoidPoints: Array<mapCommon.LatLng>
  /**
   * 当前显示的路线是否已"过期"：用户改了规划条件（增删途经点/避让点、起终点调换、
   * 切换进京证状态），但还没重算。
   *
   * 【为什么不直接自动重算】一次规划动辄几秒到几十秒（长路线 avoid 阶段实测 48s），
   * 加一个点就整算一遍，连加三个要等三遍。改成攒着：列表立刻更新，路线保持原样，
   * 底部按钮换成「重新规划」，用户改完自己点一次。
   *
   * 【必须显式暴露】过期时路线与列表已经对不上，此时既不能给导航按钮，
   * 也不能让用户以为新条件已经生效——见 RoutePanel.PanelFooter 的分支。
   */
  routeStale: boolean
  editingEnd: string
}

/**
 * 打开路线面板并填好起终点（不发起算路）。
 *
 * @param destName 终点显示名。传空串则退回 target.title。
 *   【为什么需要这个参数】长按地图弹出的虚拟标记 title 固定是「长按位置」，
 *   拿它当终点名，面板上就永远显示「长按位置」而不是用户真正选的那条街。
 *   调用方（选点卡的「路线」按钮）手里有逆地理回来的地址，直接传进来。
 *   【必须在调用前取】本函数第一行就 dismissSelectedMarkerState，会把
 *   selectedMarkerAddress 清空。
 */
export function prepareRoutePlanningState(
  state: RoutePanelState,
  target: MapMarkerData,
  keepOrigin: boolean,
  destName: string = ''
): void {
  dismissSelectedMarkerState(state)
  state.routePanelVisible = true
  state.routePanelCollapsed = false
  // 【不立刻 loading】等用户点面板底部的「开始规划」才真正发起请求。
  // 这里只把面板打开、起终点填好，让用户先确认要算这条线。
  state.routeLoading = false
  state.routeAwaitingConfirm = true
  state.routeStale = false
  state.routeMessage = ''
  state.routeResultText = ''
  state.routeResultOk = false
  state.routeManualDetourAvailable = false
  state.routeItems = []
  state.routeCameras = []
  state.routeSelectedIndex = 0
  state.routeDestinationName = destName !== '' ? destName : target.title
  state.routeCameraPool = []
  state.routeFailedClusters = []
  state.editingEnd = ''
  state.routeTarget = target
  if (!keepOrigin) {
    state.routeOriginLabel = ''
    state.routeOriginOverride = null
    // 途经点/避让点与手改起点同寿命：只换起点（keepOrigin=true）时保留，
    // 整条线重开（选了新目标/重新进入路线模式）时清空重来。
    state.routeViaWaypoints = []
    state.routeAvoidPoints = []
  }
}

export function resetRoutePlanState(state: RoutePanelState): void {
  state.routePanelVisible = false
  state.routePanelCollapsed = false
  state.routeLoading = false
  state.routeAwaitingConfirm = false
  state.routeStale = false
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
  state.routeViaWaypoints = []
  state.routeAvoidPoints = []
  state.editingEnd = ''
}

export function collapseRoutePanelForMarker(state: RoutePanelCollapseState): void {
  if (!state.routePanelVisible) {
    return
  }
  state.routePanelVisible = false
  state.routePanelCollapsed = true
}

export function restoreRoutePanelAfterMarker(state: RoutePanelCollapseState): void {
  if (!state.routePanelCollapsed) {
    return
  }
  state.routePanelCollapsed = false
  state.routePanelVisible = true
}
