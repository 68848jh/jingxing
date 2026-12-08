/**
 * 京行 - 地图首页
 *
 * 全屏地图 + 顶部搜索/筛选浮层 + 底部图例条。
 *
 * 【能力边界，请诚实看待】
 *   - 地图渲染：真实接入 Map Kit，鉴权已通过
 *   - 定位：真实调用 Location Kit，权限被拒或定位关闭都如实告知；
 *     地图就绪后自动定位并移动相机到当前位置，同时开启 Map Kit
 *     自带的蓝色定位点图层；定位坐标（WGS84）经 rectifyCoordinate
 *     对齐到底图后才移动相机
 *   - "我的位置"标记：系统定位图层开启后由蓝色定位点承担，
 *     不再重复画自定义标记
 *   - 监控点位：内置公开点位数据集（北京主要路口交通监控），
 *     WGS84 坐标经 rectifyCoordinate 批量对齐后上图标绘；
 *     点击标记弹出信息卡（名称、类型、核实状态、描述、来源）；
 *     支持"刷新"（重拉数据源）这一动态管理入口；
 *     支持摄像头类别筛选（全部展示 / 仅进京证 / 仅高峰期 / 仅六环内）；
 *     监控点位按 A/B/C/D 分类着色（红：六环内进京证 / 橙：高峰期限行 /
 *     灰：停拍或个例 / 蓝：六环外区域提示），可信度为独立标识
 *   - 点位订正与实景图维护全部在云端后台完成，应用内不设管理员模式；
 *     用户发现问题走点位卡底部的「信息有误？反馈」邮件通道
 *   - 地图图层：接入 Map Kit 自带底图类型切换（标准 / 地形 / 卫星 / 混合），
 *     入口为右侧缩放按钮下方的"图层"按钮，选中即时生效并随地图重载恢复；
 *     面板内含 Map Kit 自带实时路况开关（默认开启）；监控点位保持常开。
 *
 * 【结构约束，务必不要改】
 * 1. MapComponent 必须是本页面 build() 的**直接子节点**：
 *    - 包进独立 @Component struct：mapCallback 可能永不触发（Phase 2 实测）；
 *    - 包进 @Builder 方法再调用：同样不触发（2026-11-03 真机复测）。
 *    症状都是"底图照常渲染，但拿不到 controller，加载态永远挂着"。
 * 2. mapOptions / mapCallback 两个入参的**引用**在整个生命周期内不能变
 *    （都是 private 成员，不参与状态观察，天然满足）。
 * 3. 就绪判定只认 mapLoad 事件（MapEngine 内看门狗兜底），
 *    绝不能用 mapCallback 的 err 或 getCameraPosition 判断地图可用。
 */

import { common } from '@kit.AbilityKit'
import {
  mapCommon,
  map,
  MapComponent,
  petalMaps
} from '@kit.MapKit'
import { AsyncCallback, BusinessError } from '@kit.BasicServicesKit'
import { makeLogger } from '../utils/AppLog'
import { yieldToUi as yieldFrame, resetYieldClock } from '../utils/CoopYield'
import { image } from '@kit.ImageKit'
import { SearchBar } from '../components/SearchBar'
import { FixedConfig } from '../config/FixedConfig'
import { ToastTip } from '../components/ToastTip'
import { StartupNoticeCard } from '../components/StartupNoticeCard'
import { onboardingTipService } from '../services/OnboardingTipService'
import { CameraUpdateNotice, NOTICE_KEY, NOTICE_PENDING_KEY } from '../services/CameraDataUpdater'
import { MarkerInfoCard } from '../components/MarkerInfoCard'
import { RoutePanel } from '../components/RoutePanel'
import { NavPanel } from '../components/NavPanel'
import { CameraFilterChips } from '../components/CameraFilterChips'
import {
  BEIJING_CENTER,
  BEIJING_ZOOM,
  MapCommandType,
  MapEngine,
  MapReadyState,
  zoomLabel
} from '../map/MapEngine'
import {
  CameraFilterKind,
  CoordSystem,
  GeoPoint,
  MapMarkerData,
  MapMarkerProvider,
  MarkerKind,
  PermitStatus
} from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import {
  FavoriteItem,
  FavoriteType,
  RouteFavoritePayload,
  buildFavoriteId
} from '../models/FavoriteModel'
import { favoriteService } from '../services/FavoriteService'
import { LocateResult, LocateState, LocationPermLevel, LocationService } from '../services/LocationService'
import { SearchHistoryItem, searchHistoryService } from '../services/SearchHistoryService'
import {
  PENDING_ROUTE_NAV,
  RouteNavRequest,
  RouteSnapshot,
  routeSnapshotService
} from '../services/RouteSnapshotService'
import { placeSearchService, ReverseAddressInfo } from '../services/PlaceSearchService'
import {
  PENDING_ROUTE_REPLAN,
  RouteHistoryItem,
  RouteHistoryService,
  RouteReplanRequest,
  RouteWaypoint,
  routeHistoryService
} from '../services/RouteHistoryService'
import {
  LearningSegmentData,
  LearningSuccessInput,
  routeLearningService
} from '../services/RouteLearningService'
import {
  fillPlaceInfo as fillPlaceInfoAction,
  placeDisplayTitle as placeDisplayTitleAction,
  resetPlaceInfo as resetPlaceInfoAction,
  togglePlaceFavorite as togglePlaceFavoriteAction,
  upgradePoiTitle as upgradePoiTitleAction
} from './MapPlaceActions'
import { dismissSelectedMarkerState } from './MapSelectionState'
import {
  isFollowOriginLabel,
  ORIGIN_FOLLOW_LABEL,
  ORIGIN_FOLLOW_SEP,
  prepareRoutePlanningState
} from './MapRouteState'
import { closeRouteMode, stopNavTracking } from './MapNavActions'
import {
  applyRouteSelection as applyRouteSelectionAction,
  buildAvoidPointCandidates,
  buildRouteCameraPool as buildRouteCameraPoolAction,
  describeAvoidSuccess,
  describeSelectedRoute,
  describeSelectedRouteByCount,
  pickAvoidBases
} from './MapRouteActions'
import { navTickFlow, startNavFlow } from './MapNavFlow'
import { NavRouteCamera } from './MapNavState'
import { updateSearchHistoryBoard } from './MapSearchState'
import { bindEngineCallbacks, LONG_PRESS_MARKER_ID } from './MapEngineBindings'
import {
  closeShotViewer,
  loadCameraShot,
  openShotViewer
} from './MapShotActions'
import {
  changeSearchText,
  clearSearchHistory,
  pickSearchHistory,
  removeSearchHistory,
  submitSearch
} from './MapSearchActions'
import {
  addRouteAvoidPoint,
  addRouteViaWaypoint,
  beginEndpointEdit,
  cancelEndpointEdit,
  changeEndpointText,
  confirmEndpoint,
  removeRouteAvoidPoint,
  removeRouteViaWaypoint,
  setRouteDestinationAt,
  setRouteOriginAt,
  swapRouteEndpoints,
  useMyLocationAsOrigin
} from './MapEndpointActions'
import {
  prepareMapLifecycle,
  reloadMapLifecycle,
  sendMapCommand,
  teardownMapLifecycle
} from './MapLifecycle'
import { cameraJsonService, mergedCameraProvider } from '../services/CameraJsonService'
import {
  TrafficRuleData,
  TrafficRuleState,
  TrafficRuleTip,
  trafficRuleService
} from '../services/TrafficRuleService'
import {
  AvoidFailedCluster,
  AvoidPlanOutcome,
  AVOID_VARIANT_POLICIES,
  AVOID_WAYPOINT_LIMIT,
  AUTO_DETOUR_MAX_DISTANCE_M,
  CameraCandidate,
  MatchedCamera,
  RouteCameraSummary,
  RoutePlanItem,
  RoutePlanResult,
  RouteService,
  routeService,
  WalkCorridorBudget
} from '../services/RouteService'
import {
  LOGIN_TIP_COMMENT,
  LOGIN_TIP_NAVI,
  LOGIN_TIP_ROUTE,
  huaweiAccountService,
  requireLoginForComment,
  requireLoginForNavi,
  requireLoginForRoute
} from '../services/HuaweiAccountService'
import {
  CommentItem,
  CommentListResult,
  CommentPostResult,
  commentService,
  formatCommentTime
} from '../services/CommentService'
import {
  REMOTE_CONFIG_VERSION_KEY,
  RemoteNoticeConfig,
  remoteConfigService
} from '../services/RemoteConfigService'
import { MODE_NORMAL, RouteModeSpec, routeModeSpec } from '../services/RoutePlanModeService'
import { permitStatusService, permitStatusSpec } from '../services/PermitStatusService'
import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_ACCENT_LIGHT,
  COLOR_BORDER_TEXT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CAMERA_INNER_PERMIT,
  COLOR_CAMERA_OUTER_PERMIT,
  COLOR_CAMERA_PEAK_HOURS,
  COLOR_CAMERA_STOPPED,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_SCRIM_LIGHT,
  COLOR_SCRIM_NAV,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_BRAND_BUTTON,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_BUTTON,
  TEXT_CAPTION_SMALL,
  TEXT_CHIP_TIGHT,
  TEXT_DOT,
  TEXT_NAV
} from '../utils/AppTheme'
const log = makeLogger('MapPage')
/** 日志出口，见 utils/AppLog 说明：单参数输出，避免多参 hilog 抛异常被原生层吞掉。 */
function logi(msg: string): void {
  log.i(msg)
}
function loge(msg: string): void {
  log.e(msg)
}
function logw(msg: string): void {
  log.w(msg)
}
/**
 * 尽力而为地读取错误码。
 * err.code 在部分版本上访问即抛异常，这里吞掉并保证永远返回字符串。
 */
function safeErrCode(err: BusinessError): string {
  if (err === undefined) {
    return ''
  }
  try {
    return '（错误码 ' + sv(err.code) + '）'
  } catch (e) {
    return ''
  }
}
/** 任意值安全转字符串，永不抛异常 */
function sv(value: Object): string {
  if (value === undefined) {
    return 'undef'
  }
  if (value === null) {
    return 'null'
  }
  return String(value)
}
/** 定位成功后相机拉近到的级别 */
const LOCATE_ZOOM: number = 16
/**
 * 顶部悬浮栏占用的高度（vp）。
 * 地图全屏后顶栏是浮层，角标和缩放按钮必须让开这段，
 * 否则会和搜索胶囊、筛选 chips 叠在一起。
 *
 * 搜索与筛选合并成一行后只剩一行：
 *   控件 40vp + 上下 padding 8/6 = 54。
 * 控件高度是 40 而不是 32：筛选 chip 可点，点击热区必须 ≥40vp×40vp。
 * 改动 TopBar 的内边距/控件高度时要同步调这里。
 */
const TOP_BAR_RESERVED: number = 54
/**
 * 顶部常驻公告条的高度与它跟顶栏之间的间距（vp）。
 *
 * 【为什么布局高度仍是 40】关闭按钮的热区要过应用市场的 UX 检测（≥40vp），
 * 条子比按钮矮就会被判成"点击区域过小"。所以布局容器保持 40，
 * 只把看得见的底色块缩到 NOTICE_BAR_VISUAL_HEIGHT 并居中，视觉上下留白变小，
 * 热区不打折。容器上下各有 5vp 透明边，故与顶栏的间距取 0。
 *
 * 【只在有公告时占位】见 MapPage.topReserved()：没公告时这块高度要还给地图，
 * 不能常驻留白——顶部本来就挤。
 */
const NOTICE_BAR_HEIGHT: number = 40
const NOTICE_BAR_VISUAL_HEIGHT: number = 30
const NOTICE_BAR_GAP: number = 0
/** 公告条的层级：压过限行(12)与顶栏(20)，低于路线面板(30) */
const Z_NOTICE_BAR: number = 22
/**
 * 缩放按钮在顶栏让位之外再往下沉的量（vp）。
 * 顶栏和地图现在不重叠了，按钮贴着地图上沿会显得挤在搜索框正下方，
 * 往下推一点让它在视觉上"落进地图里"。
 */
const ZOOM_BUTTON_EXTRA_TOP: number = 16
/** 重载地图时，卸载与重挂 MapComponent 之间的间隔 */
const RELOAD_GAP_MS: number = 150
/**
 * 地图控件自带"我的位置"按钮在右下角占用的宽度（vp）。
 * 该按钮由地图内部绘制、层级压不住，底部图例卡片必须横向让开这段，
 * 否则两者会叠在一起：按钮的半透明底会从卡片下沿透出来，
 * 点卡片右端也容易误触成地图定位。
 * 实测按钮横向占 1145~1280px（135px ≈ 34vp），取 36 留 2vp 保险。
 */
const MAP_LOCATE_BTN_RESERVED: number = 36
/**
 * 色标卡内容宽度（vp）。两列各占 50%，最长一项是"高峰期限行"5 个字。
 *
 * 【为什么是 148】两列各 74，减去圆点 12 + 间距 4，留给文字 58；
 * 11 号字 5 个字是 55，还剩 3vp 余量。原来是 132（每列 66、留给文字 50），
 * 5 个字的说明被硬切掉末尾——应用市场 UX 自检（2026-12-04）报的
 * "文字内容截断"就落在底部色标卡这一片。卡片总宽 148 + 左右内边距 20 = 168，
 * 屏幕 387.7 减去页面边距 32 与定位按钮让位 36 仍有 319，不会顶到右边。
 */
const LEGEND_CARD_WIDTH: number = 148
/**
 * 底部色标卡占用的高度（vp），供其他浮层让位。
 *
 * 实测色标卡 [54,2390][566,2528]：高 138px = 46vp，
 * 加上底部外边距 8（BottomLegendBar 的 padding.bottom），共约 54。
 * 再留 8 的呼吸，取 62 —— 太小会让信息卡按钮压回色标上，太大浪费地图视野。
 */
const LEGEND_BAR_RESERVED: number = 62
/**
 * 底部导航栏浮层盖住的布局高度（vp），地图页贴底的浮层要让开这一段。
 *
 * 【为什么需要】Index.ets 为让 Tabs 首帧尺寸确定，改成了
 * Stack { Tabs.height('100%'); BottomNavigation }——导航栏不再占布局高度，
 * 而是**浮在** Tabs 之上。MapPage 的坐标系因此延伸到导航栏底下：
 *   1. 地图自带的"回到当前位置"按钮由 SDK 固定在控件右下角
 *      （SDK 只给 setMyLocationControlsEnabled 开关，没有位置接口），
 *      不移就会整个被导航栏盖住，表现为"定位按钮不见了"。
 *   2. BottomLegendBar 贴底对齐，同样会被压掉。
 *
 * 【数值怎么来的】实测布局树（模拟器 1320x2848、density 3.375）：
 *   TabContent 高度已由系统扣掉底部安全区，范围为 y 132→2754；
 *   导航栏内容行 y 2555→2754（高 199px），再往下 2754→2848 是手势条
 *   （这部分 TabContent 本来就没占）。
 *
 *   **所以这里只让开 199px = 59vp，不是 87vp。**
 *   早先按"导航栏外壳 2555→2848 = 293px"算成 87，多减了一次安全区，
 *   地图底边因此比导航栏上沿高出 90px，出现一条灰白留空带。
 *
 * 【别改回外壳高度】安全区已经被 TabContent 扣过，再加会重复扣。
 */
const BOTTOM_NAV_RESERVED: number = 59
/**
 * 层级（zIndex）：地图全屏后所有 UI 都是浮在地图上的兄弟节点，
 * 而 MapComponent 内部自带一个铺满全屏的可点击容器，
 * 默认 zIndex 全是 0 时命中测试会被地图抢走，浮在上面的按钮点了没反应。
 * 数值本身无意义，只要保证「面板 > 顶栏/图例 > 角标 > 地图」的先后顺序。
 */
const Z_OVERLAY: number = 10
/** 顶栏 / 底部图例的层级（只在各自父容器内比较，见 MapOverlay 的按钮让位说明） */
const Z_TOPBAR: number = 20
/** 路线面板 / 导航面板：贴屏幕底部的大面板，展开时约占下半屏 */
const Z_PANEL: number = 30
/**
 * 标记信息卡必须单独一层，且高于 Z_TOPBAR 与 Z_PANEL。
 *
 * 【为什么不能再挂在 Z_OVERLAY 里】信息卡是从底部弹出的，底部那一排
 * "路线 / 导航"按钮与底部色标卡（Z_TOPBAR）横竖都重叠：实测信息卡
 * [92,1994][1228,2555] 的按钮行在 y 2418~2515，色标卡 [54,2390][566,2528]
 * 正好压在上面，"路线"按钮左半截被整块盖住、点击也被色标卡吃掉。
 * 提到 Z_TOPBAR 之上后，卡片自己让出色标卡的高度（见 MapOverlay 的底部内边距），
 * 两者上下分区不再重叠。
 *
 * 【也必须高于 Z_PANEL】路线面板展开时（约占下半屏），长按地图弹出的选点卡
 * 整块落在面板背后——`dumpLayout` 里四个动作 `visible=true`，屏幕上却一个都
 * 看不见、点不到（卡片固定落在 y≈1615~2306，面板一展开正好盖住）。
 * 于是"规划完再添加途经点"必须先手动把面板拖到收起档，是个隐形门槛。
 * 卡片本来就是模态交互（自带 Z_SCRIM 暗化 + Z_MODAL_SCRIM 拦截），
 * 压在面板之上才是它应有的位置：选完一个动作卡片自己关掉，面板随即回来。
 *
 * 【别写死 31】用 Z_PANEL + 1 表达依赖，否则以后调 Z_PANEL 会静默复现这个 bug。
 */
const Z_MARKER_CARD: number = Z_PANEL + 1
/**
 * 信息卡弹出时的暗化层：必须高于色标卡（Z_TOPBAR）与缩放按钮（Z_OVERLAY）。
 *
 * 【为什么不能跟着卡片一起挂在 25/36 上】暗化只在"比它低的层"上生效。
 * 实测信息卡弹出后，卡片下方那条 62vp 的底部带（色标卡所在处）明显比
 * 卡片上方的地图亮一个色阶——暗化层虽然铺满整屏，但色标卡、缩放按钮
 * 都挂在它上面或平等位置，没被压暗，于是形成一条横贯屏幕的分界线。
 * 把暗化单独提到 Z_SCRIM 后，除卡片外的所有浮层（顶栏、色标卡、缩放按钮）
 * 一起被压暗，视觉上只剩"信息卡 + 一层罩子"。
 *
 * 必须低于 Z_MODAL_SCRIM（35）：拦截层要吃掉卡片外的所有触摸，暗化只是视觉，
 * 两者层级颠倒会让拦截层躲在暗化底下，卡片外就又能点到地图了。
 */
const Z_SCRIM: number = 34
/** 信息卡弹出时全屏暗化的强度（等价于 40% 黑） */
const Z_SCRIM_OPACITY: number = 0.4
/**
 * 全屏实景图：必须在信息卡那一整套之上。
 *
 * 【为什么是 38 而不是 28】卡片弹出时同时挂着三层：暗化层 Z_SCRIM(34)、
 * 模态拦截层 Z_MODAL_SCRIM(35)、卡片本体 Z_MARKER_CARD_TOP(36)。实景图
 * 层原来挂在 28，等于被这三层全部压住——图会被暗化 40%，而且整块触摸
 * 被拦截层吃掉，点哪儿都没反应。这个 bug 一直没暴露，是因为实景图功能
 * 在管理员模式下线后就没有写入口，全屏层从来没真正打开过。
 * 取 38：高于卡片，低于 Toast(40)——看图时弹出的轻提示仍要可见。
 */
const Z_SHOT_VIEWER: number = 38
/**
 * 卡片弹出的"模态拦截层"：压住除信息卡以外的一切。
 *
 * 【这一层只在 MarkerInfoCardLayer 内部比大小】34/35/36 这三个值都写在同一个
 * Stack 里，只决定"暗化 / 拦截 / 卡片"三者的先后，不参与外层兄弟节点排序——
 * 整个 Stack 对外只有 Z_MARKER_CARD(31) 一个层级。所以这里写成 35 不需要
 * 去和 Z_PANEL(30)、Z_TOAST(40) 对齐，改外层才是改可见性。
 *
 * 【为什么不能和信息卡同层】实测卡片弹出后整个页面冻住——✕ 没反应、
 * 顶栏搜索点不开、点地图空白也关不掉。原因：MarkerInfoCardLayer 是一个
 * 全屏的 Block 层，拦截层若和卡片同层，命中测试按兄弟顺序走，卡片之外那些
 * 更高的层（底部 TabBar、MapOverlay 的定位按钮、路线面板）照样接住触摸。
 * 一摸就落进某个更高的层，手指看着点在 ✕ 上，实际点到了底部 TabBar 那一带。
 * 所以拦截层必须是"除卡片外最高"的一层，只让卡片本身高过它。
 */
const Z_MODAL_SCRIM: number = 35
/** 信息卡本体：高于拦截层，才能正常点按钮和 ✕ */
const Z_MARKER_CARD_TOP: number = 36
const Z_TOAST: number = 40
/**
 * 限行提示的层级与内缩量。
 *
 * 位置不在这里定：它跟着地图左上角的"第一行"走——普通用户态那一行本来就是空的，
 * 提示直接坐进去；管理员态那一行被视野角标占着，提示与角标**同行并排**
 * （见 MapOverlay 的 topRowSpace）。
 *
 * 层级低于 Z_OVERLAY：信息卡弹出时它会跟着地图一起被暗化层压暗。
 */
const Z_TRAFFIC_RULE: number = 12
/** 提示块贴地图左沿的内缩量（vp），与缩放按钮的 right:10 对称 */
const TRAFFIC_RULE_INSET: number = 10
/** 改完起点后相机跳到新起点用的缩放级：16 ≈ 街区级，能看清具体路口 */
const ROUTE_ORIGIN_FOCUS_ZOOM: number = 16
/** 应用内导航的定位刷新间隔（毫秒）：驾车城区场景 2 秒足够，太密会白耗电 */
const NAV_TICK_MS: number = 2000
/** 导航描线重画的最小进度变化（米）：变化不到这个量就不重建折线 */
const NAV_REDRAW_STEP_M: number = 40
/** 规避重规划最多尝试的基准方案数：每条基准要跑一轮多策略重规划（多次网络请求），
 *  取 3 条（最快 + 2 条备选）在"多给机会"与"不卡界面"之间折中。 */
const AVOID_MAX_BASES: number = 3

/**
 * 图层面板可选的底图类型项（Map Kit 自带地图类型）。
 * 用类而不是对象字面量数组：ArkTS 禁止无类型字面量，且 ForEach 回调需要显式类型。
 */
class MapTypeOption {
  readonly type: mapCommon.MapType
  readonly label: string

  constructor(type: mapCommon.MapType, label: string) {
    this.type = type
    this.label = label
  }
}

/**
 * 图层面板选项：标准 / 地形 / 卫星 / 混合。
 * NONE（空地图）对用户无意义，不提供。
 */
const MAP_TYPE_OPTIONS: MapTypeOption[] = [
  new MapTypeOption(mapCommon.MapType.STANDARD, '标准'),
  new MapTypeOption(mapCommon.MapType.TERRAIN, '地形'),
  new MapTypeOption(mapCommon.MapType.SATELLITE, '卫星'),
  new MapTypeOption(mapCommon.MapType.HYBRID, '混合')
]

/**
 * 图层面板顶部让位（vp）：顶栏让位 + 缩放按钮下沉量 + 三颗按钮
 * （+/−/图层 各 40，间距 8×2）+ 与图层按钮之间留 10 呼吸。
 * 面板浮在图层按钮正下方，位置随按钮列固定。
 */
/**
 * 图层面板的顶部偏移：缩放按钮列（3×40 + 2×8）再往下 10。
 *
 * 【原本是常量，现在是方法】顶部常驻公告条出现后，顶部预留会随"有没有公告"变，
 * 固定值算不准。改成 MapPage.layerPanelTop() 运行时算，见该方法注释。
 */
/**
 * 图层面板展开时右侧浮层 Stack 需要的额外高度（vp）。
 * 面板本体（底图类型 + 路况开关）约 180 + 顶部让位 208 ≈ 390，
 * 基础 180 不够用，展开时按它扩容，保证面板整块落在命中测试区域内。
 */
const LAYER_PANEL_EXTRA_HEIGHT: number = 400
@Component

export struct MapPage {
  // 与其他页面共享的搜索内容
  @Link searchText: string

  /** 搜索历史下拉面板是否展开（内容由 searchHistoryService 提供，这里只管开合） */
  @State searchHistoryVisible: boolean = false
  /** 搜索框是否已展开成输入框（折叠态只显示放大镜图标） */
  @State searchExpanded: boolean = false
  /** 当前应展示的历史候选：空输入时=全部历史，有输入时=匹配项 */
  @State searchHistoryItems: SearchHistoryItem[] = []

  // 地图状态
  @State mapReady: MapReadyState = MapReadyState.INITIALIZING
  @State mapFailDetail: string = ''
  /**
   * 相机状态：**故意不是 @State**。
   *
   * 它们只在动作处理里读（长按选点的兜底起点、日志），build() 里一次都没用到。
   * 写成 @State 的代价是：每次 cameraIdle 都会写这两个值，ArkUI 据此把整个
   * MapPage 标脏、重跑 4000 行的 build()——而相机动画刚结束、原生地图层正在
   * 合成，这一下重排正是"持续缩放时画面撕裂/花屏"的放大器。
   * 需要进 UI 的相机状态再单独开 @State，别把这两个改回去。
   */
  currentZoom: number = BEIJING_ZOOM
  currentCenter: GeoPoint = {
    latitude: BEIJING_CENTER.latitude,
    longitude: BEIJING_CENTER.longitude,
    coord: CoordSystem.GCJ02
  }
  @State locating: boolean = false
  /** 控制地图组件的挂载/卸载，用于失败后的"重载地图" */
  @State mapAlive: boolean = true
  /** 重载 timer 句柄（MapLifecycle 用）：页面销毁前必须取消，否则旧 timer 改写已销毁页面 */
  mapReloadTimer: number = -1

  // 标记点状态：当前选中的点位（信息卡数据源）、地图上的点位数量、自定义点位序号
  @State selectedMarker: MapMarkerData | null = null
  /** 搜索结果卡是否精简模式（地标/地点检索结果不带执法类字段，恢复默认精简内容） */
  @State selectedMarkerCompact: boolean = false
  /**
   * 底图要素模式：底图 POI、长按选点这类"地图自带、不是本应用点位"的选中。
   * 卡片按地图默认地标卡的形态展示：名称、距离、地区、街道、地址、坐标 + 导航/收藏。
   */
  @State selectedMarkerPlaceOnly: boolean = false
  /** 底图要素的地址（逆地理编码结果）；空串表示还没查到或查不到，卡片不显示地址行 */
  @State selectedMarkerAddress: string = ''
  /** 底图要素的地区（市 + 区） */
  @State selectedMarkerRegion: string = ''
  /** 底图要素的街道/乡镇 */
  @State selectedMarkerStreet: string = ''
  /** 底图要素的道路 + 门牌 */
  @State selectedMarkerRoad: string = ''
  /**
   * 当前位置到底图要素的直线距离（米），负数表示还没定位到。
   * 卡片据此决定显不显示距离行，不用 0 或"未知"凑数。
   */
  @State selectedMarkerDistanceM: number = -1
  /** 当前底图要素是否已收藏 */
  @State selectedMarkerFavorited: boolean = false
  /**
   * 当前选中摄像头点位是否已有实景图。卡片据此决定显不显示「实景图」按钮。
   *
   * 只存布尔值：卡片已经不画缩略图了，为了一次显隐判断去解码整张图没意义。
   * 真正的解码发生在用户点开全屏时（loadPreview）。
   */
  @State selectedMarkerHasShot: boolean = false

  // ---------- 点位评论 ----------

  /** 评论半模态是否可见（bindSheet 双向绑定） */
  @State commentSheetVisible: boolean = false
  /** 当前点位的评论列表，新的在前 */
  @State comments: CommentItem[] = []
  /** 当前点位的评论总数，卡片入口显示「评论 3」用 */
  @State commentCount: number = 0
  /** 首次加载中（已有数据时刷新不显示 loading，避免列表闪烁） */
  @State commentLoading: boolean = false
  /** 输入框内容 */
  @State commentText: string = ''
  /** 发送中：防止连点发出两条 */
  @State commentSending: boolean = false
  /** 错误提示（限流、未登录、网络），显示在输入框上方 */
  @State commentError: string = ''
  /** 还有更早的评论可以加载 */
  @State commentHasMore: boolean = false
  /** 正在加载下一页（底部显示"加载中"） */
  @State commentLoadingMore: boolean = false
  /**
   * 评论列表当前属于哪个点位键。
   *
   * 【为什么需要】卡片弹出时预取评论，用户可能马上切到另一个点位。
   * 请求回来时必须确认"这份数据还是当前这张卡的"，否则会把上个点位的评论
   * 显示在新卡片上——比不显示更糟。
   */
  private commentKey: string = ''
  /** 列表缓存时间戳，0 表示没有可用缓存 */
  private commentCacheTs: number = 0
  /** 本次会话已举报过的评论 id，防止连点把同一条刷到自动隐藏 */
  private reportedCommentIds: Set<number> = new Set<number>()

  /**
   * 全屏实景图查看层是否可见。
   *
   * 单独一层而不复用卡片里的缩略图：卡片是 140vp 高的条状区域，
   * 要看清"杆子上有几个镜头、朝哪边"，必须整屏看。
   */
  @State shotViewerVisible: boolean = false

  /** 全屏预览用的图（比缩略图大，按屏幕量级解码） */
  @State shotViewerPixel: image.PixelMap | undefined = undefined

  /** 全屏预览的标题（点位名），让用户知道这张图属于哪个点位 */
  @State shotViewerTitle: string = ''
  /** 全屏层已确认该点位没有实景图（用于区分"加载中"和"确实没有"） */
  @State shotViewerEmpty: boolean = false
  /** 预览所属点位：防止旧解码结果落到新点位 */
  shotViewerMarkerId: string = ''
  /** 页面销毁后禁止启动新的图片保存与解码 */
  pageDisposed: boolean = false
  /** 缩略图加载请求序号：每次发起新加载递增，旧请求回来直接作废（MapShotActions 用） */
  shotLoadSeq: number = 0
  /** 全屏预览加载请求序号：连续打开/关闭时旧请求不得写入新会话（MapShotActions 用） */
  shotViewerLoadSeq: number = 0
  /**
   * 最近一次成功定位到的本机位置（WGS84 原始坐标），无定位时为 null。
   * 只用于算"到选中地点的直线距离"这一个数，不参与上图渲染。
   * 存着而不是每次点击都重新定位：定位是几秒级的系统调用，
   * 为了给卡片补一个距离去等它，卡片就得卡住不弹。
   */
  /** 供 MapPlaceActions 等拆分模块通过 host 接口读写，不能声明为 private */
  lastKnownPosition: GeoPoint | null = null
  /**
   * 当前图上的点位数：**故意不是 @State**。
   * 产品口径明确不展示统计信息，build() 里没人读它；写成 @State 只会让每次
   * 点位同步（含缩放的每一次重建）多触发一轮整页 build()。
   */
  markerCount: number = 0

  /**
   * 摄像头类别筛选（全部展示 / 仅进京证 / 仅高峰期 / 仅六环内）。
   *
   * 【选中态不在这里】它归 CameraFilterChips 自己持有：这个字段原来写成 @State，
   * 点一下 chip 就把本页四千多行的 build() 整棵重跑（实测 JS 19ms）。
   * 这里只负责把选中的类别转给地图引擎。
   */

  // 地图图层（Map Kit 自带底图类型切换）
  /** 图层面板是否展开 */
  @State layerPanelVisible: boolean = false
  /**
   * 底部图例是否收起（收成右下角一个小胶囊）。
   *
   * 【为什么要这个状态】点地图空白处原本什么都不变——卡片和面板都关着时，
   * 界面上没有任何反馈。应用市场「点击响应时延」检测量的正是这一下，
   * 从自检 trace 看它一直等到 +249ms 才抓到一次地图瓦片刷新（判 274ms 不通过）。
   * 点空白顺手把图例收起来，屏幕上立刻有一块区域变化，也符合"想看地图就把图例让开"。
   *
   * 【为什么不持久化】每次启动都默认展开：收起的记忆会让"第一次点空白"重新变成
   * 无响应，正好把要解决的问题又带回来。
   */
  @State legendCollapsed: boolean = false
  /** 当前底图类型（与 engine 同步，驱动图层面板选中态） */
  @State mapType: mapCommon.MapType = mapCommon.MapType.STANDARD
  /** 实时路况图层是否开启（Map Kit 自带能力，默认开启，图层面板内可关） */
  @State trafficOn: boolean = true

  /**
   * 华为账号登录状态。路线规划/导航是登录后功能：
   * 未登录时所有规划入口统一拦截（见 requireLogin）。
   * 用 @StorageProp 而不是每次 isLoggedIn()：退出登录的瞬间要能主动
   * 把已经算好的路线关掉，否则会出现"已退出登录、路线还在展开"的错位。
   */
  @StorageProp('hwAccountLoggedIn') @Watch('onLoginStateChanged') hwAccountLoggedIn: boolean = false

  /**
   * 路线规划模式（"我的"页切换，安全/常规/激进）。
   * 用 @StorageProp 而不是一次性读取：在"我的"页切换后切换回地图页，
   * 这里要能感知到变化并立即按新模式重算当前路线。
   */
  @StorageProp('routePlanMode') routePlanMode: string = MODE_NORMAL
  /** 上一次实际参与规划的模式值：用于识别"模式真的变了"，避免首帧误触发重算 */
  private lastPlanMode: string = ''
  /** 模式切换触发的重算进行中标志：防止连续切换叠加多次规划 */
  private modeReplanBusy: boolean = false

  /**
   * 进京证持证状态（未办理 / 六环外）。
   * 决定参与规避计算的点位范围：办六环外证后，六环外的执法点位不再计入。
   * 用 @StorageProp 与 PermitStatusService 双向同步，切换后面板立即反映。
   */
  @StorageProp('permitStatus') permitStatus: string = PermitStatus.NONE

  /** Tabs 保活下也要响应前后台切换，及时关闭定位图层并停止导航轮询。 */
  @StorageProp('appForeground') @Watch('onAppForegroundChanged') appForeground: boolean = true

  /**
   * 用户是否已同意隐私政策。
   *
   * 【为什么地图页要盯这个值】同意前引擎把定位图层按关闭处理、也不发定位请求；
   * 用户点「同意并继续」后，要靠这里把定位能力接回来——否则要等下次冷启动
   * 才会定位，用户会以为"同意完还是定不到位"。
   * 状态源在 PrivacyConsentService，写入时同步 AppStorage。
   */
  @StorageProp('privacyAgreed') @Watch('onPrivacyAgreedChanged') privacyAgreed: boolean = false

  /**
   * 点位数据更新信号：Index 每日首次检查发现新数据后写入版本号。
   *
   * 【为什么用 @StorageProp + @Watch】Tabs 保活下 MapPage 不会重建，
   * aboutToAppear 不再执行；只有 @Watch 能在信号写入的瞬间被叫醒。
   * 收到后重新加载数据 → 作废合并缓存 → 重画地图，本次打开即见新数据。
   *
   * 【初始值不触发 @Watch】若更新在 MapPage 创建之前就完成了，
   * 本页首次 load 读到的已经是新文件，无需额外处理。
   */
  @StorageProp('cameraDataVersion') @Watch('onCameraDataChanged') cameraDataVersion: number = 0
  /** 已应用过的版本号：@Watch 与并发场景可能各触发一次，必须幂等 */
  private appliedDataVersion: number = 0

  /**
   * 「从收藏页跳回地图」的跨页通信槽位。
   *
   * 【为什么用 AppStorage 而不是 router 参数】Tab 切换不走 router，
   * 收藏页与地图页是同层级的兄弟组件，没有路由栈可压参数；
   * 全局事件总线又得手动 on/off 容易漏。AppStorage 是项目里已有的
   * 跨页通信机制（routePlanMode 也在用），最简单可靠。
   *
   * 【通信协议】
   *   - 收藏页点击收藏项 → 写入 FavoriteItem 序列化后的 JSON 字符串
   *   - 地图页 @StorageProp 变化 → 触发 onPendingFocusFavoriteChanged，
   *     立即消费：定位 + 弹出信息卡，然后清空槽位（避免下次进图又跳一次）
   *   - 空串 = 无待处理跳转
   *
   * 【为什么不能放在 aboutToAppear】Tabs 保活下，从收藏页切回地图
   * 不会触发 aboutToAppear（页面从未销毁），只有 @Watch 才能在数据
   * 变化瞬间被叫醒。这也是 @StorageProp + @Watch 的标准用法。
   */
  @StorageProp('pendingFocusFavorite')
  @Watch('onPendingFocusFavoriteChanged')
  pendingFocusFavorite: string = ''
  /** 上帧已消费的 pendingFocusFavorite 值：避免同一份数据被重复消费 */
  private lastConsumedFavorite: string = ''

  /**
   * 「从规划历史页/收藏页回来重算路线」的跨页槽位。
   *
   * 与 pendingFocusFavorite 同一套机制：写 JSON 字符串 → router.back() →
   * 本页 @Watch 消费后立即清空，避免下次切回地图又重算一次。
   */
  @StorageProp('pendingRouteReplan')
  @Watch('onPendingRouteReplanChanged')
  pendingRouteReplan: string = ''
  private lastConsumedReplan: string = ''

  /**
   * 「从收藏页直接用已存路线导航」的跨页槽位。
   * 与重算的区别：**不再请求 navi**，直接把收藏时存下的折线装进 routeItems 开跑。
   */
  @StorageProp('pendingRouteNav')
  @Watch('onPendingRouteNavChanged')
  pendingRouteNav: string = ''
  private lastConsumedNav: string = ''

  @StorageProp(REMOTE_CONFIG_VERSION_KEY)
  @Watch('onRemoteConfigChanged')
  remoteConfigVersion: number = 0

  /** 当前这条路线是否已收藏（面板按钮文案用） */
  @State routeFavorited: boolean = false

  // 标记点编辑面板（管理员）

  // 应用内路线规划（Map Kit navi 驾车规划 + 途经拍摄点比对）
  @State routePanelVisible: boolean = false
  @State routeLoading: boolean = false
  /**
   * 规划阶段文案（"正在请求路线规划…"等）。
   *
   * 【为什么要有它】面板原来用 LoadingProgress 转圈表示等待，但转圈是主线程
   * 驱动的属性动画，规划期间主线程被同步计算占满时它必然停住，看着像卡死。
   * 改成阶段文案后，每次只在阶段切换时写一次状态，用户看到的是"一步一步推进"，
   * 中间哪怕有几百毫秒的计算块也不影响观感。
   */
  @State planStageText: string = ''
  /**
   * 「等待用户点开始规划」状态：点开路线面板但不立刻算路，
   * 由面板底部「开始规划」按钮触发 planRouteForSelected。
   * true 时面板显示主按钮，loading/routes/message 分支全部让位。
   */
  @State routeAwaitingConfirm: boolean = false
  /**
   * 路线已过期：途经点/避让点改了但还没重算（详见 RoutePanelState.routeStale）。
   * true 时底部按钮换成「重新规划」，导航入口让位——过期路线上导航等于走错路。
   */
  @State routeStale: boolean = false
  @State routeItems: Array<RoutePlanItem> = []
  @State routeSelectedIndex: number = 0
  @State routeCameras: Array<MatchedCamera> = []
  @State routeOriginLabel: string = ''
  @State routeDestinationName: string = ''
  @State routeMessage: string = ''
  // 起终点就地编辑：''=不在编辑，'origin' / 'destination'=正在改哪一端
  @State editingEnd: string = ''
  @State editingText: string = ''
  @State editSuggestions: Array<string> = []
  /**
   * 用户手动指定的起点（改过起点才非 null）。
   * 不为 null 时重规划不再调定位——否则每次改终点都会把起点拽回当前位置，
   * 用户刚设好的起点看着像是"改了没生效"。
   */
  routeOriginOverride: mapCommon.LatLng | null = null
  /**
   * 下一次规划完成后要把相机移到起点（用户刚改了起点时置位）。
   * 不能直接在改起点那一刻移相机：规划末尾 applyRouteSelection(fit=true) 会把视野
   * fit 到整条路线，先移的相机会被覆盖。所以置位等规划收尾时消费。
   */
  originFocusPending: boolean = false
  /**
   * 用户长按地图手动添加的途经点（底图坐标系，按添加顺序经过，上限 5 个）。
   * @State 供面板列表实时刷新；与 routeOriginOverride 同寿命：
   * 整条线重开（keepOrigin=false）时被清空，改终点/切模式重算时保留。
   * 非空时作为"固定途经点"参与自动规避：每次绕行重规划都带上，见 planRouteForSelected。
   */
  @State routeViaWaypoints: Array<mapCommon.LatLng> = []
  /**
   * 用户长按地图设置的避让点（底图坐标系，上限见 AVOID_POINT_LIMIT）。
   * 语义：路线不要从这里经过——规划时并入比对池副本与在拍点位同判据参与规避，
   * 不占 navi 途经点名额（见 planRouteForSelected 的 poolWithAvoid）。
   * @State 供面板列表实时刷新；与 routeViaWaypoints 同寿命：
   * 整条线重开（keepOrigin=false）时被清空，改终点/切模式重算时保留。
   */
  @State routeAvoidPoints: Array<mapCommon.LatLng> = []
  /**
   * 本轮规划结果横幅（成功/部分失败）。直接显示在路线面板里，不靠 2.6 秒就消失的轻提示：
   * 规避重规划要跑好几秒，提示往往在用户低头看面板前就没了，导致"成功了却以为失败"。
   */
  @State routeResultText: string = ''
  @State routeResultOk: boolean = false
  /** 复杂路线先出基础方案后，是否展示“尝试自动绕行”手动入口 */
  @State routeManualDetourAvailable: boolean = false
  /** 局部路网搜索说明（中性说明，非警告；区分"搜索截断"与"路网局部"） */
  @State routeSearchNote: string = ''
  /** 本次规划的终点（开始导航时用它拉起花瓣地图） */
  routeTarget: MapMarkerData | null = null
  /** 手改终点生成的虚拟标记序号：id 必须每次唯一，同名地点连改两次不能撞。
   *  供 MapEndpointActions 通过 host 接口读写，不能声明为 private */
  endpointSeq: number = 0
  /** 摄像头数据集对齐到底图坐标系后的比对池（一次规划内复用，切换方案不重算） */
  routeCameraPool: Array<CameraCandidate> = []
  /** 规避失败时仍无法避开的在拍点位簇（地图红圈标出失败位置；空 = 无失败标记） */
  routeFailedClusters: Array<AvoidFailedCluster> = []
  /**
   * 路线规划代际号：每次发起新规划、关闭路线模式、停止导航、页面销毁时递增。
   * planRouteForSelected 全程捕获局部序号，每个 await 之后、每次状态写回之前
   * 都必须校验——否则旧规划（定位/坐标转换/navi 规划/规避重规划可达数秒）
   * 的迟到回调会覆盖新规划的路线/面板/红圈，或在面板已关闭后复活旧结果。
   */
  routePlanSeq: number = 0

  // 应用内导航（沿已规划路线跟踪进度，不做 turn-by-turn 引导）
  @State navActive: boolean = false
  @State navArrived: boolean = false
  @State navRemainM: number = 0
  @State navRemainS: number = 0
  @State navTraveledM: number = 0
  @State navTotalM: number = 0
  @State navOffRoute: boolean = false
  @State navLocating: boolean = false
  @State navWarn: string = ''
  @State navNextCamera: MatchedCamera | null = null
  /**
   * 本轮导航的"路线上点位"表（弧长已算定，按弧长升序）。
   * 只在导航开始时建一次，tick 里只读——不是 @State，改动它不需要触发重渲染。
   */
  navRouteCameras: Array<NavRouteCamera> = []
  /** 上次成功投影的已行驶弧长（米）：作为防回退基准，也是描线重画的比较基准 */
  navAnchorM: number = 0
  /** 上次刷新导航描线的已行驶弧长（米）：变化不到阈值就不重画 */
  navDrawnM: number = -1
  /** 是否已提示过偏航（只在首次偏航时提示一次，避免每轮都弹） */
  navOffRouteNotified: boolean = false
  /** 到达提示只弹一次 */
  navArrivedNotified: boolean = false
  navTimer: number = -1
  /** 导航被手动停止的标志：阻止进行中的异步跟踪继续改状态 */
  navStopFlag: boolean = false
  /** 导航会话代际：停止、重启、关闭路线和销毁均递增 */
  navSessionSeq: number = 0
  /** tick 防重入锁：单次定位最长 8 秒 > 2 秒 tick 周期，重叠时必须跳过新 tick */
  navTickBusy: boolean = false
  navTickOwner: number = 0
  /** 底图首帧后的点位与路况恢复任务 */
  mapContentTimer: number = -1

  // 轻提示
  @State toastVisible: boolean = false
  @State toastMessage: string = ''
  @State toastIsError: boolean = false
  private toastTimer: number = -1

  /**
   * 启动提示卡：点位数据更新 + 首次使用提示合并成一张。
   * 更新内容由 Index 检查完写进 AppStorage，这里读出来渲染；
   * 首用提示是否出现由 OnboardingTipService 的标记决定，见 maybeShowStartupNotice。
   */
  @State startupNoticeVisible: boolean = false
  /** 新增/移除点位数（0 表示本次没有更新，卡片不渲染更新区块） */
  @State noticeAddedCount: number = 0
  @State noticeRemovedCount: number = 0
  /** 新增点位路名，卡片里最多列 5 条 */
  @State noticeAddedNames: string[] = []
  /** 是否展示首用提示区块 */
  @State noticeShowOnboarding: boolean = true
  /** 正在等更新检查结果，避免重复起轮询 */
  private noticePolling: boolean = false

  /**
   * 顶部条状公告（贴在搜索栏下方、限行上方）。
   *
   * 【与底部启动卡的分工】底部 StartupNoticeCard 只放"点位更新名单 + 首用提示"，
   * 云端运营公告一律走这条常驻条——它要一直挂着直到用户主动关，而底部卡是
   * 看一次就散的，两者的生命周期不同，不能塞在一张卡里。
   *
   * 【为什么是数组】运营可能同时挂着好几条（活动预告 + 系统维护 + 新功能）。
   * 条子只有一条高，所以多条走轮播：一次显示一条，5 秒自动切下一条，
   * 右侧页码点可以直接点到某条。
   */
  @State noticeBarItems: Array<RemoteNoticeConfig> = []
  @State noticeBarIndex: number = 0
  /** 详情弹窗当前展开的公告，null 表示没开 */
  @State noticeBarDetail: RemoteNoticeConfig | null = null
  /** 轮播定时器 id；-1 表示没在跑 */
  private noticeBarTimer: number = -1
  /** 关闭按钮刚点过，吞掉随后冒泡上来的"开详情"。见 NoticeBar 注释 */
  private noticeBarCloseGuard: boolean = false

  // 今日尾号限行（数据来自交委开放接口，见 TrafficRuleService）
  @State trafficRuleState: TrafficRuleState = TrafficRuleState.LOADING
  @State trafficRuleNumbers: string = ''
  @State trafficRuleWeek: string = ''

  // 标记点数据源：当前为空实现，不产生任何点位
  markerProvider: MapMarkerProvider = mergedCameraProvider

  /** 地图内核逻辑。不参与 UI 观察，只负责操作 controller。 */
  engine: MapEngine = new MapEngine()
  commandSeq: number = 0

  /**
   * 地图初始化参数。
   *
   * 【引用必须恒定】private 成员，不在 build() 里重建，
   * 保证 MapComponent 每次渲染看到的是同一个对象，不会被判定为"参数变了"而重建。
   * zoomControlsEnabled 关掉 SDK 自带的缩放按钮——右下角那对白色 +/− 与本页
   * 自定义按钮重复且样式突兀，缩放统一由自定义按钮和手势承担。
   *
   * 【底图与花瓣地图保持一致】
   * - dayNightMode 设为 AUTO，跟随系统深浅色（EntryAbility 已设
   *   COLOR_MODE_NOT_SET 跟随系统，花瓣地图同为跟随系统）；
   * - 平移 / 捏合缩放 / 倾斜保持默认开启；**旋转显式关闭**，理由见
   *   rotateGesturesEnabled 处的注释（与指北针配套）。
   *
   * 【maxZoom 为什么收到 18（不是 SDK 默认的 20）】实测底图瓦片只到 18 级：
   * 逐级放大量化画面细节量（非背景像素占比）z18=0.136 / z19=0.070 / z20=0.042，
   * 并且停在 z20 等 25 秒也不恢复（不是加载慢）。也就是 19、20 级是**把 18 级的
   * 瓦片放大**：地物全糊成大片色带、只剩注记，看起来就是用户报的"花屏"。
   * 这与点位图层无关（那一刻视口内 0 个点位），也不受 cameraIdle 重建影响。
   * 收到 18 后最大视野约 200m 宽，看清路口和建筑轮廓足够。
   * 如果哪天花瓣地图放出更细的瓦片，把这里改回 20 即可（只改这一个数）。
   */
  private mapOptions: mapCommon.MapOptions = {
    position: {
      target: BEIJING_CENTER,
      zoom: BEIJING_ZOOM
    },
    minZoom: 2,
    maxZoom: 18,
    zoomControlsEnabled: false,
    // 【关掉 SDK 自带的指北针】它默认开启，落在右上角——正是本页自定义 +/−/图层
    // 那一列的位置。实测首次启动时它会自己冒出来（地图明明还是北向上），点一下
    // 回到北向又消失，用户看到的就是"凭空多出一个小图标"。
    // 本页不需要它：地图固定北向上，方位不靠罗盘表达。
    compassControlsEnabled: false,
    // 【旋转与指北针是一对】指北针是唯一"转歪了转回来"的入口，关掉它就必须同时
    // 关掉旋转手势，否则两指一转地图就歪着回不来了。
    // 要恢复旋转：把这行和 compassControlsEnabled 一起改回 true，或者自己加一个
    // 回北向的按钮（setCompassControlsEnabled / animateCamera 到 bearing 0）。
    rotateGesturesEnabled: false,
    scaleControlsEnabled: true,
    dayNightMode: mapCommon.DayNightMode.AUTO
  }

  /**
   * MapComponent 创建回调。
   *
   * 【必须是成员变量】内联箭头函数会被 ArkUI 包装，双参 AsyncCallback 可能丢参。
   */
  private onMapCallback: AsyncCallback<map.MapComponentController> =
    (err: BusinessError, ctrl: map.MapComponentController): void => {
      logi('mapCallback fired')
      this.bindEngineCallbacks()
      /*
       * 【不要用 err.code 做判据】
       * 真机实测：mapCallback 回调进来的 err 对象读 .code 会抛异常，
       * 而这个回调是从原生层进来的，异常会被原生包装层静默吞掉 —— 表现为
       * "这一行之后的所有逻辑凭空消失，日志里什么都没有"，极易误判成"事件没来"。
       * 判据只用 ctrl：控制器拿到了就说明控件创建成功，拿不到才是失败。
       * 错误码只在失败分支里尽力而为地读一次，读不到就不显示，不影响主流程。
       */
      if (ctrl === undefined) {
        this.engine.markControlFailed('地图控件创建失败' + safeErrCode(err))
        return
      }
      try {
        this.engine.attach(ctrl)
        logi('attach returned')
      } catch (e) {
        const be = e as BusinessError
        loge('attach threw: ' + sv(be.code) + ' ' + sv(be.message))
        this.engine.markControlFailed('地图事件绑定失败（' + sv(be.message) + '）')
      }
    }

  private bindEngineCallbacks(): void {
    bindEngineCallbacks(this)
  }

  /**
   * 选中一个点位并弹出信息卡。
   * 路线规划面板打开时先收起路线模式（清折线），避免两个底部面板叠加。
   *
   * @param compact 精简内容（搜索结果、底图要素这类临时展示）
   * @param placeOnly 底图要素模式：去掉核实徽标与路线/导航按钮，只留名称与坐标
   * @param keepRouteMode 路线模式长按选点卡专用：保住路线模式不被这里关掉。
   *   选点卡弹出的目的是"给当前这条线补一个角色"，closeRouteMode 会把
   *   起终点/途经点/避让点全部清空，恰恰毁掉用户正在配的东西。
   */
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly: boolean = false,
    keepRouteMode: boolean = false): void {
    if (this.routePanelVisible && !keepRouteMode) {
      this.closeRouteMode()
    }
    // 信息卡弹出 = 用户的注意力已转移到点位：搜索框与历史面板没必要再占屏。
    // 这里收一次是兜底——submitSearch/searchPlaceFallback 已分别收过一次，
    // 但用户也可能"点开搜索框后又点了地图上的点位"（比如搜索结果高亮了一个
    // 摄像头，用户直接点它），那种路径不走 searchPlaceFallback，得在这里统一收。
    // collapseSearch 是幂等的，重复调用无副作用。
    this.collapseSearch()
    dismissSelectedMarkerState(this)
    this.selectedMarkerCompact = compact
    this.selectedMarkerPlaceOnly = placeOnly
    this.selectedMarker = data
    // 摄像头点位：异步加载实景缩略图（解码要点时间，不阻塞卡片弹出）
    if (data.kind === MarkerKind.CAMERA) {
      this.loadCameraShot(data.pointKey !== undefined ? data.pointKey : '', data.id)
      // 顺便预取评论条数：卡片入口要显示「评论 3」，点开时也不用再等一次请求
      this.prefetchComments(data)
    }
    if (!placeOnly) {
      // 非底图要素的卡片不显示地址/距离行，清掉上一个 POI 带出来的附加信息避免串味
      this.resetPlaceInfo()
    }
  }

  /**
   * 用地点详情把底图 POI 卡标题升级成正式名称（实现见 MapPlaceActions）。
   * MarkerInfoCard 的 data 是 @Prop 深拷贝，只改属性不会同步，必须换对象。
   */
  upgradePoiTitle(markerId: string, poiId: string, shortName: string): void {
    upgradePoiTitleAction(this, markerId, poiId, shortName)
  }

  /**
   * 清空底图要素的附加信息。换选一个新 POI 前必须调用，
   * 否则上一个地点的地址/距离会挂到新卡片上（state 不会自动归零）。
   */
  resetPlaceInfo(): void {
    resetPlaceInfoAction(this)
  }

  /**
   * 补齐底图要素卡片的附加信息：距离（本地算，同步）、收藏态（本地读，同步）、
   * 地址段（网络反查，异步）。三者写入都带 markerId 校验——
   * 快速连点两个 POI 时前一个的异步结果可能后到，直接写会串到后一个卡片上。
   */
  fillPlaceInfo(markerId: string, point: GeoPoint, title: string): void {
    fillPlaceInfoAction(this, markerId, point, title)
  }

  /** 收藏 / 取消收藏当前底图要素 */
  private async togglePlaceFavorite(): Promise<void> {
    await togglePlaceFavoriteAction(this)
  }

  // --- 摄像头实景图（实现见 MapShotActions） ---

  private loadCameraShot(pointKey: string, markerId: string): void {
    loadCameraShot(this, pointKey, markerId)
  }

  private openShotViewer(): void {
    openShotViewer(this)
  }

  private closeShotViewer(): void {
    closeShotViewer(this)
  }

  // --- 点位评论 ---

  /**
   * 当前登录账号。未登录返回空串。
   *
   * 带上它才能看到自己那条"审核中"的评论（服务端只对作者本人返回 pending）。
   * 未登录时服务端按匿名读者处理，只返回已公开的。
   */
  private commentUid(): string {
    return huaweiAccountService.isLoggedIn() ? huaweiAccountService.getUnionId() : ''
  }

  /**
   * 卡片弹出时预取评论，用于入口上的「评论 3」。
   *
   * 【缓存 2 分钟】用户会来回点同一个点位好几次，每次都请求既慢又浪费。
   * 缓存只按点位键存一份（人一次只看一个点位），过期即失效。
   */
  private prefetchComments(marker: MapMarkerData): void {
    if (!remoteConfigService.isCommentEnabled()) {
      this.commentKey = ''
      this.commentCacheTs = 0
      this.comments = []
      this.commentCount = 0
      return
    }
    const commentCfg = remoteConfigService.get().comment
    const key: string = marker.pointKey !== undefined ? marker.pointKey : ''
    if (key === '') {
      // 没有稳定键就不可能有评论，清空避免把上一个点位的条数带过来
      this.commentKey = ''
      this.commentCacheTs = 0
      this.comments = []
      this.commentCount = 0
      return
    }
    if (this.commentKey === key && this.commentCacheTs > 0
      && Date.now() - this.commentCacheTs < commentCfg.cacheTtlMs) {
      return
    }
    this.commentKey = key
    this.commentCacheTs = 0
    this.comments = []
    this.commentCount = 0
    commentService.list(key, 0, this.commentUid())
      .then((res: CommentListResult): void => {
        if (this.pageDisposed || this.commentKey !== key || this.selectedMarker === null) {
          return
        }
        if (!res.ok) {
          // 拉不到就当作没有：入口显示「评论」，点开时再重试
          return
        }
        this.comments = res.items
        this.commentCount = res.total
        this.commentHasMore = res.items.length >= commentCfg.pageSize
        this.commentCacheTs = Date.now()
      })
      .catch((err: Object): void => {
        loge('prefetch comments failed: ' + sv(err))
      })
  }

  /** 卡片「评论」入口 */
  private openComments(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null) {
      return
    }
    const key: string = marker.pointKey !== undefined ? marker.pointKey : ''
    if (key === '') {
      return
    }
    this.commentKey = key
    this.commentText = ''
    this.commentError = ''
    this.commentSheetVisible = true
    this.refreshComments()
  }

  /** 拉一次列表。半模态打开时调用，保证看到的是最新内容 */
  private refreshComments(): void {
    const key: string = this.commentKey
    if (key === '') {
      return
    }
    if (this.comments.length === 0) {
      this.commentLoading = true
    }
    commentService.list(key, 0, this.commentUid())
      .then((res: CommentListResult): void => {
        this.commentLoading = false
        if (this.commentKey !== key) {
          return
        }
        if (!res.ok) {
          this.commentError = res.error
          return
        }
        this.comments = res.items
        this.commentCount = res.total
        this.commentHasMore = res.items.length >= remoteConfigService.get().comment.pageSize
        this.commentCacheTs = Date.now()
      })
      .catch((err: Object): void => {
        this.commentLoading = false
        this.commentError = '加载失败'
        loge('refresh comments failed: ' + sv(err))
      })
  }

  /**
   * 加载更早的评论（列表滑到底触发）。
   *
   * 【用 id 游标而不是页码】评论是持续新增的，用 offset 翻页时新评论插进来
   * 会让第二页重复或漏掉条目。id 游标（before=当前最后一条的 id）不会。
   */
  private loadMoreComments(): void {
    const key: string = this.commentKey
    if (key === '' || this.commentLoadingMore || !this.commentHasMore || this.comments.length === 0) {
      return
    }
    const lastId: number = this.comments[this.comments.length - 1].id
    if (lastId <= 0) {
      return
    }
    this.commentLoadingMore = true
    commentService.list(key, lastId, this.commentUid())
      .then((res: CommentListResult): void => {
        this.commentLoadingMore = false
        if (this.commentKey !== key) {
          return
        }
        if (!res.ok) {
          // 翻页失败不弹错：用户已经看到第一页了，静默停在这里
          this.commentHasMore = false
          return
        }
        // 追加去重：服务端两次查询之间若有新评论插入，边界可能重复一条
        const seen: Set<number> = new Set<number>()
        for (let i = 0; i < this.comments.length; i++) {
          seen.add(this.comments[i].id)
        }
        const merged: CommentItem[] = this.comments.slice()
        for (let i = 0; i < res.items.length; i++) {
          if (!seen.has(res.items[i].id)) {
            merged.push(res.items[i])
          }
        }
        this.comments = merged
        this.commentHasMore = res.items.length >= remoteConfigService.get().comment.pageSize
      })
      .catch((err: Object): void => {
        this.commentLoadingMore = false
        this.commentHasMore = false
        loge('load more comments failed: ' + sv(err))
      })
  }

  /**
   * 发送评论。
   *
   * 【为什么先判登录再判内容】没登录的人写了 200 字才发现要登录，是最差的体验。
   * 但也不好在输入框上挂"登录后才能写"的禁用态——用户会直接放弃。
   * 这里选择：让他写，点发送时明确告诉他缺什么。
   */
  private submitComment(): void {
    const key: string = this.commentKey
    if (key === '' || this.commentSending) {
      return
    }
    const text: string = this.commentText.trim()
    if (text === '') {
      this.commentError = '写点什么再发'
      return
    }
    const maxLen: number = remoteConfigService.get().comment.maxLen
    if (text.length > maxLen) {
      this.commentError = '最多 ' + maxLen + ' 字'
      return
    }
    if (!requireLoginForComment(false)) {
      this.commentError = LOGIN_TIP_COMMENT
      this.showToast(LOGIN_TIP_COMMENT, true)
      return
    }
    const unionId: string = huaweiAccountService.getUnionId()
    if (unionId === '') {
      this.commentError = LOGIN_TIP_COMMENT
      return
    }
    this.commentSending = true
    this.commentError = ''
    commentService.post(key, text, unionId)
      .then((res: CommentPostResult): void => {
        this.commentSending = false
        if (!res.ok) {
          this.commentError = res.error
          return
        }
        // 直接把新评论插到列表头（状态是 pending，带"审核中"标记）。
        // 【不要 +1 条数】卡片上的「评论 3」是给别人看的公开条数，
        // 自己那条还没过审，算进去会让人以为已经有三个人说过话。
        if (res.item !== null && this.commentKey === key) {
          const item: CommentItem = res.item
          this.comments = [item].concat(this.comments)
        }
        this.commentText = ''
        this.commentError = ''
        this.commentCacheTs = 0
        this.showToast('已提交，审核通过后展示', false)
      })
      .catch((err: Object): void => {
        this.commentSending = false
        this.commentError = '发布失败，请稍后再试'
        loge('submit comment failed: ' + sv(err))
      })
  }

  /** 举报一条评论。同一条本次会话只报一次，避免连点把它直接刷到隐藏 */
  private reportComment(item: CommentItem): void {
    if (this.reportedCommentIds.has(item.id)) {
      this.showToast('已举报过了', false)
      return
    }
    this.reportedCommentIds.add(item.id)
    commentService.report(item.id)
      .then((ok: boolean): void => {
        this.showToast(ok ? '已举报，我们会尽快核实' : '举报失败，请稍后再试', !ok)
      })
      .catch((err: Object): void => {
        this.showToast('举报失败，请稍后再试', true)
        loge('report comment failed: ' + sv(err))
      })
  }

  /**
   * 从点位卡发起反馈：把当前点位作为上下文带进反馈页。
   *
   * 带上下文是关键——用户在点位卡上发现问题，让他去设置里填表单
   * 还要手抄路名坐标，等于劝退。这里直接把人送到已填好点位的页面。
   */
  private onCardFeedback(): void {
    const target: MapMarkerData | null = this.selectedMarker
    if (target === null) {
      return
    }
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/FeedbackPage',
      params: {
        name: target.title,
        pointId: target.id,
        lng: target.position.longitude,
        lat: target.position.latitude,
        note: target.subtitle
      }
    }).catch((err: BusinessError) => {
      loge('open feedback failed: ' + sv(err))
    })
  }

  /**
   * 收藏时用的标题。与卡片标题同一套规则：
   * 纯 ASCII 字母数字下划线说明 poi.name 是 SDK 内部代号（如 TrafficIncidentPoi），
   * 存进收藏列表毫无意义，改用「地图地点」。
   */
  private placeDisplayTitle(marker: MapMarkerData): string {
    return placeDisplayTitleAction(marker)
  }

  aboutToAppear(): void {
    this.pageDisposed = false
    this.bindEngineCallbacks()
    // 引擎的隐私门禁与本页保持同一初值：已同意过的用户不能因为这一层没同步
    // 而丢了蓝点（引擎字段默认 false，只认显式写入）。
    this.engine.setPrivacyAgreed(this.privacyAgreed)
    const appContext: common.Context = this.getUIContext().getHostContext() as common.Context
    prepareMapLifecycle(this, appContext)
    this.loadTrafficRule()
    // 顶部公告条要立刻就绪。@Watch 不在 @StorageProp 初始同步时触发：
    // 重启后如果远程配置已经刷新完（version 已经是最终值），onRemoteConfigChanged
    // 不会被叫醒，公告条就一直是空的——所以这里主动拉一次当前状态。
    this.refreshNoticeBar()
    this.maybeShowStartupNotice()
  }

  /**
   * 应用每日更新下来的点位数据。
   *
   * 三步缺一不可：
   *   1. cameraJsonService.reload() 重新解析沙箱文件（内存里还是旧点位）；
   *   2. mergedCameraProvider.invalidate() 作废合并缓存
   *      —— 上图读的就是这份缓存，不作废则图标仍是旧数据；
   *   3. engine.refreshMarkers() 重建聚合图层。
   *
   * 【选中卡片不做特殊处理】刷新后 selectedMarker 指向旧对象，但 id 未变，
   * 卡片仍可正常显示与操作；点位若已下架，用户下次点击自然换成新的。
   * 为这个边界再搭一套"刷新后重查选中项"的逻辑，收益不抵复杂度。
   *
   * 【失败不打扰用户】reload 失败说明沙箱文件读不出来，此时保留内存里
   * 已加载的旧点位继续用，比清空地图好得多。
   */
  private async onCameraDataChanged(): Promise<void> {
    const version: number = this.cameraDataVersion
    if (version <= 0 || version === this.appliedDataVersion) {
      return
    }
    this.appliedDataVersion = version
    const ok: boolean = await cameraJsonService.reload()
    if (!ok) {
      loge('reload camera data failed, keep current points')
      return
    }
    mergedCameraProvider.invalidate()
    try {
      await this.engine.refreshMarkers()
    } catch (err) {
      const e = err as BusinessError
      loge('refreshMarkers after data update failed: ' + sv(e.message))
    }
  }

  /**
   * 拉今日尾号限行规则。
   *
   * 【每次进页都拉，不做缓存】接口响应头是 no-cache，规则按自然日变
   * （过了零点就该换成当天的尾号），缓存反而会展示昨天的规则。
   * 请求耗时与地图加载并行，不阻塞任何 UI。
   */
  private loadTrafficRule(): void {
    trafficRuleService.fetchToday()
      .then((data: TrafficRuleData): void => {
        this.trafficRuleNumbers = data.numbers
        this.trafficRuleWeek = data.week
        this.trafficRuleState = data.state
      })
      .catch((err: Object): void => {
        loge('traffic rule load threw: ' + sv(err))
        this.trafficRuleState = TrafficRuleState.FAILED
      })
  }

  /**
   * 消费「从收藏页跳回」指令：定位到收藏点 + 弹出信息卡。
   *
   * 【@Watch 而不是 aboutToAppear】Tabs 保活后切 Tab 不会触发 aboutToAppear，
   * 只有 @StorageProp 的 @Watch 回调能在数据变化瞬间被叫醒。
   *
   * 【引擎未 READY 时延迟消费】@Watch 触发时机不保证地图已就绪，
   * 此时调 showSearchHighlight/moveCameraTo 都会被静默 drop。
   * 加一道 isReady 检查 + 200ms 重试一次，足够覆盖常见时序。
   *
   * 【消费完立即清空】避免下次切回地图又跳一次（用户已经看过了）。
   */
  private onPendingFocusFavoriteChanged(): void {
    const raw: string = this.pendingFocusFavorite
    if (raw === '') {
      // 槽位清空 = 本次指令已结束，消费标记一并复位。
      // 否则"连着两次点同一个收藏"时，第二次写进来的 JSON 与上次逐字相同，
      // 会被标记判成"已消费"而静默丢弃——用户点第二下毫无反应。
      this.lastConsumedFavorite = ''
      return
    }
    if (raw === this.lastConsumedFavorite) {
      return
    }
    this.lastConsumedFavorite = raw
    // 立即清空槽位，避免重复消费
    AppStorage.setOrCreate('pendingFocusFavorite', '')
    try {
      const item: FavoriteItem = JSON.parse(raw) as FavoriteItem
      if (item.position === undefined) {
        return
      }
      this.consumeFavoriteInternal(item)
    } catch (err) {
      logw('consumePendingFocusFavorite parse failed: ' + sv(err))
    }
  }

  /** 真正的消费逻辑：等地图就绪后定位 + 弹卡 + 分发动作 */
  private consumeFavoriteInternal(item: FavoriteItem, retried: boolean = false): void {
    if (!this.engine.isReady()) {
      if (retried) {
        logw('map still not ready after retry, drop favorite focus: ' + item.title)
        return
      }
      // 地图还没 READY：延迟 200ms 重试一次（回调早退：页面可能已销毁，
      // engine 已 dispose，直接 drop，避免触达已释放资源）
      setTimeout(() => {
        if (this.pageDisposed) {
          return
        }
        this.consumeFavoriteInternal(item, true)
      }, 200)
      return
    }
    if (item.position === undefined) {
      return
    }
    // 构造一个最小 MapMarkerData：只够弹信息卡和画高亮即可
    const marker: MapMarkerData = {
      id: item.id,
      title: item.title,
      subtitle: item.subtitle,
      position: item.position,
      kind: item.type === FavoriteType.CAMERA ? MarkerKind.CAMERA : MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.VERIFIED,
      description: item.subtitle,
      sourceLabel: '我的收藏',
      updatedAt: item.createdAt
    }
    this.selectMarker(marker, false)
    // 视野对准收藏点（14 级与搜索命中一致，足够看清周边环境）
    this.engine.showSearchHighlight(item.position)
      .catch((err: Object): void => {
        logw('favorite focus highlight failed: ' + sv(err))
      })
    this.engine.moveCameraTo(item.position, 14)
      .catch((err: Object): void => {
        logw('favorite focus moveCameraTo failed: ' + sv(err))
      })

    // 消费动作标记：决定只定位还是顺路触发规划/导航
    const action: string = AppStorage.get<string>('pendingFocusAction') ?? 'locate'
    AppStorage.setOrCreate('pendingFocusAction', 'locate')
    // 登录门槛：跳转动作已经把人送过来了，这里只做拦截 + 提示，不再二次跳页。
    // 文案按动作分开——收藏页点的是「导航」却被告知"路线规划需登录"，会以为点错了按钮。
    if (action === 'plan_route' && !requireLoginForRoute(false)) {
      this.showToast(LOGIN_TIP_ROUTE, true)
      return
    }
    if (action === 'start_nav' && !requireLoginForNavi(false)) {
      this.showToast(LOGIN_TIP_NAVI, true)
      return
    }
    if (action === 'plan_route') {
      // 打开路线面板（不立刻算），等用户点"开始规划"。
      //
      // 【动作分支不要走 selectMarker】selectMarker 会弹信息卡，而
      // prepareRoutePlanningState 又会把 selectedMarker 清成 null——同一帧内
      // "信息卡先开再关 + 路线面板再开"会让 ArkUI 状态合并产生丢帧，
      // 实测点「路线」后面板根本没显示。
      // 这里改为：跳过信息卡（已在前面的公共流程里弹过了），
      // 仅关闭它再开路线面板，状态变化清晰可预期。
      const markerCopy: MapMarkerData = marker
      setTimeout(() => {
        dismissSelectedMarkerState(this)
        this.stopNav(false)
        prepareRoutePlanningState(this, markerCopy, false)
        this.refreshCurrentOriginLabel()
      }, 0)
    } else if (action === 'start_nav') {
      // 立即规划 + 准备导航：与"开始规划"按钮同路径，
      // 算路完成后用户再从路线面板点"开始导航"
      const markerCopy: MapMarkerData = marker
      setTimeout(() => {
        dismissSelectedMarkerState(this)
        this.planRouteForSelected(markerCopy, false)
          .catch((err: Object): void => {
            loge('favorite start nav plan failed: ' + sv(err))
          })
      }, 0)
    }
  }

  aboutToDisappear(): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
      this.toastTimer = -1
    }
    // 公告轮播定时器跟着停：页面销毁后回调还跑会碰已销毁的状态
    this.stopNoticeBarTimer()
    // 页面销毁：进行中的规划/导航回调一律作废，不得再碰已销毁的状态
    this.routePlanSeq += 1
    this.pageDisposed = true
    dismissSelectedMarkerState(this)
    this.stopNav(false)
    teardownMapLifecycle(this)
  }

  /**
   * 模式切换监听：用户可能在"我的"页把模式从常规改成安全再切回地图页。
   * @StorageProp 的变化在 build 阶段之前生效，这里统一在状态回调里比对，
   * 只有"当前有结果"且"模式确实变了"才重算——否则每次切 Tab 都会白跑一遍规避。
   */
  onDidBuild(): void {
    this.replanIfModeChanged()
  }

  /**
   * 模式变了且当前正处于路线模式 → 立即按新模式重算。
   * 重算期间置忙标志；期间用户又改了模式时不叠加请求，而是记下来在收尾后再跑一轮，
   * 保证最终展示的结果一定对应当前模式（否则会出现"选的安全模式、结果却是常规的"）。
   */
  private replanIfModeChanged(): void {
    if (this.lastPlanMode === '' || this.lastPlanMode === this.routePlanMode) {
      return
    }
    if (!this.routePanelVisible || this.routeTarget === null || this.routeLoading) {
      // 没有在展示的路线：只同步记录，等下次规划自然用新模式。
      // （手动途经点下同样要重算：自动规避照常运行，模式改变绕行净空/偏移档。）
      this.lastPlanMode = this.routePlanMode
      return
    }
    if (this.modeReplanBusy) {
      // 正在重算：不并发发起，交给收尾逻辑判断是否还需再来一轮
      return
    }
    this.runReplan()
  }

  /** 按当前模式执行一次重算；结束后若模式又变过，则自动续跑一轮 */
  private runReplan(): void {
    const target: MapMarkerData | null = this.routeTarget
    if (target === null) {
      this.lastPlanMode = this.routePlanMode
      return
    }
    if (!this.ensureRouteLogin()) {
      this.lastPlanMode = this.routePlanMode
      return
    }
    const spec: RouteModeSpec = routeModeSpec(this.routePlanMode)
    this.modeReplanBusy = true
    this.lastPlanMode = spec.value
    this.showToast('已切换为' + spec.label + '，正在按新模式重新规划', false)
    // keepOrigin=true：切模式只是换阈值，起点不能因为一次重新定位就悄悄变回当前位置
    this.planRouteForSelected(target, true)
      .catch((err: Object): void => {
        loge('replan by mode failed: ' + sv(err))
      })
      .finally((): void => {
        this.modeReplanBusy = false
        // 规划途中用户又切了模式：再跑一轮，直到结果对应当前模式
        if (this.lastPlanMode !== this.routePlanMode && this.routePanelVisible
          && this.routeTarget !== null) {
          this.runReplan()
        }
      })
  }

  showToast(message: string, isError: boolean): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
    }
    this.toastMessage = message
    this.toastIsError = isError
    this.toastVisible = true
    this.toastTimer = setTimeout(() => {
      this.toastVisible = false
      this.toastTimer = -1
    }, 2600)
  }

  /**
   * 首次使用提示：地图就绪后问一次要不要弹。
   *
   * 【为什么挂在就绪回调而不是 aboutToAppear】就绪之前屏幕上是加载态，
   * 这时候压一张卡片，用户第一眼看到的是"提示盖着白屏"。地图出来之后再打招呼，
   * 卡片浮在底图上才有"这是在讲地图怎么用"的语境。
   *
   * 【一显示就记"已打过招呼"，不等用户点「知道了」】实测过只认 dismiss 的版本：
   * 卡片不遮地图、不吃手势，用户完全可以当没看见直接开始用，于是每次启动
   * 都再弹一遍——比不提示更烦人。提示的目的是"说过一次"，不是"被确认过"。
   * 落盘失败也只是下次再弹一次，不影响主流程。
   */
  maybeShowStartupNotice(): void {
    if (this.startupNoticeVisible || this.noticePolling) {
      return
    }
    if (!this.privacyAgreed) {
      return
    }
    this.pollStartupNotice(0)
  }

  /**
   * 组装启动提示卡。
   *
   * 【为什么要轮询等更新结果】点位更新要下载 1.6MB，通常比地图就绪晚 1~3 秒。
   * 不等的话会出现"先弹一张只有首用提示的卡，两秒后更新结果到了又弹一张"，
   * 比不提示更烦。这里最多等 5 秒（10 次 × 500ms），超时就按当前内容弹，
   * 宁可少说一句更新，也不让用户对着空屏等。
   */
  private pollStartupNotice(tries: number): void {
    const pendingRaw: boolean | undefined = AppStorage.get<boolean>(NOTICE_PENDING_KEY)
    const pending: boolean = pendingRaw === true
    const notice: CameraUpdateNotice | null = this.readUpdateNotice()
    const hasUpdate: boolean = notice !== null && notice.added > 0
    if (pending && !hasUpdate && tries < 10) {
      this.noticePolling = true
      setTimeout((): void => {
        this.pollStartupNotice(tries + 1)
      }, 500)
      return
    }
    this.noticePolling = false
    // 云端公告走顶部常驻条，不进底部卡——两者生命周期不同（常驻 vs 看完就散）
    this.refreshNoticeBar()
    if (!hasUpdate) {
      return
    }
    // 只有点位更新时才展示并消耗首用提示
    const onboarding: boolean = onboardingTipService.shouldShowViaTip()
    if (notice !== null) {
      this.noticeAddedCount = notice.added
      this.noticeRemovedCount = notice.removed
      this.noticeAddedNames = notice.names
    }
    this.noticeShowOnboarding = onboarding
    this.startupNoticeVisible = true
    if (onboarding) {
      // 一显示就记"已打过招呼"，不等用户点「知道了」：卡片不遮地图、不吃手势，
      // 用户完全可以当没看见直接开始用，只认 dismiss 的话每次启动都会再弹一遍。
      onboardingTipService.markViaTipShown().catch((err: Object): void => {
        loge('mark via tip shown failed: ' + sv(err))
      })
    }
  }

  /**
   * 顶部总预留高度：顶栏 +（有公告时）公告条与间距。
   *
   * 限行、缩放按钮、图层面板全按它对齐。没公告时退回 TOP_BAR_RESERVED，
   * 那 46vp 还给地图——顶部本来就挤，不能让没用到的公告条常驻占位。
   */
  private topReserved(): number {
    return TOP_BAR_RESERVED + (this.noticeBarItems.length > 0
      ? NOTICE_BAR_HEIGHT + NOTICE_BAR_GAP : 0)
  }

  /** 图层面板顶部偏移：缩放按钮列（3×40 + 2×8）再往下 10 */
  private layerPanelTop(): number {
    return this.topReserved() + ZOOM_BUTTON_EXTRA_TOP + 40 * 3 + 8 * 2 + 10
  }

  /**
   * 刷新顶部公告条。
   *
   * 【为什么每次配置刷新都要重算】公告的有效期是配置里写死的，到点要自动消失；
   * 同时用户关掉的、配置里删掉的也都要立刻从条子上走掉。
   * 所以不能只在启动时拉一次，配置一变就重算。
   */
  private refreshNoticeBar(): void {
    const items: Array<RemoteNoticeConfig> = remoteConfigService.getPendingNotices()
    this.noticeBarItems = items
    if (items.length === 0) {
      this.noticeBarIndex = 0
      this.stopNoticeBarTimer()
      return
    }
    if (this.noticeBarIndex >= items.length) {
      this.noticeBarIndex = 0
    }
    this.startNoticeBarTimer()
  }

  /** 多条公告时每 5 秒自动切下一条；单条不跑定时器 */
  private startNoticeBarTimer(): void {
    this.stopNoticeBarTimer()
    if (this.noticeBarItems.length <= 1) {
      return
    }
    this.noticeBarTimer = setInterval((): void => {
      if (this.noticeBarItems.length <= 1) {
        this.stopNoticeBarTimer()
        return
      }
      this.noticeBarIndex = (this.noticeBarIndex + 1) % this.noticeBarItems.length
    }, 5000)
  }

  private stopNoticeBarTimer(): void {
    if (this.noticeBarTimer !== -1) {
      clearInterval(this.noticeBarTimer)
      this.noticeBarTimer = -1
    }
  }

  /** 云端配置刷新后：关了限行就立刻隐藏；公告条跟着重算（有效期到期要消失） */
  private onRemoteConfigChanged(): void {
    if (!FixedConfig.TRAFFIC_RULE_ENABLED) {
      this.trafficRuleState = TrafficRuleState.FAILED
    }
    this.refreshNoticeBar()
  }

  /** 当前那条公告在条子上显示的文案：有标题用标题，否则退到正文 */
  private noticeBarText(): string {
    const items: Array<RemoteNoticeConfig> = this.noticeBarItems
    if (items.length === 0) {
      return ''
    }
    const idx: number = this.noticeBarIndex < items.length ? this.noticeBarIndex : 0
    const n: RemoteNoticeConfig = items[idx]
    return n.title !== '' ? n.title : n.content
  }

  private detailTitle(): string {
    return this.noticeBarDetail === null ? '' : this.noticeBarDetail.title
  }

  private detailContent(): string {
    return this.noticeBarDetail === null ? '' : this.noticeBarDetail.content
  }

  /**
   * 关闭当前那条公告。
   *
   * 【本地先移除】立刻从条子上拿掉，同时记进服务的内存列表：本次使用期间
   * 配置刷新也不会再冒出来；下次启动 App 列表清空，公告会重新显示。
   */
  private onNoticeBarClose(): void {
    const items: Array<RemoteNoticeConfig> = this.noticeBarItems
    if (items.length === 0) {
      return
    }
    const idx: number = this.noticeBarIndex < items.length ? this.noticeBarIndex : 0
    const current: RemoteNoticeConfig = items[idx]
    remoteConfigService.markNoticeDismissed(current.id).catch((err: Object): void => {
      loge('mark notice dismissed failed: ' + sv(err))
    })
    const next: Array<RemoteNoticeConfig> = []
    for (let i = 0; i < items.length; i++) {
      if (items[i].id !== current.id) {
        next.push(items[i])
      }
    }
    this.noticeBarItems = next
    if (this.noticeBarIndex >= next.length) {
      this.noticeBarIndex = 0
    }
    if (next.length === 0) {
      this.stopNoticeBarTimer()
    }
  }

  /** 点整条开详情。看详情时暂停轮播，免得正文看着看着就换了一条 */
  private onNoticeBarOpen(): void {
    const items: Array<RemoteNoticeConfig> = this.noticeBarItems
    if (items.length === 0) {
      return
    }
    const idx: number = this.noticeBarIndex < items.length ? this.noticeBarIndex : 0
    this.noticeBarDetail = items[idx]
    this.stopNoticeBarTimer()
  }

  private onNoticeDetailClose(): void {
    this.noticeBarDetail = null
    if (this.noticeBarItems.length > 1) {
      this.startNoticeBarTimer()
    }
  }

  /** 读 Index 写进 AppStorage 的更新内容；空串或解析失败返回 null */
  private readUpdateNotice(): CameraUpdateNotice | null {
    const raw: string | undefined = AppStorage.get<string>(NOTICE_KEY)
    const text: string = raw === undefined ? '' : raw
    if (text === '') {
      return null
    }
    try {
      return JSON.parse(text) as CameraUpdateNotice
    } catch (err) {
      return null
    }
  }

  /** 关掉启动提示卡（首用提示的"已看过"标记在弹出时就已经写了，这里只收卡片） */
  private dismissStartupNotice(): void {
    this.startupNoticeVisible = false
  }

  /** 下发一条地图指令 */
  private sendCommand(type: MapCommandType, target?: GeoPoint, zoom?: number): void {
    sendMapCommand(this, type, target, zoom)
  }

  /** 地图异常时的自救：销毁并重建 MapComponent */
  private reloadMap(): void {
    reloadMapLifecycle(this)
  }

  /**
   * 自动定位（地图就绪后调用一次）：
   * 申请位置权限（精确场景一次携带模糊+精确两个权限，只弹一个框，
   * 系统默认"精确位置"，用户可改选"大致位置"）→ 拿当前位置 →
   * 开启 Map Kit 蓝色定位点图层 → 移动相机到当前位置。
   * 任何失败都如实提示，但不阻塞地图使用。
   * @param silent true 时不弹权限申请框（未授权则静默跳过），用于启动阶段，
   * 目标等级保持模糊（APPROX），已有权限够用即可；
   * false 为用户主动触发定位，目标等级为精确（PRECISE）——
   * 否则系统只按"大致位置"授权，蓝色定位点是大致位置圆圈而非精确点。
   * 用户在弹框里主动改选"大致位置"时降级用模糊位置继续（蓝点显示大致范围），
   * 不再完全失败。
   */
  async autoLocate(silent: boolean = false): Promise<void> {
    // 【隐私门禁】未同意隐私政策前不定位。LocationService 里还有一道闸，
    // 这里先挡是为了不进入 locating 状态、也不给用户弹无意义的错误提示。
    if (!this.privacyAgreed) {
      logi('auto locate skipped: privacy not agreed')
      return
    }
    if (this.locating) {
      return
    }
    this.locating = true
    try {
      const context = this.getUIContext().getHostContext() as common.Context
      const target: LocationPermLevel = silent ? LocationPermLevel.APPROX : LocationPermLevel.PRECISE
      let result: LocateResult = await LocationService.getCurrentLocation(context, silent, target)
      if (!silent && result.state !== LocateState.SUCCESS) {
        // 用户可能在弹框里改选了"大致位置"：模糊权限已授予，降级拿大致位置，
        // 蓝点显示大致范围（比彻底失败、什么都不显示更符合预期）。
        const fallback: LocateResult = await LocationService.getCurrentLocation(context, true)
        if (fallback.state === LocateState.SUCCESS && fallback.position !== undefined) {
          result = fallback
        }
      }
      if (result.state !== LocateState.SUCCESS || result.position === undefined) {
        logi('auto locate failed: ' + result.state)
        if (!silent) {
          this.showToast(result.message, true)
        }
        return
      }
      // 记下本机位置，供底图地标卡算距离（失败时保持 null，卡片就不显示距离行）
      this.lastKnownPosition = result.position
      // 权限已授予，开启系统定位图层（蓝色定位点，连续定位）
      this.engine.setMyLocationLayerEnabled(true)
      const outcome = await this.engine.showMyLocation(result.position, LOCATE_ZOOM)
      if (outcome.mapCoord === undefined) {
        this.showToast(outcome.message, true)
      }
    } catch (err) {
      loge('auto locate unexpected: ' + sv(err))
    } finally {
      this.locating = false
    }
  }

  /**
   * 原生「回到当前位置」按钮点击后的兜底刷新：
   * SDK 已自动定位+移相机，这里只需拿一次当前位置写到 lastKnownPosition。
   *
   * 【为什么用 silent=true】SDK 已经处理过权限申请了（用户刚在系统弹框里授权过），
   * 这次调用纯粹是"取数据"，不需要再申请一次。silent=true 保证即使权限状态
   * 边缘异常也不会弹框。
   */
  async refreshLastKnownPosition(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.Context
      const result: LocateResult = await LocationService.getCurrentLocation(context, true)
      if (result.state === LocateState.SUCCESS && result.position !== undefined) {
        this.lastKnownPosition = result.position
      }
    } catch (err) {
      logw('refreshLastKnownPosition failed: ' + sv(err))
    }
  }

  /**
   * 切换摄像头类别筛选：重新渲染点位。
   * 筛选会重建全部点位标记，先收起信息卡避免引用已被筛掉的标记。
   */
  private onCameraFilter(filter: CameraFilterKind): void {
    dismissSelectedMarkerState(this)
    // 点位重建会整层替换聚合图元（上千条图元增删），放到下一轮任务里做：
    // 点击这一帧只出 chip 高亮，用户感知的响应不被重建拖住。
    setTimeout(() => {
      this.engine.setCameraFilter(filter)
    }, 0)
  }

  /**
   * 切换底图类型（Map Kit 自带"地图图层"：标准/地形/卫星/混合）。
   * 选中即生效并收起面板；地图未就绪时如实提示，不假装切换成功。
   */
  private onSelectMapType(type: mapCommon.MapType): void {
    this.layerPanelVisible = false
    if (type === this.mapType) {
      return
    }
    if (!this.engine.isReady()) {
      this.showToast('地图尚未就绪，暂时无法切换图层', true)
      return
    }
    this.mapType = type
    this.engine.setMapType(type)
  }

  /**
   * 开关实时路况图层（Map Kit 自带能力，即时生效）。
   * 未就绪时也允许切换：引擎会记住选择，地图就绪/重载后按当前值恢复。
   */
  private onToggleTraffic(on: boolean): void {
    this.trafficOn = on
    this.engine.setTrafficEnabled(on)
  }

  private onZoomIn(): void {
    this.sendCommand(MapCommandType.ZOOM_IN)
  }

  private onZoomOut(): void {
    this.sendCommand(MapCommandType.ZOOM_OUT)
  }

  /**
   * 刷新搜索历史候选。
   * 输入为空 → 全部历史（按时间倒序）；有输入 → 匹配项（前缀优先）。
   * 由输入变化与增删历史时调用。
   * 供 MapEndpointActions 等拆分模块通过 host 接口调用，不能声明为 private。
   */
  refreshSearchHistory(): void {
    updateSearchHistoryBoard(this, searchHistoryService.suggest(this.searchText))
  }

  // --- 搜索框输入与历史（实现见 MapSearchActions） ---

  private onSearchTextChange(value: string): void {
    changeSearchText(this, value)
  }

  private onPickSearchHistory(item: SearchHistoryItem): void {
    pickSearchHistory(this, item)
  }

  private onRemoveSearchHistory(key: string): void {
    removeSearchHistory(this, key)
  }

  private onClearSearchHistory(): void {
    clearSearchHistory(this)
  }

  private onSearchSubmit(keyword: string): void {
    submitSearch(this, keyword)
  }

  /**
   * 收起搜索：关掉历史面板 + 折叠回胶囊。
   *
   * 【两个状态要一起清】searchHistoryVisible 控制面板、searchExpanded 控制
   * 是胶囊还是输入框。只清前者会留下一根展开的空输入框，"点空白收起"看起来
   * 只做了一半。搜索内容不清——用户可能只想看一眼地图，再点回搜索时
   * 上次输入还在（清空由输入框里的 ✕ 明确负责）。
   *
   * 【什么时候调】两种典型场景：
   *   1. 用户主动想收起（点地图空白、点搜索框"取消"）
   *   2. 系统替用户做决定——一旦选中了某个具体目标（搜索命中、地点检索命中、
   *      点击历史/建议），用户的注意力已经在点位上，搜索面板没必要再占屏。
   */
  collapseSearch(): void {
    this.searchHistoryVisible = false
    this.searchExpanded = false
  }

  /**
   * 退出登录后清掉路线模式：路线规划是登录后功能，
   * 登录态一没，已经展开的路线（折线、方案、面板）就不该继续留着。
   * 只处理"退出"方向，登录成功不做任何事——用户可能正在别的 Tab。
   */
  private onLoginStateChanged(): void {
    if (this.hwAccountLoggedIn) {
      return
    }
    if (this.routePanelVisible || this.navActive) {
      this.closeRouteMode()
      this.showToast('已退出登录，路线规划需重新登录后使用', true)
    }
  }

  /** 退后台同时停止导航定位，回前台不擅自恢复已中断的导航。 */
  private onAppForegroundChanged(): void {
    this.engine.setForeground(this.appForeground)
    if (!this.appForeground && (this.navActive || this.navTimer !== -1)) {
      stopNavTracking(this, false)
    }
  }

  /**
   * 隐私政策同意状态变化。
   *
   * 同意前：引擎把定位图层按关闭处理，LocationService 也不发定位请求；
   * 同意后：把状态写进引擎（恢复蓝点）+ 补一次静默定位 + 补首用提示。
   * 这三步都是"同意之后才允许做的事"，所以统一挂在这个回调里。
   */
  private onPrivacyAgreedChanged(): void {
    this.engine.setPrivacyAgreed(this.privacyAgreed)
    if (!this.privacyAgreed) {
      return
    }
    logi('privacy agreed, resume locate')
    this.autoLocate(true).catch((err: Object): void => {
      loge('autoLocate after consent threw: ' + sv(err))
    })
    this.maybeShowStartupNotice()
  }

  /** 路线规划登录门槛：未登录就地提示并返回 false，调用方直接 return */
  private ensureRouteLogin(): boolean {
    if (requireLoginForRoute(false)) {
      return true
    }
    logi('route plan blocked: not logged in')
    this.showToast(LOGIN_TIP_ROUTE, true)
    return false
  }

  /**
   * 导航到当前选中点位（信息卡"导航"按钮入口）。
   */
  private navigateToSelected(): void {
    if (!requireLoginForNavi(false)) {
      this.showToast(LOGIN_TIP_NAVI, true)
      return
    }
    this.navigateTo(this.selectedMarker)
  }

  /**
   * 拉起花瓣地图 App 导航到指定点位。
   * 本应用不内置导航引擎（无导航 SDK），导航由花瓣地图完成；
   * 起点不传，由花瓣地图取当前位置；目的地坐标系按点位数据如实声明
   * （WGS84 数据集点位声明 WGS84，底图/检索结果声明 GCJ02），
   * 不做本地二次换算，避免引入额外误差。
   * 拉起失败（未安装花瓣地图 1002600014 / 设备不支持 801）如实提示。
   */
  private navigateTo(target: MapMarkerData | null): void {
    if (target === null) {
      return
    }
    const params: petalMaps.NaviParams = {
      destinationPosition: {
        latitude: target.position.latitude,
        longitude: target.position.longitude
      },
      destinationName: target.title,
      vehicleType: petalMaps.VehicleType.DRIVING,
      coordinateType: target.position.coord === CoordSystem.WGS84
        ? mapCommon.CoordinateType.WGS84 : mapCommon.CoordinateType.GCJ02
    }
    this.openPetalNavi(params, target.title)
  }

  /**
   * 路线面板「花瓣地图导航」：带上本次规划的起终点交给花瓣地图。
   *
   * 【为什么带起点】不带时花瓣地图取设备当前定位当起点，而这条路线可能压根
   * 不是从当前位置出发的（用户手改过起点，或用地图中心兜底算出）。带上已对齐的
   * 起点，花瓣地图至少从同一个地方开始规划，结果更接近用户看到的那条线。
   *
   * 【能力边界，别夸大】SDK 的 NaviParams 只有起终点（外加 POI ID），
   * 既没有途经点字段、也没有接收折线的字段（见 petalMaps.d.ts），
   * 所以**规划出来的这条线无法原样交给花瓣地图**——它会按自己的算法重算一遍，
   * 避让点、绕行途经点全都带不过去。这一点在面板按钮下方如实告知用户。
   */
  private navigateToByRoute(): void {
    const target: MapMarkerData | null = this.routeTarget
    if (target === null) {
      return
    }
    const params: petalMaps.NaviParams = {
      destinationPosition: {
        latitude: target.position.latitude,
        longitude: target.position.longitude
      },
      destinationName: target.title === '' ? this.routeDestinationName : target.title,
      vehicleType: petalMaps.VehicleType.DRIVING,
      // 起终点都已经在对齐后的底图坐标系（见 planRouteForSelected 第 1、2 步），
      // 不能按 target.position.coord 声明——那个是数据集原始坐标系
      coordinateType: mapCommon.CoordinateType.GCJ02
    }
    // 起点是用户手改或兜底算出来的才有意义；跟随"当前位置"时让花瓣地图自己取定位，
    // 比传一份可能已经过时的坐标更准
    const origin: mapCommon.LatLng | null = this.routeOriginOverride
    if (origin !== null) {
      params.originPosition = { latitude: origin.latitude, longitude: origin.longitude }
      if (this.routeOriginLabel !== '') {
        params.originName = this.routeOriginLabel
      }
    }
    this.openPetalNavi(params, params.destinationName ?? '目的地')
  }

  /** 拉起花瓣地图导航的公共收尾：调用 + 失败按错误码如实提示 */
  private openPetalNavi(params: petalMaps.NaviParams, label: string): void {
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    petalMaps.openMapNavi(ctx, params).then((): void => {
      logi('openMapNavi ok: ' + label)
    }).catch((err: BusinessError): void => {
      loge('openMapNavi failed: ' + sv(err.code) + ' ' + sv(err.message))
      if (err.code === 1002600014) {
        this.showToast('拉起花瓣地图失败，请确认设备已安装花瓣地图', true)
      } else if (err.code === 801) {
        this.showToast('当前设备不支持拉起地图应用导航', true)
      } else {
        this.showToast('发起导航失败（' + sv(err.message) + '）', true)
      }
    })
  }

  // ==============================
  // 应用内路线规划（navi 驾车规划 + 途经拍摄点比对）
  // ==============================

  // --- 起终点就地编辑（实现见 MapEndpointActions） ---

  private onEditEndpoint(which: string): void {
    // 进入起终点编辑前先收起搜索历史面板：
    // 两者都是"输入辅助"浮层，同时出现会互相遮挡、也让人分不清在编辑什么。
    // 之前确认起终点会写搜索历史 → 刷新数组 → 组件自动弹面板，
    // 面板一旦弹出就没人关，下次点输入框就变成两个列表叠在一起。
    this.searchHistoryVisible = false
    beginEndpointEdit(this, which)
  }

  private onEditTextChange(text: string): void {
    changeEndpointText(this, text)
  }

  private onCancelEdit(): void {
    cancelEndpointEdit(this)
  }

  private onUseMyLocation(): void {
    useMyLocationAsOrigin(this)
    // 起点刚退回"当前位置"，顺手把地址翻出来，否则这一行会停在「当前位置」
    this.refreshCurrentOriginLabel()
  }

  private onConfirmEndpoint(which: string, text: string): Promise<void> {
    return confirmEndpoint(this, which, text)
  }

  /**
   * 把坐标翻成人话地址，用作起终点的显示名。
   *
   * 【只取「道路 + 门牌」这一级】面板那一行宽度有限（约 320vp），
   * 逆地理返回的 description 常是"北京丹迪兰幼稚园(新龙城园) 北京丹迪兰幼稚园Y471-东门"
   * 这种长串，塞进去只会被截断成半句话。road 是「回龙观东大街 12号」这一级，正好。
   * 拿不到再逐级退：road → street → description → fallback。
   */
  private resolvePlaceLabel(pos: mapCommon.LatLng, fallback: string): Promise<string> {
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    return placeSearchService
      .reverseAddressInfo(ctx, pos.latitude, pos.longitude)
      .then((info: ReverseAddressInfo): string => {
        if (info.road !== '') {
          return info.road
        }
        if (info.street !== '') {
          return info.street
        }
        if (info.description !== '') {
          return info.description
        }
        return fallback
      })
      .catch((err: BusinessError): string => {
        logw('resolvePlaceLabel failed: ' + sv(err))
        return fallback
      })
  }

  /**
   * 选点卡上这个点该显示成什么名字，用作起终点行的文案。
   *
   * 【有真名就用真名】数据集点位（摄像头/测速）和底图 POI 的 title 本身就是
   * 「京藏高速进京方向 K12」「西直门地铁站」，比逆地理地址精确得多，不能覆盖。
   * 只有长按地图造出来的虚拟标记，title 是固定占位名「长按位置」，才需要换成地址。
   *
   * 【换的时候优先 road 而不是 description】description 是逆地理半径 1km 内
   * 最近的地标名——可能是 800 米外的某个小区（实测长按育知路，description 给的是
   * 「龙泽苑东区21号楼」）。road 是「道路 + 门牌」，跟坐标强绑定，当终点名不会误导。
   * road 为空（郊区、无门牌）再退 description。
   *
   * 【兜底给「地图选点」而不是空串】空串会被 prepareRoutePlanningState 退回到
   * target.title，也就是「长按位置」——那正是要消掉的占位名。与 setRouteOriginAt /
   * setRouteDestinationAt 内部的兜底文案保持一致。
   */
  private routeLabelFor(marker: MapMarkerData): string {
    if (marker.id !== LONG_PRESS_MARKER_ID) {
      return marker.title
    }
    if (this.selectedMarkerRoad !== '') {
      return this.selectedMarkerRoad
    }
    if (this.selectedMarkerStreet !== '') {
      return this.selectedMarkerStreet
    }
    return this.selectedMarkerAddress !== '' ? this.selectedMarkerAddress : '地图选点'
  }

  /**
   * 起点跟随定位时的显示名，如「我的位置 · 育知路 30号院」。
   *
   * 【为什么在面板打开时就查，不等算路】用户在"等待确认"这一屏盯着起终点看，
   * 只写「我的位置」看不出自己站在哪条路上。
   *
   * 【只在起点仍跟随定位时写回】反查是异步的，期间用户可能已经手改了起点
   * 或换了终点；routeOriginLabel 已经变成地名时不能再被覆盖。
   *
   * 【必须先对齐到底图坐标系】lastKnownPosition 是 WGS84，逆地理服务吃的是底图
   * 坐标系（GCJ02），直接传会偏几百米。实测在回龙观：不写这一步，面板上起点显示
   * 「回龙观西大街 102号」（1.5km 外），点「开始规划」后算路分支传的是对齐后的
   * 坐标，标签又跳成正确的「育知路 30号院」——同一行字在点按钮前后自己变。
   */
  private refreshCurrentOriginLabel(): void {
    if (this.routeOriginOverride !== null) {
      return
    }
    const here: GeoPoint | null = this.lastKnownPosition
    if (here === null) {
      // 还没定位过：等算路时拿到位置再翻（见 planRouteForSelected 的起点分支）
      return
    }
    this.followOriginLabel(here)
      .then((label: string): void => {
        if (this.routeOriginOverride !== null || !this.routePanelVisible) {
          return
        }
        const current: string = this.routeOriginLabel
        // 只在"还是跟随定位"时写回。空串 = 刚重置；带前缀 = 上一轮已经写过、
        // 但可能是移动前的位置，用新值覆盖掉。手改起点（人名地名）不覆盖。
        if (isFollowOriginLabel(current)) {
          this.routeOriginLabel = label
        }
      })
      .catch((err: BusinessError): void => {
        logw('refreshCurrentOriginLabel threw: ' + sv(err))
      })
  }

  /**
   * 把 WGS84 定位翻成「我的位置 · <道路门牌>」。
   * 对齐或反查失败时只留角色名——「我的位置」本身永远是准的，地址只是补充，
   * 拿不到就不硬凑（绝不拿 WGS84 硬查，那只会查出隔壁街的名字，比没有更误导）。
   */
  private async followOriginLabel(pos: GeoPoint): Promise<string> {
    const aligned: mapCommon.LatLng | null = await this.engine.alignPointToMap(pos)
    if (aligned === null) {
      return ORIGIN_FOLLOW_LABEL
    }
    return this.followLabelFromAligned(aligned)
  }

  /** 已经对齐过的坐标直接用，避免算路分支再对齐一次（那是一次服务端调用） */
  private followLabelFromAligned(aligned: mapCommon.LatLng): Promise<string> {
    return this.resolvePlaceLabel(aligned, '')
      .then((addr: string): string => {
        if (addr === '') {
          return ORIGIN_FOLLOW_LABEL
        }
        return ORIGIN_FOLLOW_LABEL + ORIGIN_FOLLOW_SEP + addr
      })
  }

  /** 路线模式下长按地图：添加手动途经点（实现见 MapEndpointActions） */
  addRouteViaWaypoint(point: GeoPoint): void {
    if (!this.ensureRouteLogin()) {
      return
    }
    addRouteViaWaypoint(this, point)
  }

  /** 路线模式下长按选点卡「设为避让点」（实现见 MapEndpointActions） */
  addRouteAvoidPoint(point: GeoPoint): void {
    if (!this.ensureRouteLogin()) {
      return
    }
    addRouteAvoidPoint(this, point)
  }

  /** 删除第 index 个避让点并按剩余避让点重算（实现见 MapEndpointActions） */
  removeRouteAvoidPoint(index: number): void {
    removeRouteAvoidPoint(this, index)
  }

  // --- 路线模式长按选点卡的四个角色动作 ---
  // 共同约定：动作一旦接手（预检通过与否都算），选点卡先关——
  // 失败场景由轻提示反馈，卡还杵在原地只会挡住地图与面板。

  /** 选点卡「设为起点」：长按位置直接定为起点 */
  private onCardSetRouteOrigin(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null || !this.ensureRouteLogin()) {
      return
    }
    const label: string = this.routeLabelFor(marker)
    const point: GeoPoint = marker.position
    dismissSelectedMarkerState(this)
    if (label !== '') {
      setRouteOriginAt(this, point, label)
      return
    }
    // 逆地理还没回来就点了：现查一次再设，否则起点行会挂着「地图选点」
    this.resolvePlaceLabel({ latitude: point.latitude, longitude: point.longitude }, '')
      .then((name: string): void => {
        setRouteOriginAt(this, point, name)
      })
      .catch((err: BusinessError): void => {
        logw('resolve origin label failed: ' + sv(err))
        setRouteOriginAt(this, point, '')
      })
  }

  /** 选点卡「设为终点」：长按位置包装成虚拟终点标记 */
  private onCardSetRouteDestination(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null || !this.ensureRouteLogin()) {
      return
    }
    const label: string = this.routeLabelFor(marker)
    const point: GeoPoint = marker.position
    dismissSelectedMarkerState(this)
    if (label !== '') {
      setRouteDestinationAt(this, point, label)
      return
    }
    // 同上：逆地理还没回来，现查一次
    this.resolvePlaceLabel({ latitude: point.latitude, longitude: point.longitude }, '')
      .then((name: string): void => {
        setRouteDestinationAt(this, point, name)
      })
      .catch((err: BusinessError): void => {
        logw('resolve destination label failed: ' + sv(err))
        setRouteDestinationAt(this, point, '')
      })
  }

  /** 选点卡「设为途经点」：走与原长按直加完全相同的预检与重规划 */
  private onCardAddViaWaypoint(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null || !this.ensureRouteLogin()) {
      return
    }
    dismissSelectedMarkerState(this)
    addRouteViaWaypoint(this, marker.position)
  }

  /** 选点卡「设为避让点」：加入避让点列表并重规划 */
  private onCardAddAvoidPoint(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null || !this.ensureRouteLogin()) {
      return
    }
    dismissSelectedMarkerState(this)
    addRouteAvoidPoint(this, marker.position)
  }

  /** 删除第 index 个手动途经点并按剩余途经点重算（实现见 MapEndpointActions） */
  removeRouteViaWaypoint(index: number): void {
    removeRouteViaWaypoint(this, index)
  }

  /**
   * 让出一帧给 UI 线程。
   *
   * 【为什么需要】路线规划里"点位比对 / 规避评估"是同步的纯计算循环，
   * 主线程被占住的整段时间里，LoadingProgress 的旋转动画一帧都画不出来——
   * 用户看到的就是"转圈图标卡住不动"。
   *
   * 具体实现已收拢到 utils/CoopYield（service 内部也要用同一套让帧逻辑），
   * 这里保留方法名，页面内的三处调用点不用改。
   */
  private async yieldToUi(tag: string = ''): Promise<void> {
    await yieldFrame(tag)
  }

  /**
   * 自动规避是否按精简预算跑（判据在 RouteService.AVOID_SPREAD_*）。
   *
   * 【优先复用已有命中】第 5 步已经为每条方案扫过一次点位，命中数组还在手上；
   * 池子没变（没有避让点）时直接拿它判簇数，不再全量重扫。
   * 池子变了（并入避让点伪候选）就必须重算——那批伪候选也参与簇数统计。
   */
  private reducedBudgetFor(route: RoutePlanItem, pool: Array<CameraCandidate>,
    cached: Map<RoutePlanItem, RouteCameraSummary> | undefined): boolean {
    if (cached !== undefined) {
      const summary: RouteCameraSummary | undefined = cached.get(route)
      if (summary !== undefined) {
        return RouteService.autoBudgetReducedFromHits(summary.hits, summary.polylineLength)
      }
    }
    return RouteService.autoBudgetReduced(route, pool)
  }

  /**
   * 信息卡"路线"按钮入口：对当前选中点位做应用内驾车路线规划。
   * 流程：起点定位（失败回退地图中心，如实标注）→ 起终点对齐底图坐标系 →
   * navi 规划（最多 3 方案）→ 摄像头数据集批量对齐 → 画折线 + 途经比对 →
   * 打开路线面板。任何一步失败都如实展示，不假装规划成功。
   *
   * @param targetOverride 模式切换重算时传入已记住的终点：那时 selectedMarker
   *   早在首次规划时就被清成了 null，不传的话会在这里静默 return。
   * @param keepOrigin 改终点重算时为 true：沿用当前起点（含用户手改过的），
   *   不再重新定位。首次规划不传，起点按"用户指定 → 当前位置 → 地图中心"取值。
   */
  async planRouteForSelected(targetOverride?: MapMarkerData,
    keepOrigin: boolean = false, manualDetour: boolean = false,
    originRestore?: mapCommon.LatLng | null,
    originLabelRestore: string = '',
    viaRestore?: Array<mapCommon.LatLng> | null): Promise<void> {
    // 终点取值优先级：显式传入 > 已记住的 routeTarget > 当前 selectedMarker。
    // 走「开始规划」按钮路径时，prepareRoutePlanningState 已把 selectedMarker 清成 null，
    // 必须靠 routeTarget 兜底——否则一点「开始规划」就静默 return，按钮失效。
    const target: MapMarkerData | null = targetOverride !== undefined
      ? targetOverride
      : (this.routeTarget !== null ? this.routeTarget : this.selectedMarker)
    if (target === null) {
      return
    }
    // 防止连点/多入口叠加多个 navi 请求：单次云端规划已可能耗时数秒，
    // 叠加请求既浪费资源，也更容易触发主线程冻结。
    if (this.routeLoading) {
      this.showToast('正在规划路线，请稍候', false)
      return
    }
    // 登录门槛放在最前面：未登录时连面板都不打开，避免"面板开着但算不出路线"的中间态。
    // 这里是所有规划路径的唯一收口（按钮、改起终点、切模式重算、避让点重算），
    // 在它上面拦一次，就不必在每个调用点各写一遍。
    if (!this.ensureRouteLogin()) {
      // 重算路径（切模式/改起终点）被拦时，可能已经处在等待确认态：退回等待确认，
      // 不要让面板停在 loading 上等一个永远不会来的结果。
      this.routeLoading = false
      this.routeAwaitingConfirm = true
      return
    }
    if (!this.engine.isReady()) {
      this.showToast('地图尚未就绪，暂时无法规划路线', true)
      return
    }
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context

    // 进入路线模式：记住终点、收起信息卡、重置上一轮结果。
    // 起点标签/覆盖值只在"重新规划整条线"时重置，改终点重算要保留。
    this.stopNav(false)
    // 【终点显示名要跨 prepare 保住】prepare 只认 destName 参数，传空就退回
    // target.title——长按标记的 title 是占位名「长按位置」，于是「开始规划」一按，
    // 面板上刚显示好的「育知路 1号」就被打回「长按位置」，连带起终点调换也拿这个
    // 占位名当新起点名。只在终点没换（同一个 routeTarget）时沿用；换了终点必须
    // 用新名字，不能把上一个终点的地址带过来。
    const sameDest: boolean = this.routeTarget !== null && this.routeTarget.id === target.id
    prepareRoutePlanningState(this, target, keepOrigin, sameDest ? this.routeDestinationName : '')
    // 历史/收藏重算时带回"当时手改过的起点"。必须放在 prepare 之后：
    // keepOrigin=false 会把 routeOriginOverride 清空，那正是"重算总从当前位置出发"的原因。
    if (originRestore !== undefined && originRestore !== null) {
      this.routeOriginOverride = originRestore
      // 标签也要一起恢复：prepare 已把它清空，不补回来的话面板会显示"指定起点"
      if (originLabelRestore.length > 0) {
        this.routeOriginLabel = originLabelRestore
      }
    }
    // 历史重算时带回"当时用的手动途经点"。同样必须放在 prepare 之后——
    // keepOrigin=false 会把 routeViaWaypoints 一起清空。
    // 【为什么必须有】默认算路的目标函数里没有"避开执法点位"，能规避的那条路
    // 对它永远是劣解，它不会主动提；这几个途经点是把可行域改掉，路线才可能走出来。
    // 恢复它们 = 复现用户上次找到的走法，而不是每次重新长按一遍。
    if (viaRestore !== undefined && viaRestore !== null && viaRestore.length > 0) {
      this.routeViaWaypoints = viaRestore.slice()
      this.engine.syncViaWaypointMarkers(this.routeViaWaypoints).catch((err: Object): void => {
        loge('restore via waypoint markers failed: ' + sv(err))
      })
      this.showToast('已沿用上次 ' + this.routeViaWaypoints.length + ' 个途经点', false)
    }
    // 代际 +1：从这一刻起，此前任何还在 await 中的旧规划全部失效。
    // 下面每个 await 之后、每次状态写回之前都要用 planSeq 校验，
    // 否则旧规划（定位/坐标转换/navi 规划/规避重规划可达数秒）的迟到回调
    // 会覆盖本轮的路线/面板/红圈。
    const planSeq: number = ++this.routePlanSeq
    // 【开始算】prepareRoutePlanningState 只负责把面板打开（routeAwaitingConfirm=true），
    // 真正发起算路由本函数负责。可能是面板「开始规划」按钮触发，也可能是
    // 模式切换时的 runReplan——两种入口都在这里统一进入 loading 态。
    this.routeAwaitingConfirm = false
    this.routeLoading = true
    this.planStageText = '正在获取起点位置…'
    this.engine.clearRouteLines()
    this.engine.clearAvoidFailureCircles()

    // 分段耗时探针：卡帧排查只看这一行就知道时间花在哪一段。
    // 与 CoopYield 的 slow block 日志配合——那行说"哪段没让出帧"，这行说"哪段慢"。
    const planT0: number = Date.now()
    let planTPrev: number = planT0
    const planTimings: Array<string> = []
    const markPlan = (label: string): void => {
      const now: number = Date.now()
      planTimings.push(label + '=' + (now - planTPrev))
      planTPrev = now
    }
    resetYieldClock('locate')

    try {
      // 先把 loading 让出来：这一步之前都是同步状态写入，紧接着就是一大段
      // 同步几何计算（点位比对 / 规避评估）。如果不先让出一帧，
      // 用户看到的是"面板打开了但转圈图标一动不动"——图标本身就是主线程
      // 驱动的属性动画，主线程被占住就没有帧可画（用户反馈的"卡顿"就是这个）。
      await this.yieldToUi('locate')
      if (planSeq !== this.routePlanSeq) {
        return
      }
      // 1. 起点优先级：用户手改过的起点 > 当前位置 > 地图中心（面板如实标注）
      let origin: mapCommon.LatLng | null = this.routeOriginOverride
      if (origin !== null) {
        // 手改起点已经是对齐后的坐标（确认时对齐过），这里不再重复对齐
        if (this.routeOriginLabel === '') {
          this.routeOriginLabel = '指定起点'
        }
      } else {
        // 路线规划需要精确起点：此处为用户主动触发的规划场景，
        // 一次携带模糊+精确两个权限申请（LOCATION 不可单独申请，只弹一个框）；
        // 用户拒绝授权时兜底用地图中心当起点，面板如实标注。
        const loc: LocateResult = await LocationService.getCurrentLocation(
          ctx, false, LocationPermLevel.PRECISE)
        if (planSeq !== this.routePlanSeq) {
          return
        }
        if (loc.state === LocateState.SUCCESS && loc.position !== undefined) {
          // 顺手刷新一次，供后续地标卡算距离（用户走动后距离不该停在旧值）
          this.lastKnownPosition = loc.position
          origin = await this.engine.alignPointToMap(loc.position)
          if (planSeq !== this.routePlanSeq) {
            return
          }
        }
        if (origin !== null) {
          // 起点跟随定位：显示成「我的位置 · 道路门牌」，别只写角色名（看不出站在哪条路上），
          // 也别只写地址（会被读成用户指定的固定起点）。origin 已对齐，不再重复对齐。
          this.routeOriginLabel = await this.followLabelFromAligned(origin)
          if (planSeq !== this.routePlanSeq) {
            return
          }
        } else {
          origin = { latitude: this.currentCenter.latitude, longitude: this.currentCenter.longitude }
          this.routeOriginLabel = '地图当前位置（未能获取定位）'
        }
      }

      // 2. 终点对齐到底图坐标系（WGS84 数据集点位必须先对齐，否则路线终点偏数百米）
      const destination: mapCommon.LatLng | null = await this.engine.alignPointToMap(target.position)
      if (planSeq !== this.routePlanSeq) {
        return
      }
      if (destination === null) {
        this.routeLoading = false
        this.routeMessage = '终点坐标无法对齐到底图坐标系，无法规划路线'
        return
      }

      // 2.5 算路期间不再画灰色示意线：那条起终点直连线与最终路线走向无关，
      // 反而让人误以为"路线是这样走的"。等待反馈交给面板 loading 文案。
      markPlan('locate+align')
      this.planStageText = '正在请求路线规划…'

      // 3. navi 驾车规划（最多 3 条方案；有手动途经点时按途经点算，navi 最多 5 个）
      // 本轮固定使用同一份快照：后续补候选、自动绕行与最终验收不得各自读到不同点位。
      const viaWaypoints: Array<mapCommon.LatLng> = this.routeViaWaypoints.slice()
      const plan: RoutePlanResult = await routeService.planDrivingRoute(ctx, origin, destination,
        viaWaypoints.length > 0 ? viaWaypoints : undefined)
      if (planSeq !== this.routePlanSeq) {
        return
      }
      // navi 会把不可落地的途经点静默吸附回别的路，接口仍返回成功；先滤掉这些假候选。
      const validBaseRoutes: Array<RoutePlanItem> = RouteService.routesPassingWaypoints(
        plan.routes, viaWaypoints)
      if (validBaseRoutes.length !== plan.routes.length) {
        log.evt('via_base_filtered', 'raw=' + plan.routes.length + ' valid=' + validBaseRoutes.length)
      }
      if (!plan.serviceOk || validBaseRoutes.length === 0) {
        this.engine.clearRouteLines()
        this.routeLoading = false
        this.routeMessage = plan.serviceOk && viaWaypoints.length > 0
          ? '算路结果未经过所选途经点，请把途经点移到可通行道路上'
          : plan.message
        return
      }
      this.routeItems = validBaseRoutes
      this.routeSelectedIndex = 0
      markPlan('navi')
      this.planStageText = '正在加载执法点位…'

      // 4. 子流程只返回局部结果，通过代际校验后才允许提交到本轮状态。
      const cameraPool: Array<CameraCandidate> = await this.buildRouteCameraPool()
      if (planSeq !== this.routePlanSeq) {
        return
      }
      this.routeCameraPool = cameraPool
      markPlan('pool')
      this.planStageText = '正在比对沿途点位…'
      // 4.5 避让点并入比对池副本：基准挑选、规避算法、成败复检全部用副本，
      //     与在拍点位同判据（命中口径 + 方向相关 + 净空）。routeCameraPool
      //     本体保持纯摄像头：面板"途经拍摄点"徽标/列表、实景图入口只在真实
      //     摄像头上生效，避让点不能冒充执法设备展示。
      const poolWithAvoid: Array<CameraCandidate> = this.routeAvoidPoints.length > 0
        ? this.routeCameraPool.concat(buildAvoidPointCandidates(this.routeAvoidPoints))
        : this.routeCameraPool

      // 5. 每条方案预比对途经摄像头数（面板徽标展示"途经 N 点/无拍摄点"）
      //    口径与交付判据、失败红圈一致：只算"拍向与行进方向不冲突"的在拍点位，
      //    否则会出现徽标显示 3 处、地图上一个红圈都没有的矛盾。
      //
      // 【一条方案只扫一遍】这里原先调两次（matchCamerasOnRoute + countRemainingActiveOnRoute），
      // 其中前者只喂给下面那行日志。一次全量比对在 38km 路线 × 6300 点位上约 500ms，
      // 三条方案就是多付 1.5 秒主线程时间——2026-12-04 上架自检的 THREAD_BLOCK_6S
      // 就是这么攒出来的。现在一次 summarizeRoute 同时给出命中点位与计数，
      // 命中点位留着给自动规避（精简预算）和失败红圈复用，不再重复扫描。
      const routeSummaries: Map<RoutePlanItem, RouteCameraSummary> =
        new Map<RoutePlanItem, RouteCameraSummary>()
      for (let i = 0; i < this.routeItems.length; i++) {
        const summary: RouteCameraSummary = RouteService.summarizeRoute(
          this.routeItems[i], this.routeCameraPool)
        routeSummaries.set(this.routeItems[i], summary)
        this.routeItems[i].cameraCount = summary.count
        logi('route[' + i + '] cameraCount=' + summary.count
          + ' clusters=' + summary.clusterCount)
        // 每条方案比对完让出一帧：3 条方案 × 数百 ms 同步几何计算，
        // 中间一次不让出，转圈图标会连续冻住一两秒（用户反馈的"卡顿"）。
        await this.yieldToUi('match-route')
        if (planSeq !== this.routePlanSeq) {
          return
        }
      }
      markPlan('match')

      // 5.5 候选全是"会经过点位"的方案时，换算路策略再要一批候选。
      //
      // 【为什么必须补】本地路网图是用 navi 返回过的折线反向建的，**navi 没走过的路
      // 图上就不存在**。默认策略（最快）返回的候选基本都走主干道，小巷、辅路这些
      // "能绕开点位的小路"根本进不了图——算法不是不肯选小路，是它压根不知道有小路。
      // 换「最短距离」策略，navi 会给出抄近路的走法，这些折线进了图，
      // 后面的图搜索与定向禁行才第一次拥有"小路"这个选项。
      //
      // 只在需要时付这次代价：已经有一条干净方案就不补，长距离路线也不补
      // （几十公里的候选补进来只会把图撑爆）。
      let hasCleanCandidate: boolean = false
      for (let i = 0; i < this.routeItems.length; i++) {
        if (this.routeItems[i].cameraCount === 0) {
          hasCleanCandidate = true
          break
        }
      }
      const baseLenForVariant: number = this.routeItems.length > 0
        ? this.routeItems[0].distanceMeters : 0
      if (!hasCleanCandidate && baseLenForVariant > 0 && baseLenForVariant <= AUTO_DETOUR_MAX_DISTANCE_M) {
        this.planStageText = '正在换策略再找一次…'
        const variantRoutes: Array<RoutePlanItem> = await routeService.planVariantRoutes(
          ctx, origin, destination, AVOID_VARIANT_POLICIES,
          viaWaypoints.length > 0 ? viaWaypoints : undefined)
        if (planSeq !== this.routePlanSeq) {
          return
        }
        // 换策略只改变路线偏好，手动途经点必须原样带上；引擎仍可能吸附，所以再过滤一次。
        const validVariantRoutes: Array<RoutePlanItem> = RouteService.routesPassingWaypoints(
          variantRoutes, viaWaypoints)
        if (validVariantRoutes.length !== variantRoutes.length) {
          log.evt('via_variant_filtered', 'raw=' + variantRoutes.length + ' valid=' + validVariantRoutes.length)
        }
        const fresh: Array<RoutePlanItem> = RouteService.pickNewVariants(
          this.routeItems, validVariantRoutes, RouteService.variantMaxRoutes())
        if (fresh.length > 0) {
          const merged: Array<RoutePlanItem> = this.routeItems.slice()
          for (let i = 0; i < fresh.length; i++) {
            const variantSummary: RouteCameraSummary = RouteService.summarizeRoute(
              fresh[i], this.routeCameraPool)
            routeSummaries.set(fresh[i], variantSummary)
            fresh[i].cameraCount = variantSummary.count
            merged.push(fresh[i])
            logi('variant route[' + i + '] +' + Math.round(fresh[i].distanceMeters)
              + 'm cameraCount=' + variantSummary.count)
            await this.yieldToUi('match-variant')
            if (planSeq !== this.routePlanSeq) {
              return
            }
          }
          this.routeItems = merged
          log.evt('route_variant_added', 'total=' + merged.length + ' fresh=' + fresh.length)
        } else {
          logi('variant routes: no new corridor (' + validVariantRoutes.length + ' valid, '
            + variantRoutes.length + ' returned)')
        }
      }

      this.planStageText = '正在挑选基准方案…'

      // 6. 自动规避：走完全部候选（navi 备选自带干净方案 / 绕行重规划）后，
      //    判成功只有一个标准——当前交付的这条路线自己一处在拍点位都不剩（命中口径）。
      //    不再出现"少了 N 处就算成功""170 米内剩的点不算数"这类口径：
      //    那些口径会交付一条界面照样画红圈的路线，却顶着一句"规划成功"。
      //    "最快方案本身干净"也不靠假设，统一走 planCameraAvoidingRoute 校验（它会直接返回成功）。
      //    失败 → 不改方案列表（没绕开的路线不展示），只报"规避失败"并用红圈标出没避开的位置。
      let resultText: string = ''
      let resultOk: boolean = false
      // 本轮使用的规划模式：显式取当前值（而不是让 service 内部兜底），
      // 否则文案里的模式名和实际参与运算的模式可能对不上
      const spec: RouteModeSpec = routeModeSpec(this.routePlanMode)
      this.lastPlanMode = spec.value
      // 基准排序：pickAvoidBases 内部对每条备选只算一次"剩余在拍点位"，再排序。
      // 有避让点时比对池是副本（多了伪候选），计数不能沿用上面的结果；
      // 没有避让点时池子就是同一个对象，直接把第 5 步的命中点位传下去复用。
      await this.yieldToUi('before-bases')
      if (planSeq !== this.routePlanSeq) {
        return
      }
      const samePool: boolean = poolWithAvoid === this.routeCameraPool
      const baseOrder: Array<RoutePlanItem> = await this.pickAvoidBases(
        poolWithAvoid, samePool ? routeSummaries : undefined)
      markPlan('bases')
      this.planStageText = '正在尝试规避绕行…'
      let outcome: AvoidPlanOutcome | null = null
      /** 真正产成交付路线的基准：学习案例必须绑定它，不能误用 baseOrder[0] */
      let successfulBase: RoutePlanItem | null = null
      // 绕远档（全避开但超常规里程预算）：常规档优先，各基准都没给出常规档才用它
      let farOutcome: AvoidPlanOutcome | null = null
      let farBase: RoutePlanItem | null = null
      let triedBases: number = 0
      // 【手动途经点 + 自动规避共用同一流程】用户长按添加的途经点作为"固定途经点"
      // 传给规避算法：每次绕行重规划都带上它们（路线必经过用户指定的点），
      // 绕行布点只在剩余的 navi 名额（5 - 用户途经点数）内生成。
      // 基准方案（第 3 步）本身已按用户途经点规划，基准干净时算法直接判成功。
      const viaCount: number = viaWaypoints.length
      // 自动档收手的判据：剩余命中又多又散（见 RouteService.AVOID_SPREAD_HITS / _CLUSTERS）。
      // 一旦成立，换基准方案再试也没意义——三条基准面对的是同一批簇，各跑一轮只是
      // 把失败时间乘三；基准排序已经把"剩余点位最少"的那条排在最前面。
      // 路线本来就干净时先用 cameraCount 挡掉，不为省时间反而多付一次全量评估。
      // 评估是同步的折线 × 点位池比对，前面先让一帧，别和 pickAvoidBases 连成一大段。
      await this.yieldToUi('spread-check')
      if (planSeq !== this.routePlanSeq) {
        return
      }
      const reducedBudget: boolean = !manualDetour && baseOrder.length > 0
        && baseOrder[0].cameraCount > 0
        && this.reducedBudgetFor(baseOrder[0], poolWithAvoid,
          samePool ? routeSummaries : undefined)
      const baseLimit: number = reducedBudget ? 1 : baseOrder.length
      log.evt('avoid_budget', 'reduced=' + reducedBudget + ' bases=' + baseLimit + '/'
        + baseOrder.length + ' hits=' + (baseOrder.length > 0 ? baseOrder[0].cameraCount : 0))
      if (baseLimit < baseOrder.length) {
        logi('avoid: hits spread over multiple clusters, try 1 base only')
      }
      // 步行通道预算：本次点击内的所有基准方案共用一份，新的规划请求会新建。
      // 原来这是 RouteService 里的模块级变量，两个规划并发时会互相清预算。
      const walkBudget: WalkCorridorBudget = { spentMs: 0, lastAt: 0 }
      for (let b = 0; b < baseLimit; b++) {
        // 把"除当前基准之外的其它方案"一并传入，供末段束搜索当种子：
        // navi 返回的备选是路网上真实不同的路线，比在同一条路上换偏移角度更容易跨走廊。
        const otherBases: Array<RoutePlanItem> = []
        for (let o = 0; o < baseOrder.length; o++) {
          if (o !== b) {
            otherBases.push(baseOrder[o])
          }
        }
        const attempt: AvoidPlanOutcome = await routeService.planCameraAvoidingRoute(
          ctx, origin, destination, baseOrder[b], poolWithAvoid, spec.value,
          viaCount > 0 ? viaWaypoints : undefined, otherBases, manualDetour, reducedBudget,
          walkBudget)
        if (planSeq !== this.routePlanSeq) {
          return
        }
        triedBases++
        if (attempt.success && attempt.route !== null && attempt.farDetour === true) {
          // 绕远档不算常规档：留作兜底，继续试下一条基准，优先拿预算内的干净路线
          if (farOutcome === null) {
            farOutcome = attempt
            farBase = baseOrder[b]
          }
          logi('avoid attempt ' + b + ' [' + spec.value + '] far detour only, try next base')
          await this.yieldToUi('next-base')
          if (planSeq !== this.routePlanSeq) {
            return
          }
          continue
        }
        if (attempt.success && attempt.route !== null) {
          outcome = attempt
          successfulBase = baseOrder[b]
          break
        }
        // 记下本轮结果（outcome 始终是最后一次尝试）；失败簇留到循环外统一取，
        // 不在这里逐轮写入——否则多基准方案尝试时，红圈可能来自上一条基准方案的折线。
        outcome = attempt
        logi('avoid attempt ' + b + ' [' + spec.value + '] failed, remaining='
          + attempt.routeActiveCount + ', clear=' + Math.round(
          isFinite(attempt.minClearM) ? Math.min(attempt.minClearM, 99999) : 99999)
          + 'm, try next base if any')
        // 每条基准方案尝试完让出一帧：规避评估内部是同步几何计算，
        // 多基准串行时主线程会连续占用，转圈图标停住。
        await this.yieldToUi('next-base')
        if (planSeq !== this.routePlanSeq) {
          return
        }
      }
      // 没有常规档、但某条基准给出了绕远档：交付绕远档
      if (farOutcome !== null && (outcome === null || !outcome.success
        || outcome.route === null)) {
        outcome = farOutcome
        successfulBase = farBase
      }
      // 复杂路线只展示“手动尝试”入口；用户点击后按同样的单次预算再试一次。
      this.routeManualDetourAvailable = outcome !== null && outcome.manualDetourAvailable === true
      markPlan('avoid')
      this.planStageText = '正在绘制路线…'
      // 二次校验：交付路线必须通过统一验证入口（RouteValidationEngine），
      // 新引擎内部验收与页面复检同源，成功标记与实际路线不允许对不上。
      // 手动途经点另算一道硬门槛：自动规避的图拼线也可能绕过用户指定的位置。
      const viaRejected: boolean = outcome !== null && outcome.route !== null
        && !RouteService.polylinePassesWaypoints(outcome.route.polyline, viaWaypoints)
      if (viaRejected) {
        log.evt('via_delivery_rejected', 'fixed=' + viaCount)
      }
      const deliveredPassed: boolean = !viaRejected && (outcome !== null && outcome.route !== null
        && outcome.validation !== undefined)
        ? outcome.validation.passed
        : false
      if (outcome !== null && outcome.route !== null && deliveredPassed) {
        // 基准路线本来就干净时，service 会把基准路线本体回传（route === baseOrder[0]）。
        // 那种情况下它已经在列表里了，不能再插一条重复方案。
        if (this.routeItems.indexOf(outcome.route) < 0) {
          this.routeItems = [outcome.route].concat(this.routeItems)
        }
        this.routeSelectedIndex = this.routeItems.indexOf(outcome.route)
        this.routeFailedClusters = []
        resultText = this.describeAvoidSuccess(spec, outcome)
        if (viaCount > 0) {
          resultText = '已按 ' + viaCount + ' 个途经点规划；' + resultText
        }
      resultOk = true
    } else {
      if (outcome !== null && outcome.validation !== undefined && !outcome.validation.passed) {
        loge('delivered route not passed: ' + outcome.validation.status
          + ', ' + outcome.validation.message)
      }
        // 规避失败：不交付失败路线，方案列表保持 navi 原有方案；红圈标出没避开的位置
        //
        // 【红圈必须与地图上真正画出来的那条线同源】
        // 失败分支**不会**把 evaluatedRoute 交付进方案列表，地图上画的仍然是
        // navi 原有方案（routeItems[selectedIndex]）。早前按 evaluatedRoute 算圈，
        // 圈就落在"评估过但根本没显示"的那条绕行路线上——两条路走的不是一条街，
        // 用户看到的现象就是"红圈跟路线毫无关联"。
        // 所以这里一律以"即将显示的路线"为准；只有列表为空（连 navi 方案都没有）
        // 时才回退到 evaluatedRoute，那时地图上没有线，圈只作为"附近有点位"的提示。
        // 绕行候选漏掉手动途经点时，第 0 条仍是已通过校验的原始途经点路线。
        if (viaRejected) {
          this.routeSelectedIndex = 0
        }
        const evalRoute: RoutePlanItem = (outcome !== null && outcome.evaluatedRoute !== undefined)
          ? outcome.evaluatedRoute
          : baseOrder[0]
        const shownRoute: RoutePlanItem =
          (this.routeSelectedIndex >= 0 && this.routeSelectedIndex < this.routeItems.length)
            ? this.routeItems[this.routeSelectedIndex]
            : evalRoute
        // 【红圈与"还剩几处"必须同源且只算一遍】两者都是从同一批命中点位派生的：
        // 红圈取每个命中的位置，计数取命中个数。原先分别调 collectFailedClusters 与
        // countRemainingActiveOnRoute，同一条路线被完整扫了两遍（38km 路线约 1 秒）。
        // 池子没变时第 5 步的命中点位可以直接复用，这里一次扫描都不用付。
        const cachedShown: RouteCameraSummary | undefined =
          samePool ? routeSummaries.get(shownRoute) : undefined
        const shownSummary: RouteCameraSummary = cachedShown !== undefined
          ? cachedShown : RouteService.summarizeRoute(shownRoute, poolWithAvoid)
        this.routeFailedClusters = RouteService.failedClustersFromHits(shownSummary.hits)
        const remaining: number = shownSummary.count
        // 能走到这里只有一个原因：评估路线仍然"经过"若干点位（命中口径内）。
        // 净空不足不再算失败——那只是"离得不够远"，不是"走了那条路"，
        // 用户看不出区别，却会看到"规划成功"旁边的红圈，反而更困惑。
        if (viaRejected) {
          resultText = '绕行候选未经过所选途经点，已保留原途经点路线'
          if (remaining > 0) {
            resultText += '；仍有 ' + remaining + ' 处在拍点位没能避开'
          }
        } else if (remaining === 0) {
          // 理论兜底：进入失败分支但评估路线一个都不剩，属于计数与判定漂移，
          // 如实说明而不是硬报 N 处（那会和空地图自相矛盾）
          resultText = '规避失败（' + spec.label + '）：当前路线已不经过在拍点位，'
            + '但未能确认可交付，请重试'
        } else {
          // 有避让点时剩余计数里含避让点：文案要说清"在拍点位/避让点"，
          // 否则用户数红圈对不上"在拍点位"的措辞
          resultText = '规避失败（' + spec.label + '）：仍有 ' + remaining
            + (this.routeAvoidPoints.length > 0
              ? ' 处在拍点位/避让点没能避开（地图红圈标出）'
              : ' 处在拍点位没能避开（地图红圈标出）')
            + '，已按 ' + triedBases
            + ' 条基准方案尝试，都没有找到全程干净的路线'
        }
        // 极端复杂路线为保住响应性只展示基础方案：不能再说"已经尝试绕行但失败"。
        if (outcome !== null && outcome.degradedReason !== undefined) {
          resultText = outcome.degradedReason + '；仍有 ' + remaining
            + (this.routeAvoidPoints.length > 0 ? ' 处在拍点位/避让点' : ' 处在拍点位')
            + '（地图红圈标出）'
        }
        // 手动途经点场景的补充说明：途经点占满 navi 名额时连绕行点都布不了，
        // 要说清"删途经点才能恢复绕行"，不能让用户以为规避坏了
        if (viaCount > 0) {
          resultText = '已按 ' + viaCount + ' 个途经点规划；' + resultText
          if (viaCount >= AVOID_WAYPOINT_LIMIT) {
            resultText += '。途经点已占满 ' + AVOID_WAYPOINT_LIMIT
              + ' 个名额，无法再布绕行点；可删除部分途经点后重试'
          }
        }
        resultOk = false
        // 【不再补 Toast】成败都有面板内的常驻反馈：失败走顶部横幅（含具体 N 处）
        // + 地图红圈 + 下方清单行，成功走清单行绿字。Toast 只是同一结论的第三次播报，
        // 而且 2 秒就消失——用户还没看完面板它已经没了，反而像"闪了一下"。
      }

      // 7. 画折线 + 途经比对 + 视野适配（规避重规划等耗时步骤全部结束后才解除加载态）
      //    结论只落到面板内：成功走下方清单行绿字，失败走顶部横幅，不另弹 Toast。
      this.routeLoading = false
      this.routeResultText = resultText
      this.routeResultOk = resultOk
      // 局部路网搜索说明：搜索完整≠路网完整，即使 searchTruncated=false 也要说明"路网是局部的"
      this.routeSearchNote = (outcome !== null && outcome.validation !== undefined)
        ? (outcome.validation.searchTruncated
          ? '搜索提前结束，结果可能不是最优'
          : '路网为局部搜索，可能仍有未覆盖道路')
        : ''
      this.routeMessage = ''
      await this.applyRouteSelection(true, planSeq)
      if (planSeq !== this.routePlanSeq) {
        return
      }
      markPlan('draw')
      this.planStageText = ''
      this.refreshRouteFavorited()
      // 记录本次规划（成功和失败都记，一条一行）：历史的真正价值是"我上次想去哪、
      // 那次成不成"，而不是"哪次算成功了"——难绕的区域往往正是用户反复要去的，
      // 只记成功会让列表在这些场景里永远是空的。成败由 ok + summary 如实标注。
      if (this.routeItems.length > 0 && this.routeSelectedIndex < this.routeItems.length) {
        this.recordRouteHistory(target, this.routeItems[this.routeSelectedIndex], resultText, resultOk)
      }
      // 用户手动途经点真正促成了一次全程干净的交付：把这条已验证走法沉淀进学习库。
      // 放在路线绘制之后执行，学习落盘失败也不影响本轮结果。
      if (resultOk && outcome !== null && outcome.route !== null && viaCount > 0
        && successfulBase !== null && successfulBase.cameraCount > 0) {
        this.recordManualAvoidanceLearning(ctx, origin, destination, successfulBase,
          outcome.route, poolWithAvoid, viaWaypoints)
      }
      // 一行给出本轮全部耗时：卡帧排查先看这行，再看 CoopYield 的 slow block 日志。
      // 必须走 evt：普通 info 日志在 release/默认诊断开关下不落 hilog，
      // 之前用 logi 导致真机上永远抓不到这行。
      log.evt('plan_timing', planTimings.join(' ') + ' total=' + (Date.now() - planT0))
      // 用户刚改过起点：fit 到整条路线后把相机带到新起点，让他确认改对了地方。
      // 放在 applyRouteSelection 之后是必须的——反过来的话会被 fit 覆盖。
      await this.focusOriginIfPending()
      if (planSeq !== this.routePlanSeq) {
        return
      }
    } catch (err) {
      loge('plan route unexpected: ' + sv(err))
      // 异常兜底：同样要把示意线清掉，否则失败提示与地图上的灰线自相矛盾；
      // 只有本轮仍是最新代际时才写回状态，否则交给最新一轮自己收尾。
      if (planSeq === this.routePlanSeq) {
        this.engine.clearRouteLines()
        this.routeLoading = false
        this.routeMessage = '路线规划失败，请稍后重试'
      }
    }
  }

  /** 构建途经比对池（实现见 MapRouteActions，台账口径统一在那里维护） */
  private async buildRouteCameraPool(): Promise<Array<CameraCandidate>> {
    return await buildRouteCameraPoolAction(this)
  }

  /** 按当前选中方案画折线、比对途经摄像头、移动视野到整条路线（实现见 MapRouteActions） */
  async applyRouteSelection(fit: boolean, planSeq: number): Promise<void> {
    await applyRouteSelectionAction(this, fit, planSeq)
  }

  /**
   * 采集一次"用户手动规避成功"案例。
   * 原基准的命中位置一并写入，供后续形成轻量风险区；所有数据仅保存在本机。
   */
  private recordManualAvoidanceLearning(ctx: common.Context, origin: mapCommon.LatLng,
    destination: mapCommon.LatLng, base: RoutePlanItem, delivered: RoutePlanItem,
    pool: Array<CameraCandidate>, via: Array<mapCommon.LatLng>): void {
    const clusters: Array<AvoidFailedCluster> = RouteService.collectFailedClusters(base, pool)
    const avoided: Array<mapCommon.LatLng> = []
    for (let i = 0; i < clusters.length; i++) {
      avoided.push(clusters[i].center)
    }
    const baseRoads: Array<string> = []
    if (base.roadSegments !== undefined) {
      for (let i = 0; i < base.roadSegments.length; i++) {
        const name: string = base.roadSegments[i].name.trim()
        if (name.length > 0 && baseRoads.indexOf(name) < 0) {
          baseRoads.push(name)
        }
      }
    }
    const roads: Array<string> = []
    const segments: Array<LearningSegmentData> = []
    if (delivered.roadSegments !== undefined) {
      for (let i = 0; i < delivered.roadSegments.length; i++) {
        const name: string = delivered.roadSegments[i].name.trim()
        if (name.length > 0 && roads.indexOf(name) < 0) {
          roads.push(name)
        }
        segments.push({
          name: delivered.roadSegments[i].name,
          start: delivered.roadSegments[i].start,
          end: delivered.roadSegments[i].end
        })
      }
    }
    const input: LearningSuccessInput = {
      source: 'manual_via',
      baseCameraCount: base.cameraCount,
      baseRoads: baseRoads,
      remainingActiveCameras: delivered.remainingActiveCameras,
      distanceMeters: delivered.distanceMeters,
      durationSeconds: delivered.durationSeconds,
      polyline: delivered.polyline,
      segments: segments,
      roads: roads,
      via: via,
      avoided: avoided
    }
    routeLearningService.recordSuccess(ctx, origin, destination, input)
      .then((saved: boolean): void => {
        if (saved) {
          log.evt('route_learning_recorded', 'via=' + via.length + ', avoided=' + avoided.length
            + ', ' + routeLearningService.statsText())
        }
      }).catch((err: Object): void => {
        loge('record route learning failed: ' + sv(err))
      })
  }

  /**
   * 记一条路线规划历史。
   *
   * 每次规划都记一条，成功失败一样记——一条记录就是一次尝试，不按终点合并。
   * 成败与剩余点位数如实写进 ok / summary，让用户看得出"这个终点我试过几次、第几次成的"。
   */
  private recordRouteHistory(target: MapMarkerData, plan: RoutePlanItem,
    summary: string, ok: boolean): void {
    if (plan === undefined || plan === null) {
      return
    }
    // 手动途经点一起存：默认算路算不出那条能规避的路，这几个点是复现它的唯一线索。
    // 下次「重新规划」原样带回，用户不用再长按一遍。
    let viaList: Array<RouteWaypoint> | undefined = undefined
    if (this.routeViaWaypoints.length > 0) {
      viaList = []
      for (let i = 0; i < this.routeViaWaypoints.length; i++) {
        viaList.push({
          latitude: this.routeViaWaypoints[i].latitude,
          longitude: this.routeViaWaypoints[i].longitude
        })
      }
    }
    const item: RouteHistoryItem = {
      // key 由 RouteHistoryService.record() 生成（一次规划一个），这里不传
      destName: target.title,
      destLat: target.position.latitude,
      destLng: target.position.longitude,
      destCoord: String(target.position.coord),
      originLabel: this.routeOriginLabel,
      // 手改过的起点才存坐标；"当前位置"出发不存——下次打开那条记录时，
      // 当时的"当前位置"早就过期了，按新定位重取才对
      originLat: this.routeOriginOverride !== null ? this.routeOriginOverride.latitude : undefined,
      originLng: this.routeOriginOverride !== null ? this.routeOriginOverride.longitude : undefined,
      summary: summary,
      ok: ok,
      distanceMeters: plan.distanceMeters,
      durationSeconds: plan.durationSeconds,
      cameraCount: plan.cameraCount,
      viaWaypoints: viaList,
      plannedAt: Date.now()
    }
    routeHistoryService.record(item).then((): void => {
      // 历史 tab 常驻不重建，用版本信号叫它重新读一次
      AppStorage.setOrCreate('routeHistoryVersion', Date.now())
    }).catch((err: Object): void => {
      loge('record route history failed: ' + sv(err))
    })
  }

  /**
   * 消费「历史页/收藏页 → 重算这条路线」请求。
   *
   * 与 pendingFocusFavorite 同一套槽位机制：写入 JSON → router.back() →
   * 本页 @Watch 消费后立即清空，避免下次切回地图又重算一次。
   */
  private onPendingRouteReplanChanged(): void {
    const raw: string = this.pendingRouteReplan
    if (raw === '') {
      // 同 pendingFocusFavorite：槽位清空即复位标记，否则同一目的地连续"重新规划"两次，
      // 第二次的 JSON 与上次相同会被当成已消费
      this.lastConsumedReplan = ''
      return
    }
    if (raw === this.lastConsumedReplan) {
      return
    }
    this.lastConsumedReplan = raw
    AppStorage.setOrCreate(PENDING_ROUTE_REPLAN, '')
    try {
      const req: RouteReplanRequest = JSON.parse(raw) as RouteReplanRequest
      if (!Number.isFinite(req.destLat) || !Number.isFinite(req.destLng)) {
        logw('replan request has invalid coord, dropped')
        return
      }
      const coord: CoordSystem = req.destCoord === CoordSystem.WGS84
        ? CoordSystem.WGS84 : CoordSystem.GCJ02
      const target: MapMarkerData = {
        id: 'route-replan',
        title: req.destName,
        subtitle: '',
        position: { latitude: req.destLat, longitude: req.destLng, coord: coord },
        kind: MarkerKind.CUSTOM,
        verifyStatus: VerifyStatus.VERIFIED,
        description: '',
        sourceLabel: '规划历史',
        updatedAt: 0
      }
      // 起点：历史里存过"手改起点"就原样恢复，没存（当时从当前位置出发）才按当前定位重取。
      // 用户点"重新规划"的预期是"把上次那趟再走一遍"，起点跟着变会让路线完全不同。
      let restore: mapCommon.LatLng | null = null
      if (req.originLat !== undefined && req.originLng !== undefined
        && Number.isFinite(req.originLat) && Number.isFinite(req.originLng)) {
        restore = { latitude: req.originLat, longitude: req.originLng }
      }
      const label: string = req.originLabel !== undefined ? req.originLabel : ''
      // 上次的手动途经点：默认算路算不出那条路，恢复它们才能复现当时的走法。
      // 坐标逐点判有限值——历史是持久化数据，坏一条不该让整次重算失败。
      let viaRestore: Array<mapCommon.LatLng> | null = null
      if (req.viaWaypoints !== undefined && req.viaWaypoints !== null
        && req.viaWaypoints.length > 0) {
        const list: Array<mapCommon.LatLng> = []
        for (let i = 0; i < req.viaWaypoints.length; i++) {
          const w: RouteWaypoint = req.viaWaypoints[i]
          if (Number.isFinite(w.latitude) && Number.isFinite(w.longitude)) {
            list.push({ latitude: w.latitude, longitude: w.longitude })
          }
        }
        viaRestore = list.length > 0 ? list : null
      }
      this.planRouteForSelected(target, false, false, restore, label, viaRestore)
        .catch((err: Object): void => {
          loge('replan from history failed: ' + sv(err))
        })
    } catch (err) {
      logw('consumePendingRouteReplan parse failed: ' + sv(err))
    }
  }

  /**
   * 消费「收藏页 → 直接用这条路线导航」请求。
   *
   * 【为什么不再规划】用户收藏的就是"这条算好的路"——再请求一次 navi 可能
   * 算出完全不同的路线，甚至直接失败（这正是上一版的坑）。这里把快照折线
   * 装进 routeItems 后直接开导航，与"刚规划完点开始导航"走同一条路径。
   */
  private async onPendingRouteNavChanged(): Promise<void> {
    const raw: string = this.pendingRouteNav
    if (raw === '') {
      // 同 pendingFocusFavorite：槽位清空即复位标记，
      // 否则对同一条收藏路线连点两次"直接导航"，第二次会被判成已消费
      this.lastConsumedNav = ''
      return
    }
    if (raw === this.lastConsumedNav) {
      return
    }
    this.lastConsumedNav = raw
    AppStorage.setOrCreate(PENDING_ROUTE_NAV, '')
    try {
      const req: RouteNavRequest = JSON.parse(raw) as RouteNavRequest
      const snap: RouteSnapshot | null = await routeSnapshotService.load(req.snapshotId)
      if (snap === null) {
        this.showToast('这条收藏的路线数据已丢失，请重新规划', true)
        return
      }
      const polyline: Array<mapCommon.LatLng> = []
      for (let i = 0; i + 1 < snap.flat.length; i += 2) {
        polyline.push({ latitude: snap.flat[i], longitude: snap.flat[i + 1] })
      }
      if (polyline.length < 2) {
        this.showToast('这条收藏的路线数据不完整，请重新规划', true)
        return
      }
      const restored: RoutePlanItem = {
        distanceMeters: snap.distanceMeters,
        durationSeconds: snap.durationSeconds,
        polyline: polyline,
        trafficLightCount: -1,
        destinationRestricted: false,
        cameraCount: snap.cameraCount,
        isAvoiding: false,
        avoidFailed: false,
        avoidedCount: 0,
        remainingActiveCameras: snap.cameraCount
      }
      this.stopNav(false)
      this.routeItems = [restored]
      this.routeSelectedIndex = 0
      this.routeDestinationName = snap.destName
      this.routeOriginLabel = snap.originLabel
      this.routeResultText = snap.summary
      this.routeResultOk = snap.cameraCount === 0
      this.routeMessage = ''
      this.routeAwaitingConfirm = false
      this.routePanelVisible = true
      this.routeFavorited = true
      const seq: number = ++this.routePlanSeq
      await this.applyRouteSelection(true, seq)
      if (seq !== this.routePlanSeq) {
        return
      }
      await this.startNav()
    } catch (err) {
      logw('consumePendingRouteNav failed: ' + sv(err))
      this.showToast('打开收藏路线失败，请重试', true)
    }
  }

  /**
   * 收藏当前这条已算好的路线。
   *
   * 存两样东西：折线快照（文件，几十 KB）+ 收藏项元数据（Preferences）。
   * 只有快照才能真正"下次直接导航"；只存终点坐标等于让用户再算一遍，
   * 而再算一遍可能失败或算出另一条路。
   */
  private favoriteCurrentRoute(): void {
    const idx: number = this.routeSelectedIndex
    if (idx < 0 || idx >= this.routeItems.length) {
      this.showToast('还没有可收藏的路线', true)
      return
    }
    const target: MapMarkerData | null = this.routeTarget !== null ? this.routeTarget : this.selectedMarker
    if (target === null) {
      this.showToast('终点信息缺失，无法收藏', true)
      return
    }
    const route: RoutePlanItem = this.routeItems[idx]
    const id: string = RouteHistoryService.keyOf(target.position.latitude, target.position.longitude)
    const flat: Array<number> = []
    for (let i = 0; i < route.polyline.length; i++) {
      flat.push(route.polyline[i].latitude)
      flat.push(route.polyline[i].longitude)
    }
    const snap: RouteSnapshot = {
      destName: target.title,
      destLat: target.position.latitude,
      destLng: target.position.longitude,
      destCoord: String(target.position.coord),
      originLabel: this.routeOriginLabel,
      flat: flat,
      distanceMeters: route.distanceMeters,
      durationSeconds: route.durationSeconds,
      cameraCount: route.cameraCount,
      summary: this.routeResultText,
      savedAt: Date.now()
    }
    routeSnapshotService.save(id, snap).then((saved: boolean): void => {
      if (!saved) {
        this.showToast('保存路线失败，请重试', true)
        return
      }
      const payload: RouteFavoritePayload = {
        destLat: snap.destLat,
        destLng: snap.destLng,
        destCoord: snap.destCoord,
        summary: snap.summary,
        distanceMeters: snap.distanceMeters,
        durationSeconds: snap.durationSeconds,
        snapshot: id
      }
      const coord: CoordSystem = snap.destCoord === CoordSystem.WGS84
        ? CoordSystem.WGS84 : CoordSystem.GCJ02
      favoriteService.add(FavoriteType.ROUTE, id, snap.destName, snap.summary,
        { latitude: snap.destLat, longitude: snap.destLng, coord: coord }, payload)
        .then((): void => {
          this.routeFavorited = true
          this.showToast('已收藏，可在「收藏」页直接开始导航', false)
        })
        .catch((err: Object): void => {
          loge('favorite route failed: ' + sv(err))
          this.showToast('收藏失败，请重试', true)
        })
    })
  }

  /** 刷新"当前路线是否已收藏"（换终点/换方案后要跟着变） */
  private refreshRouteFavorited(): void {
    const target: MapMarkerData | null = this.routeTarget !== null ? this.routeTarget : this.selectedMarker
    if (target === null) {
      this.routeFavorited = false
      return
    }
    const id: string = buildFavoriteId(FavoriteType.ROUTE,
      RouteHistoryService.keyOf(target.position.latitude, target.position.longitude))
    const list: FavoriteItem[] = favoriteService.list()
    let hit: boolean = false
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === id) {
        hit = true
        break
      }
    }
    this.routeFavorited = hit
  }

  /** 复杂路线的手动绕行：与自动路径共用单次图搜索 + 单次 navi 预算 */
  private retryManualDetour(): void {
    const target: MapMarkerData | null = this.routeTarget
    if (target === null || this.routeLoading) {
      return
    }
    this.planRouteForSelected(target, true, true).catch((err: Object): void => {
      loge('manual detour failed: ' + sv(err))
    })
  }

  /**
   * 消费"把相机移到起点"的一次性请求。
   * 只在用户刚确认过新起点时生效，且必须一次性——否则之后每次重算
   * （切模式、加避让点）都会把视野从整条路线上拽回起点，用户看不到路线全貌。
   */
  private async focusOriginIfPending(): Promise<void> {
    if (!this.originFocusPending) {
      return
    }
    this.originFocusPending = false
    const origin: mapCommon.LatLng | null = this.routeOriginOverride
    if (origin === null) {
      return
    }
    // 起点已是底图坐标（确认时对齐过），moveCameraTo 对 GCJ02 原样使用
    const moved: boolean = await this.engine.moveCameraTo(
      { latitude: origin.latitude, longitude: origin.longitude, coord: CoordSystem.GCJ02 },
      ROUTE_ORIGIN_FOCUS_ZOOM)
    if (!moved) {
      logw('focus origin camera failed')
    }
  }

  /**
   * 规避重规划的基准方案候选顺序：最快方案优先，其次按"在拍点位数少的优先、
   * 时长短的优先"排其它备选方案。
   */
  private async pickAvoidBases(pool: Array<CameraCandidate>,
    cached?: Map<RoutePlanItem, RouteCameraSummary>): Promise<Array<RoutePlanItem>> {
    return await pickAvoidBases(this.routeItems, pool, cached)
  }

  /** 路线面板：切换主选方案（重画折线 + 重新比对 + 视野适配） */
  private onSelectRoute(index: number): void {
    if (index < 0 || index >= this.routeItems.length || index === this.routeSelectedIndex) {
      return
    }
    const planSeq: number = ++this.routePlanSeq
    this.routeSelectedIndex = index
    const route: RoutePlanItem = this.routeItems[index]
    // 一次扫描同时给出"还剩几处"和命中点位：文案与成功标记都从它派生，
    // 不再为了一句文案把同一条路线重扫一遍（点击响应时延直接吃这段）。
    const summary: RouteCameraSummary = RouteService.summarizeRoute(route, this.routeCameraPool)
    this.routeResultText = describeSelectedRouteByCount(route, summary.count)
    this.routeResultOk = summary.count === 0
    this.applyRouteSelection(true, planSeq).catch((err: Object): void => {
      loge('apply route selection threw: ' + sv(err))
    })
  }

  /** 规避成功文案：区分"原本就干净"和"绕行后才干净"，不说没发生的事 */
  private describeAvoidSuccess(spec: RouteModeSpec, outcome: AvoidPlanOutcome): string {
    return describeAvoidSuccess(spec, outcome)
  }

  /** 当前所选方案的结论文案（避免横幅停留在上一轮的规避结果上） */
  private describeSelectedRoute(index: number): string {
    return describeSelectedRoute(this.routeItems, index, this.routeCameraPool)
  }

  // ==============================
  // 应用内导航（沿已规划路线跟踪进度）
  // ==============================

  /**
   * 开始应用内导航：用当前选中方案画导航描线，启动定位跟踪循环。
   * 路线起终点、摄像头池此前都已对齐到底图坐标系，这里只等定位点对齐。
   *
   * 【一定会给反馈】每条失败分支都弹提示 + 打日志；正常路径也弹"导航已开始"。
   * 之前"点了没反应"就是因为状态在弹面板前被清空/异常吞掉，用户看不到任何信息。
   */
  private async startNav(): Promise<void> {
    // 应用内导航门槛：能走到这里说明路线已算出，但用户可能刚退出登录，
    // 登录态要在"真正开跑"这一刻再确认一次，不能只依赖规划时的检查。
    if (!requireLoginForNavi(false)) {
      this.showToast(LOGIN_TIP_NAVI, true)
      return
    }
    await startNavFlow(this)
  }

  /** 结束导航（backToRoute=true 时回到路线面板，false 时只停跟踪） */
  stopNav(backToRoute: boolean): void {
    stopNavTracking(this, backToRoute)
    this.navDrawnM = -1
  }

  /** 一次定位 + 进度刷新（定时器与首次启动共用） */
  private async navTick(): Promise<void> {
    await navTickFlow(this, this.navSessionSeq)
  }

  /** 退出路线模式：清折线、清面板状态 */
  closeRouteMode(): void {
    closeRouteMode(this)
    this.editingText = ''
  }

  /**
   * 切换进京证持证状态。
   *
   * 【分两种情况】
   *   ① 还没有任何规划结果（面板刚打开、用户还没点"开始规划"，且未在规划中）：
   *      只切状态、丢弃点位池，**不提示**——用户本来就没规划过，
   *      让他"重新规划"是无中生有的打扰。
   *   ② 已有规划结果（含失败结果、或正在规划中、或已在待重新规划态）：
   *      证类型决定"哪些执法点位参与比对"，池子范围变了，旧路线是拿旧池子
   *      算出来的——继续显示"无拍摄点/途经 N 个"会误导用户。比如从"未办理"
   *      切到"六环外"，六环外点位被剔除，旧结论可能从"有风险"变成看起来"很安全"，
   *      但实际路线根本没按新口径重新规划过。所以清空旧结果与折线，并置
   *      routeStale = true，让面板底部切到「重新规划」按钮等待用户触发。
   */
  onSelectPermitStatus(status: string): void {
    if (status === this.permitStatus) {
      return
    }
    permitStatusService.setStatus(status)
    // 点位池必须丢弃：下次规划按新状态重建
    this.routeCameraPool = []
    const wasLoading: boolean = this.routeLoading
    const hadResult: boolean = wasLoading || this.routeStale
      || this.routeItems.length > 0 || this.routeMessage !== '' || this.routeResultText !== ''
    if (!hadResult) {
      // 还没规划过：静默切换，不弹"请重新规划"
      return
    }
    if (wasLoading) {
      // 取消正在进行的旧规划，避免旧池子/旧结果迟到回写
      ++this.routePlanSeq
      this.routeLoading = false
      this.planStageText = ''
    }
    this.routeItems = []
    this.routeSelectedIndex = 0
    this.routeCameras = []
    this.routeFailedClusters = []
    this.routeMessage = ''
    this.routeResultText = ''
    this.routeResultOk = false
    this.routeManualDetourAvailable = false
    this.routeSearchNote = ''
    this.routeAwaitingConfirm = false
    this.routeStale = true
    this.engine.clearRouteLines()
    this.engine.clearAvoidFailureCircles()
    this.showToast('进京证状态已改为「' + permitStatusSpec(status).label
      + '」，请重新规划路线', false)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 【地图铺满全屏，顶栏是浮层】
      //
      // 【为什么必须这么做：冷启动整屏花屏】
      // 曾把地图改成"顶栏占布局高度、地图用 layoutWeight(1) 吃剩余空间"，
      // 结构变成 Stack → Column → Stack → MapComponent。layoutWeight 的语义是
      // "父级量完之后再分配剩余权重的空间"，也就是说 MapComponent 首帧拿到的
      // 尺寸是测量过程中的中间值，不是最终值。原生地图画布（XComponent surface）
      // 在首帧按那个中间尺寸建了一次，随后被 layoutWeight 撑开，surface 与控件
      // 尺寸就对不上了——表现是冷启动后整屏花屏，且只有重建控件才恢复，
      // 所以一直不消失。
      //
      // 现在回到"MapComponent 是根 Stack 直接子节点 + height('100%')"：
      // 根 Stack 尺寸由页面决定，首帧就是确定的整屏，surface 一次建对。
      // 这也是文件头第 1 条结构约束的原始意图——中间夹的容器层越少越安全。
      //
      // 【顶栏盖住的那条怎么办】顶栏浮在地图上、带底色到 92% 再淡出，
      // 视觉上等价于"地图从顶栏下方开始"，而地图的实际尺寸不受影响。
      // 双击输入框第二下穿透到地图的问题，由下方搜索展开时的捕获层解决
      // （见 searchExpanded 分支），不需要顶栏在布局里让位。
      if (this.mapAlive) {
        MapComponent({
          mapOptions: this.mapOptions,
          mapCallback: this.onMapCallback
        })
          .width('100%')
          .height('100%')
      }

      // 【搜索展开时的"点空白收起"捕获层】
      // 搜索框展开后，用户点地图任意位置都该先收起搜索，而不是直接落在地图上
      // 拖图/弹地点卡。这层只在地图之上、顶栏之下（同 zIndex 时按插入顺序，
      // 顶栏在它后面插入所以压着它），点它就收起搜索并顺手折叠搜索框，
      // 用户不用去找「取消」。
      //
      // 【双击穿透也由它兜住】搜索框只消费第一下点击，第二下会继续往下命中
      // 到地图，就是一级缩放。展开态这一层铺满地图区，第二下落到它身上被消费掉，
      // 不再传给 MapComponent。
      //
      // 【为什么不做成让地图自己也响应点击】MapComponent 是原生层，它内部的
      // 点击回调（onMapClick）要等 SDK 消息回来，且和拖拽/双击缩放混在一起，
      // 收起搜索的时机和动作都不受控；盖一层是同步的，行为最确定。
      if (this.searchExpanded) {
        // no-feedback: 全屏透明捕获层，缩放在视觉上不可见，加按压态没有意义
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.collapseSearch()
          })
      }

      // 状态角标、缩放按钮、加载/失败态（随地图一起铺满）
      //
      // 【必须显式给 zIndex】MapComponent 内部除了地图画面，还自带一个铺满全屏、
      // clickable=true 的容器（地图上的"我的位置"按钮等）。它会参与根 Stack 的命中测试，
      // 而兄弟节点的默认 zIndex 全是 0，实测结果是：地图画面上那些"浮在上面的按钮"
      // 看起来能看见、实际点击被地图吃掉（点缩放按钮没反应，点地图任意位置却会弹地点卡）。
      // 给浮层逐层加 zIndex，把它们真正提到地图之上。
      this.MapOverlay()

      // 顶部浮层：搜索/筛选。整体压在地图上，半透明过渡到底图。
      // 【必须排在捕获层之后】两者同为默认层时按插入顺序比较，顶栏后插入
      // 才能在展开态压住捕获层、正常接住输入框的点击。
      this.TopBar()

      // 信息图例：改到底部悬浮，内容过长时横向滚动。
      // 【路线面板打开时让位】图例卡片锚定在页面底部，会与路线面板抢同一块屏幕下沿。
      // 规划期间图例没有参考意义，整个不挂载。
      if (!this.routePanelVisible) {
        this.BottomLegendBar()
      }

      // 路线面板浮层：贴屏幕底部，层高于图例与地图浮层、低于信息卡与 toast
      if (this.routePanelVisible) {
        this.RoutePanelLayer()
      }

      // 标记信息卡：必须排在色标卡之后、且层级更高（Z_MARKER_CARD > Z_TOPBAR），
      // 否则底部"路线 / 导航"按钮会被色标卡压住（详见 Z_MARKER_CARD 注释）
      // 同理必须高于路线面板：路线模式下长按地图弹出的选点卡，否则整块落在面板背后。
      if (this.selectedMarker !== null) {
        this.MarkerInfoCardLayer()
      }

      // 全屏实景图：排在信息卡之后、层级更高，点缩略图后整屏看图
      if (this.shotViewerVisible) {
        this.ShotViewerLayer()
      }

      // 【层级约束】导航面板同样必须挂在页面根 Stack（全屏）下：它的 build() 用
      // Stack 撑满父容器再底部对齐，挂在地图区里只能撑满被压缩的地图区，
      // 面板底部被裁——"结束导航""用花瓣地图导航"点不到，看起来像没进导航页。
      NavPanel({
        visible: this.navActive,
        arrived: this.navArrived,
        remainM: this.navRemainM,
        remainS: this.navRemainS,
        traveledM: this.navTraveledM,
        totalM: this.navTotalM,
        offRoute: this.navOffRoute,
        locating: this.navLocating,
        warnMessage: this.navWarn,
        destinationName: this.routeDestinationName,
        nextCamera: this.navNextCamera,
        onStop: (): void => {
          this.stopNav(true)
        },
        onPetalNavi: (): void => {
          // 与应用内导航面板底部同一行为：带起终点交给花瓣地图，
          // 同时停掉应用内跟踪，避免两边同时报"还在导航"。
          // 必须传 true：进导航时 routePanelVisible 已被收起，只停跟踪不还原的话，
          // 用户从花瓣地图返回后既不在导航态、也没有路线面板，只能重新规划。
          this.stopNav(true)
          this.navigateToByRoute()
        }
      })
        .zIndex(Z_PANEL)

      // 路线面板已移到地图 Column 内作为布局元素（见 1581 行后），
      // 不再作为浮层挂在根 Stack，避免挡住地图手势。

      // 轻提示压在所有面板之上（含路线面板）：规划/导航的即时反馈不能被面板挡住
      // Toast 只在真正弹出来时才挂载。
      // 原来无条件挂载 + opacity(0)：不可见但仍在命中测试里，而且 zIndex 最高，
      // 直接盖住顶栏一大片（实测点顶栏的筛选 chip 没反应就是它拦的）。
      if (this.toastVisible) {
        // 根 Stack 是 TopStart 对齐，Toast 必须自己再包一层底部对齐，
        // 否则 margin(bottom) 会把它顶到屏幕顶部、压在品牌栏和搜索框上。
        Stack({ alignContent: Alignment.Bottom }) {
          ToastTip({
            message: this.toastMessage,
            visible: this.toastVisible,
            isError: this.toastIsError
          })
            .margin({ bottom: 200 })
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
        .zIndex(Z_TOAST)
      }

      // 首次使用提示卡：讲清"规划失败可以自己加途经点，走通的路线下次会被参考"。
      //
      // 【层级夹在中间】压过路线面板与底部色标卡（否则一开局就被挡住），
      // 但低于 Toast——它是操作建议，不是即时反馈，不该抢 Toast 的位置。
      // 【底部让位 LEGEND_BAR_RESERVED】与标记信息卡同一口径：卡片屁股停在
      // 色标卡上沿之上，不压在色标和"我的位置"圆钮上。
      //
      // 【不用"铺满整页 + Transparent"的常规浮层写法】那样写点击会穿透：
      // 外层 Transparent 会让兄弟节点（地图）一起进入命中测试，实测点卡片正文
      // 会同时选中底下的地点、弹出「地图地点」卡。也不用 align——align 调的是
      // 容器内的内容对齐，不改变元素自身位置（实测卡片直接掉到屏幕顶部）。
      // 改成 position 锚底：元素只有卡片自身高度，命中区域就只有这张卡片，
      // 卡片之外的地图照常能拖能点。
      // 【路线面板打开时让位】两者都贴在屏幕底部，面板一开就压住它的
      // "开始规划"按钮。提示本身是"还没开始用路线功能"时才需要看的话，
      // 用户已经开了面板就说明用上了，让开即可（"已看过"在弹出时就写进
      // Preferences，重启不会再回来）。
      // 顶部常驻公告条：贴在搜索栏下方，限行/缩放按钮会自动让它（见 topReserved）。
      // 路线面板展开时收起——面板占到下半屏，公告条的"常驻"没必要跟面板抢注意力。
      if (!this.routePanelVisible) {
        this.NoticeBar()
      }
      // 公告详情弹窗：点整条打开，覆盖一切
      this.NoticeDetailDialog()

      if (this.startupNoticeVisible && !this.routePanelVisible) {
        Column() {
          StartupNoticeCard({
            addedCount: this.noticeAddedCount,
            removedCount: this.noticeRemovedCount,
            addedNames: this.noticeAddedNames,
            showOnboarding: this.noticeShowOnboarding,
            onDismiss: (): void => {
              this.dismissStartupNotice()
            }
          })
        }
        .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING })
        .position({ left: 0, right: 0, bottom: LEGEND_BAR_RESERVED })
        .zIndex(Z_TOAST - 1)
      }

      // 今日尾号限行不再单独挂一层：它归到 MapOverlay 的左上角第一行，
      // 与管理员态的视野角标并排（见 MapOverlay 的 topRow 说明）。
    }
    .width('100%')
    .height('100%')
    // 【底部让开导航栏】Index.ets 里 BottomNavigation 是浮在 Tabs 之上的，
    // 而 Tabs 撑满整页，所以本页坐标系是"整屏到底"。这里统一留出导航栏高度：
    //   1. 地图自带的"回到当前位置"按钮由 SDK 固定在控件右下角，
    //      没有提供位置接口（只有 setMyLocationControlsEnabled 开关），
    //      只能靠缩小地图控件的可用高度把它顶上去；
    //   2. BottomLegendBar 贴底对齐，也需要这段让位。
    // 用根 Stack 的 padding 而不是给 MapComponent 加 margin：
    // 子节点 height('100%') 拿到的是"父级扣完 padding 的确定尺寸"，
    // 首帧就稳定，不会重新引入之前查过的"尺寸不确定"问题。
    .padding({ bottom: BOTTOM_NAV_RESERVED })
    .backgroundColor(COLOR_PAGE_BACKGROUND)
    // 评论半模态。挂在根节点上由系统托管：软键盘避让、下滑关闭、遮罩
    // 都由框架处理，比自己在 Stack 里拼一层浮层可靠得多。
    // 【为什么用 $$】用户下滑关闭时状态要回写，否则下次点入口打不开。
    .bindSheet($$this.commentSheetVisible, this.CommentSheet(), {
      height: SheetSize.MEDIUM,
      dragBar: true,
      showClose: false,
      onDisappear: (): void => {
        this.commentSheetVisible = false
      }
    })
  }

  /**
   * 顶部栏：搜索 + 筛选（+ 管理员入口）。
   *
   * 【占位而不是浮层】这栏占据布局高度，地图从它下方开始铺，两者不再重叠。
   * 之前是浮在地图上的一层，双击输入框时第二下会穿透到地图触发缩放，
   * 只能再叠一层遮罩去挡，而遮罩又把那一片的拖动一起挡住了。
   *
   * 【高度由内容撑开】不写死高度：状态栏 + 上内边距 8 + 控件 40 + 下内边距 6，
   * 换机型（状态栏高度不同）也不会压到地图或露出空隙。
   *
   * 【渐变底保留】色条底部渐隐到地图色，和地图交界处不会出现一条硬边。
   * 因为两者已经不重叠，这里渐变的作用只剩视觉过渡。
   *
   * 【不再有品牌标题行】"京行""北京交通信息地图"两行字原本压在地图最上沿，
   * 既占视野又和搜索框抢注意力，应用名在桌面图标和关于页里已经足够。
   * 原来挂在品牌行右侧的"解析"入口改为与搜索区同行右对齐。
   */
  @Builder
  TopBar() {
    Column() {
      Row({ space: 6 }) {
        // 搜索区：折叠态是胶囊，点开才展开成输入框
        Row() {
          SearchBar({
            placeholder: '搜索道路、区域或点位',
            text: this.searchText,
            historyItems: this.searchHistoryItems,
            showHistory: this.searchHistoryVisible,
            iconOnly: true,
            expanded: this.searchExpanded,
            onExpandedChange: (expanded: boolean) => {
              this.searchExpanded = expanded
              // 【展开即加载历史】searchHistoryItems 初值是空数组，只有输入变化、
              // 增删历史时才会刷新。展开搜索框时若不一并加载，面板拿到的永远是空列表，
              // 表现为"点开搜索框什么也没有，必须先打几个字才突然冒出历史"。
              if (expanded) {
                this.refreshSearchHistory()
              }
            },
            // 【改 Panel 类型】历史面板在 SearchBar 里是根 Column 的直接子项，
            // 会把根 Column 一起撑高。搜索区在 Row 里靠 layoutWeight(1) 分配宽度，
            // 而 layoutWeight 的分配基准是交叉轴尺寸（这里就是高度）——根 Column 一被
            // 面板撑高，它分到的宽度就跟着按比例缩水，面板再按 width('100%') 铺开时
            // 只能拿到那点缩水后的宽度，于是左右各露一截底下的顶栏渐变，像镶了黑边。
            // 改成 overlay 后不属于布局子节点，面板浮在框下方、按搜索区原有宽度定位，
            // 边框与输入框严格对齐，同时面板收起/弹出也不再顶动下面的地图。
            panelAsOverlay: true,
            onHistoryVisibleChange: (visible: boolean) => {
              this.searchHistoryVisible = visible
            },
            onTextChange: (value: string) => {
              this.onSearchTextChange(value)
            },
            onSubmit: (keyword: string) => {
              this.onSearchSubmit(keyword)
            },
            onPickHistory: (item: SearchHistoryItem) => {
              this.onPickSearchHistory(item)
            },
            onRemoveHistory: (key: string) => {
              this.onRemoveSearchHistory(key)
            },
            onClearHistory: () => {
              this.onClearSearchHistory()
            },
            onClearText: () => {
              // 清空输入不算搜索，只是收起结果
              dismissSelectedMarkerState(this)
              this.refreshSearchHistory()
            }
          })
        }
        // 折叠态按内容收缩（只剩胶囊宽度），展开态才把右侧全部吃掉
        .layoutWeight(this.searchExpanded ? 1 : 0)

        // 【搜索与筛选同一行】折叠态下筛选 chips 与搜索胶囊并排。
        // 展开态必须让出去：输入框需要整行宽度，硬挤四个 chip 只会把输入区压到
        // 只剩百来 vp，连"搜索道路"四个字都放不下。此时 chip 由搜索历史面板
        // 接管注意力，收起一行用户不会失去上下文。
        if (!this.searchExpanded) {
          // 筛选 chips：与胶囊同高同圆角，紧跟在搜索右侧。
          // 单独成组件（选中态也归它自己），点击只重建这一行，不带动整页 build()。
          CameraFilterChips({
            onSelect: (filter: CameraFilterKind) => {
              this.onCameraFilter(filter)
            }
          })
            .layoutWeight(1)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      // 【展开态不给实底】早先为了让输入框坐在页面色上写了实底，但这层底比
      // 下面的地图亮一截：信息卡的暗化层压在它之上也压不暗（实底本身就是
      // 不透明的页面色），卡片弹出后顶栏留下一条亮带。
      // 现在渐变在 0.92 处还是满色，输入框周围本来就是页面色，实底冗余，删掉。
      // 只让这一行里的实际控件吃点击，空白处不吃
      .hitTestBehavior(HitTestMode.Transparent)
      // 顶部留 8：胶囊不能贴到状态栏下沿。实测状态栏区到 131px（约 33vp），
      // 胶囊上沿只差 6px 时会被状态栏的深色压住上边框，看起来像被裁掉一截。
      .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 8, bottom: 6 })
      // 【渐变底挂在这一行上，不挂外层 Column】
      // 外层 Column 的高度会被 SearchBar 内部展开的历史面板一起撑高，
      // 渐变如果挂在外层，就会顺着面板的两侧一起往下延伸，面板左右各露一条
      // 顶栏色的竖边——看起来像给面板镶了黑框。挂到这一行后，渐变只覆盖
      // 搜索栏本身，面板完全浮在它下方，背景由面板自己那张白卡负责。
      //
      // 淡出点必须晚于控件下沿（控件底边落在 (8+40)/(8+40+6) ≈ 89%），
      // 否则 chips 下半截会压在过渡带上和地图路名糊在一起。
      //
      // 【淡出色的 RGB 必须等于页面底色，只能变 alpha】这里原先写的是
      // `#B3101923` → `#00101923`（深色主题的页面底色）。浅色模式下页面底色是
      // `#F4F6F9`，于是渐变从浅灰直接掉到近黑再透明——顶栏下沿就是一条黑线
      // （实测 y=229~230 整行亮度掉到 91/255，上下各约 5px 渐变）。
      // 不能改成 `#00000000`：RGB 会一起插值到黑，同样出灰带。
      // 只能"同 RGB、只降 alpha"，所以颜色走资源、浅深两套各自取值。
      .linearGradient({
        angle: 180,
        colors: [
          [COLOR_PAGE_BACKGROUND, 0.0],
          [COLOR_PAGE_BACKGROUND, 0.92],
          [$r('app.color.page_background_fade'), 0.97],
          [$r('app.color.page_background_fade_end'), 1.0]
        ]
      })
    }
    .width('100%')
    // 必须显式提层：地图自带的可点击容器会抢走浮层的点击（详见 Z_TOPBAR 注释）
    .zIndex(Z_TOPBAR)
  }

  /**
   * 底部浮层：色标图例悬浮在地图下沿。
   *
   * 【色标与操作分开】色标是只读说明，按钮是可点操作，性质不同：
   * 混在一块卡片里，卡片只能按最宽的内容撑开，色标被拉得很稀，
   * 用户也分不清哪行是"看"的、哪行是"点"的。
   * 现在各自一块卡片，中间留空让出地图——底部区域本来就该尽量透出路面。
   *
   * 仍然只让子元素吃点击，避免挡住地图底部区域的拖动与缩放。
   */
  /**
   * 路线面板浮层：贴在屏幕底部，作为根 Stack 的浮层挂载。
   *
   * 【为什么必须是浮层而不是布局子项】它早先是承载层 Column 的普通子项、
   * 紧跟地图，高度只能写百分比 maxHeight。但测量阶段父容器给不出确定高度，
   * 百分比解析不出有效约束，面板反复塌成 0 高——底部导航按钮全部消失。
   * 浮层 + 绝对 vp 高度彻底绕开这个测量依赖，行为可预期。
   *
   * 【也别把它塞回地图的 Column】那正是冷启动整屏花屏的成因：地图一旦
   * 变成 layoutWeight(1)，首帧尺寸就不再确定，原生 surface 会按中间尺寸建错。
   * 见 build() 顶部关于花屏的说明。
   *
   * 外层撑满但 hitTestBehavior(Transparent)：只有面板本体吃点击，
   * 上方空白区域照常拖动地图、长按加途经点。
   */
  @Builder
  RoutePanelLayer() {
    // 单列布局：面板贴底 + 上方空白让触摸穿透到地图
    // 关键：把 Transparent 放在 Column 自身，让 Column 内的"非面板区域"穿透；
    // RoutePanel 自身有 backgroundColor + clip，命中测试自动按 Block 处理，
    // 不会被父级 Transparent 穿透（ArkUI 命中规则：有背景的组件按 Block 处理）。
    Column() {
      RoutePanel({
        visible: this.routePanelVisible,
        loading: this.routeLoading,
        planStageText: this.planStageText,
        awaitingConfirm: this.routeAwaitingConfirm,
        stale: this.routeStale,
        originLabel: this.routeOriginLabel,
        destinationName: this.routeDestinationName,
        editingEnd: this.editingEnd,
        editingText: this.editingText,
        editSuggestions: this.editSuggestions,
        canEditEndpoints: !this.navActive,
        onEditEndpoint: (which: string): void => {
          this.onEditEndpoint(which)
        },
        onEditTextChange: (text: string): void => {
          this.onEditTextChange(text)
        },
        onCancelEdit: (): void => {
          this.onCancelEdit()
        },
        onConfirmEndpoint: (which: string, text: string): void => {
          this.onConfirmEndpoint(which, text).catch((err: Object): void => {
            loge('confirm endpoint threw: ' + sv(err))
            this.routeLoading = false
            this.showToast('修改起终点失败，请重试', true)
          })
        },
        onUseMyLocation: (): void => {
          this.onUseMyLocation()
        },
        onSwapEndpoints: (): void => {
          swapRouteEndpoints(this).catch((err: Object): void => {
            loge('swap endpoints threw: ' + sv(err))
            this.showToast('调换起终点失败，请重试', true)
          })
        },
        viaWaypoints: this.routeViaWaypoints,
        onRemoveViaWaypoint: (index: number): void => {
          this.removeRouteViaWaypoint(index)
        },
        avoidPoints: this.routeAvoidPoints,
        onRemoveAvoidPoint: (index: number): void => {
          this.removeRouteAvoidPoint(index)
        },
        routes: this.routeItems,
        selectedIndex: this.routeSelectedIndex,
        matchedCameras: this.routeCameras,
        message: this.routeMessage,
        resultText: this.routeResultText,
        resultOk: this.routeResultOk,
        manualDetourAvailable: this.routeManualDetourAvailable,
        searchNote: this.routeSearchNote,
        routeFavorited: this.routeFavorited,
        onFavoriteRoute: (): void => {
          this.favoriteCurrentRoute()
        },
        permitStatus: this.permitStatus,
        onSelectPermit: (status: string): void => {
          this.onSelectPermitStatus(status)
        },
        onSelectRoute: (index: number): void => {
          this.onSelectRoute(index)
        },
        onStartPlan: (): void => {
          // 面板底部「开始规划」按钮：真正发起算路。
          // target 已在 prepareRoutePlanningState 里写入 routeTarget，这里复用它即可。
          // keepOrigin 必须为 true：等待确认期间用户长按加的途经点、手改的起点
          // 都在状态里，keepOrigin=false 会在 prepareRoutePlanningState 里把它们
          // 清空再规划——路线不经过途经点就是这么来的。
          this.planRouteForSelected(undefined, true).catch((err: Object): void => {
            loge('start plan threw: ' + sv(err))
          })
        },
        onRetryDetour: (): void => {
          this.retryManualDetour()
        },
        onStartNavi: (): void => {
          // 点击瞬间就给一次反馈：即便后续定位/画线要等，用户也知道点到了
          logi('nav button tapped')
          this.startNav().catch((err: Object): void => {
            loge('start nav threw: ' + sv(err))
            this.showToast('开始导航失败：' + sv(err), true)
            // 面板可能已被 startNav 收起，异常时补回，否则用户看到的是空白地图
            if (!this.navActive && this.routeItems.length > 0) {
              this.routePanelVisible = true
            }
          })
        },
        onPetalNavi: (): void => {
          // 拉起花瓣地图 = 离开本应用：先停掉应用内导航，避免回来时两边都在跟踪。
          // 传 true 把路线面板还原出来，否则回来就是一张没有路线信息的空地图。
          this.stopNav(true)
          this.navigateToByRoute()
        },
        onClose: (): void => {
          this.closeRouteMode()
        }
      })
    }
    .width('100%')
    .height('100%')
    // 内容贴底：面板坐落在屏幕下沿，不随内容多少上下浮动
    .justifyContent(FlexAlign.End)
    // 【必须显式给 zIndex，否则面板永远点不到】
    // MapComponent 内部自带一个铺满全屏、clickable=true 的容器（见本文件 2079 行注释），
    // 兄弟节点默认 zIndex=0 时，命中测试会被它抢走——面板看起来浮在上面，
    // 但所有点击/滑动都落到地图上（用户实测：面板上完全点不到、滑动地图跟手）。
    // 与 MapOverlay(10) / TopBar(20) / MarkerCard(25) 同一套层级体系，面板取 30。
    //
    // 【关于"设 zIndex 会花屏"】旧注释担心全屏透明层被提升为独立合成层导致首帧花屏。
    // 但那是以"面板不可交互"为代价换来的——面板点不到是更严重的问题。
    // 若真机复现花屏，改为"容器只占面板高度 + position 贴底"的写法，不要退回不设 zIndex。
    .zIndex(Z_PANEL)
    // 【为什么是 None 而不是 Transparent】
    //   None       = 本节点不参与命中测试，但子节点正常参与 → 空白区穿透到地图，
    //                面板本体（子节点）照常接点击。这正是"贴底浮层"要的语义。
    //   Transparent = 本节点与子节点都参与，且事件继续传给下层兄弟节点（地图），
    //                 结果是在面板上滑动时地图也会跟着动。
    .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  BottomLegendBar() {
    // 外层撑满整页只负责把两块卡片顶到底部，自身不画东西、也不吃点击。
    Column() {
      if (this.legendCollapsed) {
        // ---------- 收起态：右下角一颗小胶囊，点它展开 ----------
        // 放在"我的位置"按钮左侧（同样让位），不压住地图自带的圆钮。
        Row() {
          Blank()
          Row({ space: 4 }) {
            Circle().width(6).height(6).fill(COLOR_CAMERA_INNER_PERMIT)
            Circle().width(6).height(6).fill(COLOR_CAMERA_PEAK_HOURS)
            Circle().width(6).height(6).fill(COLOR_CAMERA_STOPPED)
            Circle().width(6).height(6).fill(COLOR_CAMERA_OUTER_PERMIT)
            Text('图例')
              .fontSize(TEXT_NAV)
              .fontColor(COLOR_BORDER_TEXT)
              .margin({ left: 2 })
          }
          .padding({ left: 10, right: 10, top: 7, bottom: 7 })
          .backgroundColor(COLOR_SCRIM_NAV)
          .borderRadius(SIZE_CARD_RADIUS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
          .onClick((): void => {
            this.legendCollapsed = false
          })
        }
        .width('100%')
        .padding({ right: MAP_LOCATE_BTN_RESERVED })
      } else {
        Row({ space: 8 }) {
          // ---------- 色标卡（只读） ----------
          Column() {
            // 色标 2×2：四类点位颜色说明
            Flex({ wrap: FlexWrap.Wrap }) {
              this.LegendDot(COLOR_CAMERA_INNER_PERMIT, '六环内证')
              this.LegendDot(COLOR_CAMERA_PEAK_HOURS, '高峰期限行')
              this.LegendDot(COLOR_CAMERA_STOPPED, '停拍个例')
              this.LegendDot(COLOR_CAMERA_OUTER_PERMIT, '六环外区域')
            }
            .width(LEGEND_CARD_WIDTH)
          }
          // 色标卡上下各 6，与操作卡的上下 6 对齐，两块卡片视觉上等高
          .padding({ left: 10, right: 10, top: 6, bottom: 3 })
          .backgroundColor(COLOR_SCRIM_NAV)
          .borderRadius(SIZE_CARD_RADIUS)
          // 色标是纯展示，不该被当成可点的块
          .hitTestBehavior(HitTestMode.None)

          Blank()
        }
        .width('100%')
        .alignItems(VerticalAlign.Bottom)
        // 让开地图控件自带的"我的位置"按钮（固定在右下角，实测 [1145,2330][1280,2465]，
        // 画在地图内部、层级压不住）。不让位的话那个圆钮的半透明底会从卡片下沿透出来，
        // 看着像漏了个洞，点卡片右端也容易误触成地图定位。
        .padding({ right: MAP_LOCATE_BTN_RESERVED })
      }
    }
    // 底部只留 8：卡片本身已有内边距，再大就会贴着底部导航栏
    .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: 8 })
    // 铺满整页高度只为了把卡片顶到底部；不写 width('100%')，
    // 让 padding 先在父级算好可用宽度，否则卡片会超出左右边距。
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.End)
    .hitTestBehavior(HitTestMode.Transparent)
    .zIndex(Z_TOPBAR)
  }

  /** 色标项：一个彩色圆点 + 一行说明，固定半宽在两列网格里排 */
  @Builder
  LegendDot(color: string, label: string) {
    Row() {
      Text('●')
        .fontColor(color)
        .fontSize(TEXT_DOT)
        .margin({ right: 4 })

      // 【不许截断】说明文字是"这个颜色代表什么"的唯一解释，被切掉尾字就失去意义。
      // 半宽格子本来就紧，系统字号放大后更容易溢出，所以给字号一个可收缩区间：
      // 放不下时先缩字号（最低 9），而不是裁字。
      Text(label)
        .fontSize(TEXT_NAV)
        .maxLines(1)
        .minFontSize(9)
        .maxFontSize(TEXT_NAV)
        .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
        .fontColor(COLOR_BORDER_TEXT)
    }
    .width('50%')
    .margin({ bottom: 3 })
  }

  /**
   * 顶部常驻公告条：贴在搜索栏下方、限行上方，通栏。
   *
   * 【为什么通栏】公告是运营喊话，要一眼看见；半宽条会跟右侧缩放按钮抢位置，
   * 还得让出缺口，看着像没对齐。
   *
   * 【热区】关闭按钮 40×40（UX 检测下限），条本身整条可点开详情。
   * 【冒泡】关闭按钮在条内，点击会冒泡到条的 onClick——用 guard 吞掉，
   * 否则关完立刻又弹出详情。不用 stopPropagation，那个 API 在不同版本行为不一。
   */
  @Builder
  NoticeBar() {
    if (this.noticeBarItems.length > 0) {
      Row() {
        Stack({ alignContent: Alignment.Center }) {
          // 可见底色块：比布局容器矮，缩小视觉上下留白（见 NOTICE_BAR_VISUAL_HEIGHT）
          Row()
            .width('100%')
            .height(NOTICE_BAR_VISUAL_HEIGHT)
            .backgroundColor(COLOR_PAGE_BACKGROUND)
            .borderRadius(6)
            .hitTestBehavior(HitTestMode.Transparent)

          Row() {
            Text('公告')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(Color.White)
              .backgroundColor(COLOR_ACCENT)
              .borderRadius(3)
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })

            Text(this.noticeBarText())
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_PRIMARY)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .margin({ left: 6 })

            if (this.noticeBarItems.length > 1) {
              Text((this.noticeBarIndex + 1) + '/' + this.noticeBarItems.length)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_MUTED)
                .margin({ left: 6 })
            }

            Text('✕')
              .fontSize(TEXT_BODY)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width(40)
              .height(40)
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.92 })
              .onClick((): void => {
                this.noticeBarCloseGuard = true
                this.onNoticeBarClose()
              })
          }
          .width('100%')
          .height(NOTICE_BAR_HEIGHT)
          .padding({ left: 12, right: 4 })
        }
        .width('100%')
        .height(NOTICE_BAR_HEIGHT)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
        .onClick((): void => {
          // 关闭按钮点过就吞掉这次冒泡，别再弹详情
          const guard: boolean = this.noticeBarCloseGuard
          this.noticeBarCloseGuard = false
          if (guard) {
            return
          }
          this.onNoticeBarOpen()
        })
      }
      .width('100%')
      .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING })
      .margin({ top: TOP_BAR_RESERVED + NOTICE_BAR_GAP })
      .zIndex(Z_NOTICE_BAR)
    }
  }

  /**
   * 公告详情弹窗：点整条打开。条子只够放一行字，长公告的正文在这里看全。
   */
  @Builder
  NoticeDetailDialog() {
    if (this.noticeBarDetail !== null) {
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#66000000')
          // no-feedback: 全屏半透明遮罩，点空白收起弹窗不需要缩放反馈
          .onClick((): void => {
            this.onNoticeDetailClose()
          })
        Column() {
          Text(this.detailTitle())
            .fontSize(TEXT_BODY)
            .fontWeight(FontWeight.Medium)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.detailContent())
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(8)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ top: 10 })
          Text('知道了')
            .fontSize(TEXT_BODY)
            .fontColor(Color.White)
            .backgroundColor(COLOR_ACCENT)
            .borderRadius(6)
            .constraintSize({ minHeight: 40 })
            .padding({ left: 28, right: 28, top: 9, bottom: 9 })
            .textAlign(TextAlign.Center)
            .margin({ top: 16 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
            .onClick((): void => {
              this.onNoticeDetailClose()
            })
        }
        .width('78%')
        .padding({ left: 18, right: 18, top: 20, bottom: 18 })
        .backgroundColor(COLOR_PAGE_BACKGROUND)
        .borderRadius(12)
        .alignItems(HorizontalAlign.Start)
        // no-feedback: 弹窗本体拦截遮罩点击，非可交互按钮
        .onClick((): void => {
          // 挡住遮罩：点卡片本体不关弹窗，只有「知道了」和遮罩能关
        })
      }
      .width('100%')
      .height('100%')
      .position({ left: 0, right: 0, top: 0, bottom: 0 })
      .zIndex(Z_TOAST + 1)
    }
  }

  /** 地图浮层：状态角标、缩放按钮、加载/失败态 */
  @Builder
  MapOverlay() {
    // 用 TopStart 对齐：角标必须贴左。原来用 TopEnd 时所有子项都往右顶，
    // 角标一旦收窄宽度就会被推到屏幕右侧、盖在路名上（实测）。
    Stack({ alignContent: Alignment.TopStart }) {
      // 左上角：今日限行提示。
      //
      // 【为什么让它们并排】地图左上角是全屏里最"空"的一块，两样都是看一眼就走的
      // 小信息，各占一行会把地图竖向切开两条。并排的关键是**顶对齐**：提示只有一行字、
      // 角标是三行色块，居中会浮在色块中间显得悬空，顶对齐后两者的上沿齐平，
      // 视觉上就是"一行角标 + 一行限行"。
      //
      // 【不写 space（间距）】Row 的 space 在某个子项不渲染时仍会留白，
      // 会凭空多出 8vp 左边距，贴不齐左沿。间距改为给提示补左边距。
      Row() {
        // 路线面板打开时不挂"今日限行"提示：面板展开档（85% 屏高）会顶到这一行附近，
        // 起点行被它压在下面（面板 Column 没显式 zIndex，Z_TRAFFIC_RULE=12 反而更高）。
        // 规划期间用户在看路线，不需要看限行；关掉面板后再回到它原本的位置。
        if (!this.routePanelVisible
          && (this.trafficRuleState === TrafficRuleState.LIMITED
            || this.trafficRuleState === TrafficRuleState.FREE)) {
          TrafficRuleTip({
            numbers: this.trafficRuleNumbers,
            week: this.trafficRuleWeek
          })
            // 顶对齐：提示只有一行字，跟着角标第一块色块的上沿走
            .margin({ top: this.topReserved() + ZOOM_BUTTON_EXTRA_TOP })
        }
      }
      .alignItems(VerticalAlign.Top)
      .padding({ left: TRAFFIC_RULE_INSET })
      // 这一行是纯展示，不吃触摸：点在提示/角标上照样能拖动地图
      .hitTestBehavior(HitTestMode.Transparent)
      .zIndex(Z_TRAFFIC_RULE)

      // 右侧缩放按钮单独包一层右对齐 Stack：
      // 外层已改成 TopStart（为了让角标贴左），Stack 的子节点不能各自 alignSelf，
      // 只能再嵌一层 TopEnd，两层各管一侧，互不干扰。
      // 右侧缩放按钮单独包一层右对齐 Stack：
      // 外层已改成 TopStart（为了让角标贴左），Stack 的子节点不能各自 alignSelf，
      // 只能再嵌一层 TopEnd，两层各管一侧，互不干扰。
      //
      // 【历史面板展开时整对收起】这两颗按钮的 zIndex 来自 MapOverlay（Z_OVERLAY=10），
      // 而顶栏与历史面板挂在承载层 Column 里（根 Stack 的 z=0 子节点）——
      // 面板浮在按钮之上，会把 +/− 整个盖住，看着像按钮凭空消失；
      // 反过来把承载层提到 Z_OVERLAY 之上也不行：那层装的是地图画布，
      // 原生层盖过去会把整块浮层吞掉（实测 +/− 彻底不见）。
      // 面板本来就要占住屏幕右上这一片，索性在它展开期间把按钮摘掉，
      // 面板收起后自动回来，比让一半按钮露在面板边缘更干净。
      //
      // 【路线面板打开时也收起】路线面板从屏幕底部向上延伸，展开档（85% 屏高）会盖到
      // 右侧缩放按钮所在位置；缩放按钮的 zIndex 生效后会反过来压住面板右侧的
      // "修改"按钮。路线规划期间缩放操作本就极少用到，索性一并摘掉。
      if (!this.searchHistoryVisible && !this.routePanelVisible) {
        Stack({ alignContent: Alignment.TopEnd }) {
          Column() {
            Text('+')
              .fontSize(SIZE_ICON)
              .fontColor(this.mapReady === MapReadyState.READY ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
              .width(40)
              .height(40)
              .textAlign(TextAlign.Center)
              .backgroundColor(COLOR_CARD_BACKGROUND)
              .borderRadius(8)
              .opacity(0.94)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.onZoomIn()
              })

            Text('−')
              .fontSize(SIZE_ICON)
              .fontColor(this.mapReady === MapReadyState.READY ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
              .width(40)
              .height(40)
              .textAlign(TextAlign.Center)
              .backgroundColor(COLOR_CARD_BACKGROUND)
              .borderRadius(8)
              .opacity(0.94)
              .margin({ top: 8 })
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.onZoomOut()
              })

            // 图层按钮：打开"地图图层"面板切换 Map Kit 自带底图类型
            Text('图层')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.mapReady === MapReadyState.READY ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
              .width(40)
              .height(40)
              .textAlign(TextAlign.Center)
              .backgroundColor(COLOR_CARD_BACKGROUND)
              .borderRadius(8)
              .opacity(0.94)
              .margin({ top: 8 })
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.layerPanelVisible = !this.layerPanelVisible
              })
          }
          .margin({ top: this.topReserved() + ZOOM_BUTTON_EXTRA_TOP, right: 10 })

          // "地图图层"面板：浮在图层按钮正下方（TopEnd 对齐，右侧与按钮齐平）
          if (this.layerPanelVisible) {
            this.MapLayerPanel()
          }
        }
        // 这层只负责把缩放按钮推到右侧，不铺满整页：
        // 铺满 + Transparent 仍会参与命中测试并抢走下层（图例/底栏）的点击，
        // 所以高度收到内容高度 + 顶部让位，宽度保持满宽（否则 TopEnd 无法把按钮推到右边）。
        // 图层面板展开时按它的高度扩容，保证面板落在可命中区域内。
        .width('100%')
        .height(this.topReserved() + ZOOM_BUTTON_EXTRA_TOP
          + (this.layerPanelVisible ? LAYER_PANEL_EXTRA_HEIGHT : 180))
        .hitTestBehavior(HitTestMode.Transparent)
      }

      // 加载态 / 失败态：铺满，盖住地图
      if (this.mapReady !== MapReadyState.READY) {
        Column() {
          Column() {
            if (this.mapReady === MapReadyState.FAILED) {              Text('!')
                .fontSize(TEXT_BODY)
                .fontColor(COLOR_STATUS_ERROR)
                .width(26)
                .height(26)
                .textAlign(TextAlign.Center)
                .borderRadius(13)
                .border({ width: 1.5, color: COLOR_STATUS_ERROR })

              Text('地图暂时无法显示')
                .fontSize(TEXT_BODY)
                .fontColor(COLOR_TEXT_PRIMARY)
                .fontWeight(FontWeight.Medium)
                .margin({ top: 10 })

              Text(this.mapFailDetail)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_MUTED)
                .textAlign(TextAlign.Center)
                .margin({ top: 6 })
                .padding({ left: 24, right: 24 })

              Text('重试')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_ACCENT)
                .padding({ left: 22, right: 22, top: 8, bottom: 8 })
                .borderRadius(SIZE_BUTTON_RADIUS)
                .border({ width: 1, color: COLOR_ACCENT })
                .margin({ top: 14 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .onClick(() => {
                  this.reloadMap()
                })
            } else {
              LoadingProgress()
                .width(28)
                .height(28)
                .color(COLOR_ACCENT)

              Text('地图加载中')
                .fontSize(TEXT_BODY)
                .fontColor(COLOR_TEXT_SECONDARY)
                .margin({ top: 10 })
            }
          }
          .width('84%')
          .padding({ top: 20, bottom: 20, left: 16, right: 16 })
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_CARD_RADIUS)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      }

      // 标记点信息卡已从这里拆到独立一层（MarkerInfoCardLayer），
      // 原因见 Z_MARKER_CARD 注释：它和底部色标卡重叠，需要比色标卡更高的层级。
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
    .zIndex(Z_OVERLAY)
  }

  /**
   * "地图图层"面板：切换 Map Kit 自带底图类型（标准 / 地形 / 卫星 / 混合）。
   * 浮在右侧图层按钮正下方（TopEnd 对齐容器里靠 margin 定位）；
   * 选中即生效并收起，点地图空白处也会收起（onMapClick）。
   */
  @Builder
  MapLayerPanel() {
    Column() {
      Text('地图图层')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .maxLines(1)
        .alignSelf(ItemAlign.Start)

      // 2×2 选项：与顶栏筛选 chips 同一套选中配色，选中态一眼可辨
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(MAP_TYPE_OPTIONS, (option: MapTypeOption) => {
          Text(option.label)
            .fontSize(TEXT_CHIP_TIGHT)
            .fontColor(this.mapType === option.type ? COLOR_TEXT_BRAND_BUTTON : COLOR_TEXT_SECONDARY)
            .backgroundColor(this.mapType === option.type ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .textAlign(TextAlign.Center)
            .width('48%')
            // 可点选项同样受"点击热区 ≥40vp"约束
            .height(SIZE_ICON_TOUCH)
            .maxLines(1)
            .margin({ bottom: 6 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              this.onSelectMapType(option.type)
            })
        }, (option: MapTypeOption) => option.label)
      }
      .width('100%')
      .margin({ top: 8 })

      Text('卫星图仅支持中国区域')
        .fontSize(TEXT_NAV)
        .fontColor(COLOR_TEXT_MUTED)
        .maxLines(1)
        .margin({ top: 2 })

      // 分隔线：底图类型与路况开关两类能力分界
      Divider()
        .color(COLOR_DIVIDER)
        .margin({ top: 8, bottom: 8 })

      // 实时路况开关（Map Kit 自带路况图层，默认开启）
      // 开关本体 40×22，热区按 40vp 给：整行接点击，开关自己不参与命中测试。
      Row() {
        Text('实时路况')
          .fontSize(TEXT_CHIP_TIGHT)
          .fontColor(COLOR_TEXT_SECONDARY)
          .maxLines(1)

        Blank()

        Row() {
          Toggle({ type: ToggleType.Switch, isOn: this.trafficOn })
            .selectedColor(COLOR_ACCENT)
            .width(40)
            .height(22)
            .hitTestBehavior(HitTestMode.None)
        }
        .height(SIZE_ICON_TOUCH)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height(SIZE_ICON_TOUCH)
      .alignItems(VerticalAlign.Center)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        this.onToggleTraffic(!this.trafficOn)
      })
    }
    .width(152)
    .padding({ left: 10, right: 10, top: 10, bottom: 8 })
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .opacity(0.96)
    .margin({ top: this.layerPanelTop(), right: 10 })
  }

  /**
   * 标记点信息卡层：从地图底部弹出（2.5.3 点击识别 + 2.5.4 信息展示）。
   *
   * 单独成层的原因是层级：卡片底部的"路线 / 导航"按钮行与底部色标卡几何重叠，
   * 挂在 Z_OVERLAY 里会被色标卡（Z_TOPBAR）盖住并吃掉点击。
   *
   * 【还要让出色标卡的高度】只提层级不够——两个浮层上下叠着，色标仍然糊在按钮上。
   * 所以卡片容器底部留出 LEGEND_BAR_RESERVED，让卡片屁股停在色标卡上沿之上，
   * 形成"信息卡在上、色标卡在下"两个独立区块，互不遮挡。
   *
   * 【暗化层与卡片分家】那个 padding 只该作用在卡片上。早先暗化层和卡片同在
   * 一个带 padding 的 Stack 里，于是屏底那 62vp 完全没被压暗；色标卡又在暗化层
   * 上面，也不会被压暗——结果卡片下方横着一条明显更亮的带子，像两个世界的拼缝。
   * 现在暗化层独立挂在 Z_SCRIM（高于色标卡/缩放按钮），铺满整屏、
   * 覆盖除卡片外的一切浮层；卡片自己留在 Z_MARKER_CARD_TOP。
   */
  @Builder
  MarkerInfoCardLayer() {
    // 【三层结构：拦截层 / 暗化 / 卡片】
    //   1) 拦截层（Z_MODAL_SCRIM）：全屏 Block，专门吃掉卡片外的一切触摸。
    //      它必须是"除卡片外最高的层"，否则底部 TabBar、MapOverlay 的定位按钮、
    //      导航面板这些更高的兄弟节点会继续接住触摸——实测症状就是卡片弹出后
    //      整页冻住：✕ 点不动、顶栏点不开、点地图空白也关不掉（详见常量注释）。
    //   2) 暗化（Z_SCRIM）：全屏纯视觉，吃掉除卡片外所有浮层的亮度。
    //   3) 卡片（Z_MARKER_CARD_TOP）：只占卡片自身大小，正常可点。
    //
    // 【历史坑，别再改回去】
    //   1. 别把拦截层改成 Transparent——卡片外拖动会直传 MapComponent；
    //   2. 别为了"只占卡片高度"去掉 .height('100%')——Stack 的 Bottom 对齐
    //      失去参照系，卡片会跑到屏幕顶部而不是底部；
    //   3. 别把卡片和拦截层放回同一个 zIndex。同层下命中测试按兄弟顺序走，
    //      而卡片之外那些更高的层照样吃触摸，问题会以"点不动"的形式复现；
    //   4. 别把暗化层塞回卡片的 Stack——底部 padding 会把暗化一起截短。
    Stack({ alignContent: Alignment.TopStart }) {
      // 卡片底下的暗化：让用户一眼看出"现在是在看这张卡"。
      // 纯视觉，必须去掉命中测试，否则它会把卡片自己的按钮挡掉。
      // 不给 width/height 就等于铺满父 Stack（整屏），底部不留任何缺口。
      //
      // 【别用带 alpha 的色值】COLOR_SCRIM_LIGHT ('#66000000') 直接当 backgroundColor
      // 在这个 Stack 里实测画不出来——整屏地图一个像素都没变暗（截图采样全是
      // 原始灰白 147,147,147）。改成"实黑 + opacity"绕开色值 alpha 通道的解析差异，
      // 暗化强度仍然等价于 40% 黑。
      // 【也别"顺手"换成 Color.Black】这里是故意写 hex 字面量：Color 枚举在本层
      // 会和 opacity 一起参与混合，实测暗化不足；换之前请重新截图采样验证。
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#000000')
        .opacity(Z_SCRIM_OPACITY)
        .hitTestBehavior(HitTestMode.None)
        .zIndex(Z_SCRIM)

      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .hitTestBehavior(HitTestMode.Block)
        .zIndex(Z_MODAL_SCRIM)

      Stack({ alignContent: Alignment.Bottom }) {
        MarkerInfoCard({
          data: this.selectedMarker!,
          compact: this.selectedMarkerCompact,
          placeOnly: this.selectedMarkerPlaceOnly,
          placeAddress: this.selectedMarkerAddress,
          placeRegion: this.selectedMarkerRegion,
          placeStreet: this.selectedMarkerStreet,
          placeRoad: this.selectedMarkerRoad,
          placeDistanceM: this.selectedMarkerDistanceM,
          placeFavorite: this.selectedMarkerFavorited,
          hasShot: this.selectedMarkerHasShot,
          commentCount: this.commentCount,
          commentEnabled: this.remoteConfigVersion >= 0 && remoteConfigService.isCommentEnabled(),
          // 路线面板打开时，底图要素/长按选点卡切换成"路线选点"形态：
          // 隐藏"路线/收藏"，改出「设为起点/终点/途经点/避让点」四个动作
          routePickMode: this.routePanelVisible,
          onSetRouteOrigin: (): void => {
            this.onCardSetRouteOrigin()
          },
          onSetRouteDestination: (): void => {
            this.onCardSetRouteDestination()
          },
          onAddRouteViaWaypoint: (): void => {
            this.onCardAddViaWaypoint()
          },
          onAddRouteAvoidPoint: (): void => {
            this.onCardAddAvoidPoint()
          },
          onToggleFavorite: () => {
            this.togglePlaceFavorite().catch((err: Object): void => {
              loge('toggle place favorite threw: ' + sv(err))
            })
          },
          onNavigate: () => {
            this.navigateToSelected()
          },
          onPlanRoute: () => {
            // 只打开路线面板、填入起终点，不立刻算路——是否发起由面板底部
            // 「开始规划」按钮决定（点击后才会调 planRouteForSelected）。
            const target: MapMarkerData | null = this.selectedMarker
            if (target === null || !this.ensureRouteLogin()) {
              return
            }
            // 【先取地址】prepareRoutePlanningState 会 dismiss 选点卡，
            // 把 selectedMarkerRoad / selectedMarkerAddress 一起清空，
            // 之后就只能拿到「长按位置」这种占位名。
            const destLabel: string = this.routeLabelFor(target)
            this.stopNav(false)
            prepareRoutePlanningState(this, target, false, destLabel)
            // 起点是"当前位置"时把它翻成具体道路名（异步，回来再写面板）
            this.refreshCurrentOriginLabel()
          },
          onOpenShot: () => {
            this.openShotViewer()
          },
          onFeedback: () => {
            this.onCardFeedback()
          },
          onOpenComments: () => {
            this.openComments()
          },
          onClose: () => {
            dismissSelectedMarkerState(this)
          }
        })
      }
      .width('100%')
      // 必须撑满：Stack 的 Bottom 对齐以容器为参照，容器一缩卡片就跑到顶部（见上方注释）。
      .height('100%')
      // 让底部色标卡：色标卡内容高约 46vp + 上下 6/3 内边距 + 底部 8 外边距 ≈ 60，
      // 再留 8 的呼吸，取 62。不让位的话卡片按钮行会正好压在色标卡上。
      //
      // 【路线模式不用让位】路线面板打开时色标卡整个不挂载（见 build 里的
      // `if (!this.routePanelVisible)`），再留 62vp 会在屏底露出一条被暗化的
      // 面板残影。此时卡片本来就在面板之上，贴底 8vp 即可。
      .padding({ bottom: this.routePanelVisible ? 8 : LEGEND_BAR_RESERVED })
      // 只让卡片自己吃触摸：暗化与拦截各由上面两层负责，这层不能跟着一起拦。
      .hitTestBehavior(HitTestMode.Transparent)
      .zIndex(Z_MARKER_CARD_TOP)
    }
    .width('100%')
    .height('100%')
    .zIndex(Z_MARKER_CARD)
  }

  /**
   * 全屏实景图查看层。
   *
   * 层级高于信息卡：大图要看全屏，不能被卡片压住一角。
   * 黑色实底是刻意的——看照片时周围一圈地图只会分散注意力，
   * 这也是主流看图交互的默认做法。点任意处或右上角 ✕ 关闭。
   */
  @Builder
  ShotViewerLayer() {
    // 【用 Column 而不是 Stack】三个元素要稳定分成上/中/下三段：
    // 关闭按钮在右上、图片占满中间、点位名贴底。Stack 的对齐是统一作用于
    // 所有子节点的，单靠 margin 拼位置换个屏幕尺寸就散架。
    Column() {
      // 顶栏：只有右上角关闭按钮
      Row() {
        Blank()

        Text('✕')
          .fontSize(SIZE_ICON)
          .fontColor(Color.White)
          .width(SIZE_ICON_TOUCH)
          .height(SIZE_ICON_TOUCH)
          .textAlign(TextAlign.Center)
          .backgroundColor(COLOR_SCRIM_LIGHT)
          .borderRadius(SIZE_ICON_TOUCH / 2)
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .onClick(() => {
            this.closeShotViewer()
          })
      }
      .width('100%')
      .padding({ top: 44, right: 16 })

      // 图片区：占满中间剩余空间，整体可点关闭
      Column() {
        if (this.shotViewerPixel !== undefined) {
          Image(this.shotViewerPixel)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        } else if (this.shotViewerEmpty) {
          // 确实没有图：说清楚，别让用户以为加载卡住了
          Column({ space: 8 }) {
            Text('该点位暂无实景图')
              .fontSize(TEXT_BODY)
              .fontColor(Color.White)
              .opacity(0.85)
            Text('实景图由运营核实后上传')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(Color.White)
              .opacity(0.55)
          }
          .justifyContent(FlexAlign.Center)
        } else {
          // 下载/解码中：给个文字态，不能是一片纯黑让人以为卡死
          Text('正在加载实景图…')
            .fontSize(TEXT_BODY)
            .fontColor(Color.White)
            .opacity(0.7)
        }
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      // no-feedback: 整块实景图区域点哪都关闭，缩放图片本身会很怪
      .onClick(() => {
        this.closeShotViewer()
      })

      // 底部：点位名 + 评论入口。
      //
      // 【评论入口为什么放在这儿】用户看实景图时最想知道的正是"别人说这根杆子
      // 现在什么情况"。退回卡片再点评论多一步，而且卡片可能已经被关掉了。
      // 评论不区分"点位评论 / 实景图评论"，这里打开的就是同一份列表。
      Column({ space: 10 }) {
        Text(this.shotViewerTitle)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(Color.White)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor(COLOR_SCRIM_LIGHT)
          .borderRadius(SIZE_BUTTON_RADIUS)

        if (this.selectedMarker !== null && this.selectedMarker.pointKey !== undefined
          && this.selectedMarker.pointKey !== '') {
          Text(this.commentCount > 0 ? '查看评论 ' + this.commentCount : '查看评论')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(Color.White)
            .padding({ left: 16, right: 16, top: 8, bottom: 8 })
            .backgroundColor(COLOR_SCRIM_LIGHT)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              this.openComments()
            })
        }
      }
      .alignItems(HorizontalAlign.Center)
      .margin({ bottom: 28, left: 16, right: 16 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
    .zIndex(Z_SHOT_VIEWER)
  }

  /**
   * 点位评论半模态。
   *
   * 版式（自上而下）：标题 + 关闭 / 列表（占满中间）/ 错误提示 + 输入行。
   *
   * 【为什么用半模态而不是独立页】评论是"就地看着这个点位说句话"的轻交互，
   * 跳走会丢地图上下文，用户看完评论还得回来重新找点位。半模态贴着底边升起，
   * 关掉之后地图状态原样还在。
   *
   * 【为什么列表区用 List 而不是 Column + Scroll】评论可能几十条，
   * List 的复用能省掉大量节点创建；Column 一次性铺完在低端机上会明显卡顿。
   */
  @Builder
  CommentSheet() {
    Column() {
      Row({ space: 6 }) {
        Text('点位评论')
          .fontSize(TEXT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor(COLOR_TEXT_PRIMARY)

        if (this.commentCount > 0) {
          Text(String(this.commentCount))
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_TEXT_MUTED)
        }

        Blank()

        Text('✕')
          .fontSize(SIZE_ICON)
          .fontColor(COLOR_TEXT_MUTED)
          .width(SIZE_ICON_TOUCH)
          .height(SIZE_ICON_TOUCH)
          .textAlign(TextAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .onClick(() => {
            this.commentSheetVisible = false
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 2, bottom: 10 })

      if (this.commentLoading && this.comments.length === 0) {
        Text('正在加载…')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 36 })
      } else if (this.comments.length === 0) {
        Column({ space: 6 }) {
          Text('还没有人评论')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
          Text('说点你知道的，帮到下一个人')
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_TEXT_MUTED)
        }
        .width('100%')
        .padding({ top: 36 })
      } else {
        List({ space: 14 }) {
          ForEach(this.comments, (item: CommentItem) => {
            ListItem() {
              this.CommentRow(item)
            }
          }, (item: CommentItem) => String(item.id))

          if (this.commentHasMore || this.commentLoadingMore) {
            ListItem() {
              Text(this.commentLoadingMore ? '加载中…' : '上拉加载更多')
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
                .textAlign(TextAlign.Center)
                .padding({ top: 6, bottom: 10 })
            }
          }
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 16, right: 16 })
        .scrollBar(BarState.Off)
        // 评论少于一屏时也能拉出回弹：边界反馈是上架 UX 检测项
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        // 滑到底自动续一页。用 id 游标，新评论插进来也不会重复或漏条
        .onReachEnd(() => {
          this.loadMoreComments()
        })
      }

      Column({ space: 6 }) {
        if (this.commentError !== '') {
          Text(this.commentError)
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_STATUS_ERROR)
            .width('100%')
        }

        Row({ space: 8 }) {
          // text 用 $$ 双向绑定：发送成功后把 commentText 置空，输入框才会真的清掉
          TextInput({ text: $$this.commentText, placeholder: '说说这个点位的实际情况…' })
            .layoutWeight(1)
            .fontSize(TEXT_CAPTION_SMALL)
            .maxLength(remoteConfigService.get().comment.maxLen)
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)

          Text(this.commentSending ? '发送中' : '发送')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(Color.White)
            .padding({ left: 14, right: 14, top: 8, bottom: 8 })
            .borderRadius(SIZE_BUTTON_RADIUS)
            .backgroundColor(this.commentSending ? COLOR_TEXT_MUTED : COLOR_ACCENT)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              this.submitComment()
            })
        }
        .width('100%')

        Text('请只谈这个点位的情况，勿发广告、辱骂或无关内容')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
          .width('100%')
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    }
    .width('100%')
    .height('100%')
  }

  /** 单条评论：昵称 + 时间 + 正文 + 举报 */
  @Builder
  CommentRow(item: CommentItem) {
    Column({ space: 4 }) {
      Row({ space: 6 }) {
        Text(item.nickname)
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_SECONDARY)

        // 只有作者本人能看到自己那条待审的，所以要明确标出来，
        // 否则用户会以为"发出去了但别人看不到"是 bug
        if (item.status === 'pending') {
          Text('审核中')
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_STATUS_WARNING)
            .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            .borderRadius(4)
            .border({ width: 0.5, color: COLOR_STATUS_WARNING })
        }

        Blank()

        Text(formatCommentTime(item.createdMs))
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
      }
      .width('100%')

      Text(item.content)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(item.status === 'pending' ? COLOR_TEXT_SECONDARY : COLOR_TEXT_PRIMARY)
        .width('100%')

      // 待审的评论别人还看不到，举报它没有意义
      if (item.status !== 'pending') {
        Text('举报')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.reportComment(item)
          })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
