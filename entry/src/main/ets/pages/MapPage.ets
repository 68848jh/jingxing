/**
 * 京行地图 - 地图首页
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
 *     支持"加标记"（地图中心动态添加）、"刷新"（重拉数据源）两种动态管理入口；
 *     支持摄像头类别筛选（全部展示 / 仅进京证 / 仅高峰期 / 仅六环内），
 *     筛选只作用于数据源点位，用户手动添加的自定义点位不受影响；
 *     监控点位按 A/B/C/D 分类着色（红：六环内进京证 / 橙：高峰期限行 /
 *     灰：停拍或个例 / 蓝：六环外区域提示），可信度为独立标识；
 *     用户添加的点位（加标记/短信解析）由引擎记住，刷新/筛选后自动补画
 *   - 违法短信解析：粘贴"北京交警"违法告知短信，自动解析告知路段
 *     （如"房山区六环路阎村桥北"），经内置地标库近似定位后标注到地图；
 *     位置为近似值，如实标记"待核实"
 *   - 管理员模式（"我的"页口令开启）：加标记、违法短信解析、编辑标记点、
 *     删除标记点为管理员专属入口，普通用户不渲染；角色为客户端本地认定，
 *     防误触不防破解
 *   - 监控点位与实时路况是常开能力，不做成开关：
 *     原来有"图层"面板提供四项切换，其中"道路基础层""核实状态层"从未接入数据，
 *     另外两项（点位/路况）本就是应用主体内容，关掉等于没有这个应用。
 *     面板移除后这两项在引擎里固定开启。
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
import { display } from '@kit.ArkUI'
import { mapCommon, map, MapComponent, petalMaps } from '@kit.MapKit'
import { AsyncCallback, BusinessError } from '@kit.BasicServicesKit'
import { makeLogger } from '../utils/AppLog'
import { image } from '@kit.ImageKit'
import { SearchBar } from '../components/SearchBar'
import { ToastTip } from '../components/ToastTip'
import { MarkerInfoCard } from '../components/MarkerInfoCard'
import { MarkerEditPanel } from '../components/MarkerEditPanel'
import { SmsParsePanel } from '../components/SmsParsePanel'
import {
  RoutePanel,
  ROUTE_PANEL_MAX_HEIGHT_RATIO
} from '../components/RoutePanel'
import { NavPanel } from '../components/NavPanel'
import {
  BEIJING_CENTER,
  BEIJING_ZOOM,
  MapCommand,
  MapCommandType,
  MapEngine,
  MapPoiHit,
  MapReadyState,
  MapViewState,
  zoomLabel
} from '../map/MapEngine'
import {
  CAMERA_FILTERS,
  CameraFilterKind,
  CameraPointStatus,
  cameraFilterLabel,
  CoordSystem,
  GeoPoint,
  isRegionHint,
  MapMarkerData,
  MapMarkerProvider,
  MarkerFetchResult,
  MarkerKind
} from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import {
  BEIJING_LANDMARKS,
  LandmarkEntry,
  SmsViolationParse,
  extractDirection,
  landmarkPoint,
  maskVehicleInfo,
  parseLocationOnly,
  parseSharedPointText,
  parseViolationSms,
  resolveLandmark
} from '../models/ViolationSmsParser'
import { LocateResult, LocateState, LocationService } from '../services/LocationService'
import {
  placeSearchService,
  PlaceHit,
  PlaceSearchResult,
  PoiDetailName,
  ReverseAddressInfo
} from '../services/PlaceSearchService'
import { FavoriteType, buildFavoriteId } from '../models/FavoriteModel'
import { favoriteService } from '../services/FavoriteService'
import { cameraShotService } from '../services/CameraShotService'
import { formatDistance, haversineMeters } from '../components/MarkerInfoCard'
import { SearchHistoryItem, searchHistoryService } from '../services/SearchHistoryService'
import {
  dismissSelectedMarkerState,
  resetPlaceInfoState
} from './MapSelectionState'
import {
  fillPlaceInfo as fillPlaceInfoAction,
  focusSearchResult as focusSearchResultAction,
  placeDisplayTitle as placeDisplayTitleAction,
  resetPlaceInfo as resetPlaceInfoAction,
  searchPlaceFallback as searchPlaceFallbackAction,
  togglePlaceFavorite as togglePlaceFavoriteAction,
  upgradePoiTitle as upgradePoiTitleAction
} from './MapPlaceActions'
import {
  prepareRoutePlanningState,
  resetRoutePlanState
} from './MapRouteState'
import {
  prepareNavTrackingState,
  resetNavTrackingState
} from './MapNavState'
import {
  closeRouteMode,
  stopNavTracking
} from './MapNavActions'
import {
  applyRouteSelection,
  buildRouteCameraPool,
  describeAvoidSuccess,
  describeClearance,
  describeSelectedRoute,
  pickAvoidBases
} from './MapRouteActions'
import {
  firstCameraAhead,
  navTickFlow,
  startNavFlow
} from './MapNavFlow'
import {
  clearEndpointEditorState,
  hideSearchHistory,
  resetSearchHistory,
  setEndpointEditorState,
  updateSearchHistoryBoard
} from './MapSearchState'
import { bindEngineCallbacks } from './MapEngineBindings'
import {
  prepareMapLifecycle,
  reloadMapLifecycle,
  sendMapCommand,
  teardownMapLifecycle
} from './MapLifecycle'
import {
  cameraJsonService,
  mergedCameraProvider
} from '../services/CameraJsonService'
import {
  AvoidFailedCluster,
  AvoidPlanOutcome,
  CameraCandidate,
  MatchedCamera,
  ROUTE_CAMERA_THRESHOLD_M,
  RoutePlanItem,
  RoutePlanResult,
  RouteService,
  routeService
} from '../services/RouteService'
import { ROLE_ADMIN, ROLE_USER } from '../services/RoleService'
import {
  MODE_NORMAL,
  RouteModeSpec,
  routeModeSpec
} from '../services/RoutePlanModeService'
import { NavProgress, NavService, RouteProjection } from '../services/NavService'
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
  COLOR_PAGE_BACKGROUND,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_BRAND_BUTTON,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_MAP_AREA_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_BRAND_TITLE,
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
 *   控件 32vp + 上下 padding 8/6 = 46。
 * 改动 TopFloatingBar 的内边距/控件高度时要同步调这里。
 */
const TOP_BAR_RESERVED: number = 46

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
 * 色标卡内容宽度（vp）。两列各占 50%，最长一项是"高峰期限行"4 个字，
 * 11 号字约 44vp + 圆点 14vp = 58，取 132 让两列各 66、左右各留 10 内边距，
 * 卡片总宽约 152 —— 刚好贴住内容，不会被拉成一条通栏。
 */
const LEGEND_CARD_WIDTH: number = 132

/**
 * 底部色标卡占用的高度（vp），供其他浮层让位。
 *
 * 实测色标卡 [54,2390][566,2528]：高 138px = 46vp，
 * 加上底部外边距 8（BottomLegendBar 的 padding.bottom），共约 54。
 * 再留 8 的呼吸，取 62 —— 太小会让信息卡按钮压回色标上，太大浪费地图视野。
 */
const LEGEND_BAR_RESERVED: number = 62

/**
 * 层级（zIndex）：地图全屏后所有 UI 都是浮在地图上的兄弟节点，
 * 而 MapComponent 内部自带一个铺满全屏的可点击容器，
 * 默认 zIndex 全是 0 时命中测试会被地图抢走，浮在上面的按钮点了没反应。
 * 数值本身无意义，只要保证「面板 > 顶栏/图例 > 角标 > 地图」的先后顺序。
 */
const Z_OVERLAY: number = 10
/**
 * 搜索框展开时的"地图触摸屏蔽层"。
 *
 * 必须夹在 Z_OVERLAY 与 Z_TOPBAR 之间：压住地图（挡住双击/拖动），
 * 又在搜索框下面（不挡输入、不挡候选面板）。
 */
const Z_SEARCH_MASK: number = 15
const Z_TOPBAR: number = 20
/**
 * 标记信息卡必须单独一层，且高于 Z_TOPBAR。
 *
 * 【为什么不能再挂在 Z_OVERLAY 里】信息卡是从底部弹出的，底部那一排
 * "路线 / 导航"按钮与底部色标卡（Z_TOPBAR）横竖都重叠：实测信息卡
 * [92,1994][1228,2555] 的按钮行在 y 2418~2515，色标卡 [54,2390][566,2528]
 * 正好压在上面，"路线"按钮左半截被整块盖住、点击也被色标卡吃掉。
 * 提到 Z_TOPBAR 之上后，卡片自己让出色标卡的高度（见 MapOverlay 的底部内边距），
 * 两者上下分区不再重叠。
 */
const Z_MARKER_CARD: number = 25
/** 全屏实景图：要在信息卡之上（大图不能被卡片压住一角），但在弹窗面板之下 */
const Z_SHOT_VIEWER: number = 28
/**
 * 卡片弹出的"模态拦截层"：压住除信息卡以外的一切。
 *
 * 【为什么不能和信息卡同层（25）】实测卡片弹出后整个页面冻住——✕ 没反应、
 * 顶栏搜索点不开、点地图空白也关不掉。原因：MarkerInfoCardLayer 是一个
 * 全屏的 Block 层，但它的 zIndex 只比色标卡/顶栏高，比底部 TabBar、
 * MapOverlay（"我的位置"按钮）、以及导航/路线面板（Z_PANEL=30）都低。
 * 这些更上层的组件照样接住触摸，可它们又都在卡片之外、逻辑上"应该被挡住"：
 * 一摸就落进某个更高的层，手指看着点在 ✕ 上，实际点到了底部 TabBar 那一带。
 * 所以模态层必须是"除卡片外最高"的一层，只让卡片本身高过它。
 */
const Z_MODAL_SCRIM: number = 35
/** 信息卡本体：高于拦截层，才能正常点按钮和 ✕ */
const Z_MARKER_CARD_TOP: number = 36
const Z_PANEL: number = 30
const Z_TOAST: number = 40

/** 规划路线前等待摄像头数据文件加载的上限（毫秒）：等不到就用当前已有数据建池，
 *  不阻塞规划（超时后池里可能只有内置点位，日志会如实记录） */
const CAMERA_LOAD_WAIT_MS: number = 3000
/** 等待轮询间隔 */
const CAMERA_LOAD_POLL_MS: number = 100

/** 应用内导航的定位刷新间隔（毫秒）：驾车城区场景 2 秒足够，太密会白耗电 */
const NAV_TICK_MS: number = 2000
/** 导航描线重画的最小进度变化（米）：变化不到这个量就不重建折线 */
const NAV_REDRAW_STEP_M: number = 40

/** 规避重规划最多尝试的基准方案数：每条基准要跑一轮多策略重规划（多次网络请求），
 *  取 3 条（最快 + 2 条备选）在"多给机会"与"不卡界面"之间折中。 */
const AVOID_MAX_BASES: number = 3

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
  @State currentZoom: number = BEIJING_ZOOM
  @State currentCenter: GeoPoint = {
    latitude: BEIJING_CENTER.latitude,
    longitude: BEIJING_CENTER.longitude,
    coord: CoordSystem.GCJ02
  }
  @State locating: boolean = false
  /** 控制地图组件的挂载/卸载，用于失败后的"重载地图" */
  @State mapAlive: boolean = true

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
   * 当前选中摄像头点位的实景图缩略图，undefined 表示还没图。
   * 摄像头卡据此决定显示「上传实景」还是「更新实景 + 图片预览 + 删除图片」。
   *
   * 存 PixelMap 而不是文件路径：Image 组件不认沙箱绝对路径（实测
   * backgroundImage 为 "empty source"），必须先解码。
   */
  @State selectedMarkerShotPixel: image.PixelMap | undefined = undefined

  /**
   * 实景图版本号，每换一次图 +1。
   * 卡片里 shotPixel 是普通属性（PixelMap 过 @Prop 会被深拷成空壳），
   * 只能靠这个数字变化把卡片刷一遍。
   */
  @State selectedMarkerShotVersion: number = 0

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
  /**
   * 最近一次成功定位到的本机位置（WGS84 原始坐标），无定位时为 null。
   * 只用于算"到选中地点的直线距离"这一个数，不参与上图渲染。
   * 存着而不是每次点击都重新定位：定位是几秒级的系统调用，
   * 为了给卡片补一个距离去等它，卡片就得卡住不弹。
   */
  private lastKnownPosition: GeoPoint | null = null
  @State markerCount: number = 0
  private customMarkerSeq: number = 0

  // 摄像头类别筛选（全部展示 / 仅进京证 / 仅高峰期 / 仅六环内）
  @State cameraFilter: CameraFilterKind = CameraFilterKind.ALL

  // 违法短信解析面板
  @State smsPanelVisible: boolean = false
  private smsMarkerSeq: number = 0

  // 管理员角色（"我的"页口令开启后全局生效，控制写操作入口可见性）
  @StorageProp('userRole') userRole: string = ROLE_USER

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

  // 标记点编辑面板（管理员）
  @State editPanelVisible: boolean = false
  @State editingMarker: MapMarkerData | null = null

  // 应用内路线规划（Map Kit navi 驾车规划 + 途经拍摄点比对）
  @State routePanelVisible: boolean = false
  @State routeLoading: boolean = false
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
  private routeOriginOverride: mapCommon.LatLng | null = null
  /**
   * 本轮规划结果横幅（成功/部分失败）。直接显示在路线面板里，不靠 2.6 秒就消失的轻提示：
   * 规避重规划要跑好几秒，提示往往在用户低头看面板前就没了，导致"成功了却以为失败"。
   */
  @State routeResultText: string = ''
  @State routeResultOk: boolean = false
  /** 本次规划的终点（开始导航时用它拉起花瓣地图） */
  private routeTarget: MapMarkerData | null = null
  /** 手改终点生成的虚拟标记序号：id 必须每次唯一，同名地点连改两次不能撞 */
  private endpointSeq: number = 0
  /** 摄像头数据集对齐到底图坐标系后的比对池（一次规划内复用，切换方案不重算） */
  private routeCameraPool: Array<CameraCandidate> = []
  /** 规避失败时仍无法避开的在拍点位簇（地图红圈标出失败位置；空 = 无失败标记） */
  private routeFailedClusters: Array<AvoidFailedCluster> = []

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
  /** 上次成功投影的已行驶弧长（米）：作为防回退基准，也是描线重画的比较基准 */
  private navAnchorM: number = 0
  /** 上次刷新导航描线的已行驶弧长（米）：变化不到阈值就不重画 */
  private navDrawnM: number = -1
  /** 是否已提示过偏航（只在首次偏航时提示一次，避免每轮都弹） */
  private navOffRouteNotified: boolean = false
  /** 到达提示只弹一次 */
  private navArrivedNotified: boolean = false
  private navTimer: number = -1
  /** 导航被手动停止的标志：阻止进行中的异步跟踪继续改状态 */
  private navStopFlag: boolean = false

  // 轻提示
  @State toastVisible: boolean = false
  @State toastMessage: string = ''
  @State toastIsError: boolean = false
  private toastTimer: number = -1

  // 标记点数据源：当前为空实现，不产生任何点位
  private markerProvider: MapMarkerProvider = mergedCameraProvider

  /** 地图内核逻辑。不参与 UI 观察，只负责操作 controller。 */
  private engine: MapEngine = new MapEngine()
  private commandSeq: number = 0

  /**
   * 地图初始化参数。
   *
   * 【引用必须恒定】private 成员，不在 build() 里重建，
   * 保证 MapComponent 每次渲染看到的是同一个对象，不会被判定为"参数变了"而重建。
   * zoomControlsEnabled 关掉 SDK 自带的缩放按钮——右下角那对白色 +/− 与本页
   * 自定义按钮重复且样式突兀，缩放统一由自定义按钮和手势承担。
   *
   * 【底图与花瓣地图保持一致】
   * - minZoom/maxZoom 用 Map Kit 默认值（2~20），不额外收窄缩放范围；
   * - dayNightMode 设为 AUTO，跟随系统深浅色（EntryAbility 已设
   *   COLOR_MODE_NOT_SET 跟随系统，花瓣地图同为跟随系统）；
   * - 手势（旋转/平移/捏合/倾斜）不显式关闭，全部保持默认开启。
   */
  private mapOptions: mapCommon.MapOptions = {
    position: {
      target: BEIJING_CENTER,
      zoom: BEIJING_ZOOM
    },
    minZoom: 2,
    maxZoom: 20,
    zoomControlsEnabled: false,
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
   */
  private selectMarker(data: MapMarkerData, compact: boolean, placeOnly: boolean = false): void {
    if (this.routePanelVisible) {
      this.closeRouteMode()
    }
    this.selectedMarkerCompact = compact
    this.selectedMarkerPlaceOnly = placeOnly
    this.selectedMarker = data
    this.selectedMarkerShotPixel = undefined
    // 摄像头点位：异步加载实景缩略图（解码要点时间，不阻塞卡片弹出）
    if (data.kind === MarkerKind.CAMERA) {
      this.loadCameraShot(data.id)
    }
    if (!placeOnly) {
      // 非底图要素的卡片不显示地址/距离行，清掉上一个 POI 带出来的附加信息避免串味
      this.resetPlaceInfo()
    }
  }

  /**
   * 加载某摄像头点位的实景缩略图。
   * 加载完成时用户可能已经切到别的点位，所以回来要校验 id 仍然是当前选中的那个。
   */
  private loadCameraShot(markerId: string): void {
    cameraShotService.loadThumbnail(markerId)
      .then((pixel: image.PixelMap | undefined): void => {
        if (this.selectedMarker !== null && this.selectedMarker.id === markerId) {
          this.selectedMarkerShotPixel = pixel
          this.selectedMarkerShotVersion = this.selectedMarkerShotVersion + 1
        } else if (pixel !== undefined) {
          // 用户已切走：这份 PixelMap 没人用了，立即释放，避免连续点多个点位攒内存
          pixel.release()
        }
      })
      .catch((err: Object): void => {
        loge('load camera shot threw: ' + sv(err))
      })
  }

  /**
   * 用地点详情把底图 POI 卡标题升级成正式名称。
   *
   * 底图 poiClick 只给标注短名（地铁站是"西单"，不带"地铁站"后缀）；
   * 花瓣地图展示的全称是拿 POI ID 查地点详情（site.searchById）得到的。
   * 这里补齐同一环：详情返回且用户仍停在同一张卡时整体换掉 selectedMarker——
   * MarkerInfoCard 的 data 是 @Prop 深拷贝，只改属性不会同步，必须换对象。
   * 查不到/超时保持短名；markerId 不变，收藏仍按原 POI ID 记。
   */
  private upgradePoiTitle(markerId: string, poiId: string, shortName: string): void {
    upgradePoiTitleAction(this, markerId, poiId, shortName)
  }

  /**
   * 清空底图要素的附加信息。换选一个新 POI 前必须调用，
   * 否则上一个地点的地址/距离会挂到新卡片上（state 不会自动归零）。
   */
  private resetPlaceInfo(): void {
    resetPlaceInfoAction(this)
  }

  /**
   * 补齐底图要素卡片的附加信息：距离（本地算，同步）、收藏态（本地读，同步）、
   * 地址段（网络反查，异步）。
   *
   * 距离与收藏态先落，用户立刻能看全；地址要等一次网络往返，晚到就晚显示，
   * 不阻塞卡片弹出。三者的写入都带 markerId 校验——快速连点两个 POI 时，
   * 前一个的异步结果很可能后到，直接写会串到后一个卡片上。
   */
  private fillPlaceInfo(markerId: string, point: GeoPoint, title: string): void {
    fillPlaceInfoAction(this, markerId, point, title)
  }

  /**
   * 收藏 / 取消收藏当前底图要素。
   *
   * 收藏名用卡片的展示标题（cardTitle 已经把 SDK 内部代号换成「地图地点」），
   * 副标题优先用地址，没有地址就退回坐标——保证收藏列表里每一项都能认出来。
   */
  private async togglePlaceFavorite(): Promise<void> {
    await togglePlaceFavoriteAction(this)
  }

  /**
   * 给当前摄像头点位上传/更新实景图。
   *
   * 流程：拉起系统相册 → 拿到临时 uri → 拷进沙箱（按点位 id 命名）→ 刷新状态。
   * 用户取消选图时 pickImage 返回空串，静默返回，不提示（取消不是错误）。
   */
  /**
   * 打开全屏实景图。
   *
   * 先置可见再解码：全屏层立刻出现（带"加载中"占位），解码几十毫秒后才出图，
   * 比"等图好了再弹层"感觉更快，也不会让用户以为点击没生效。
   */
  private openShotViewer(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null) {
      return
    }
    this.shotViewerTitle = marker.title
    this.shotViewerPixel = undefined
    this.shotViewerVisible = true
    const id: string = marker.id
    cameraShotService.loadPreview(id)
      .then((pixel: image.PixelMap | undefined): void => {
        if (!this.shotViewerVisible) {
          // 用户已关掉：这份图没人用了，立即释放
          if (pixel !== undefined) {
            pixel.release()
          }
          return
        }
        this.shotViewerPixel = pixel
      })
      .catch((err: Object): void => {
        loge('open shot viewer threw: ' + sv(err))
      })
  }

  /** 关闭全屏实景图，顺手释放 PixelMap（大图不释放会一直占着内存） */
  private closeShotViewer(): void {
    this.shotViewerVisible = false
    const pixel: image.PixelMap | undefined = this.shotViewerPixel
    this.shotViewerPixel = undefined
    if (pixel !== undefined) {
      try {
        pixel.release()
      } catch (err) {
        loge('release preview pixel failed: ' + sv(err))
      }
    }
  }

  private async uploadCameraShot(): Promise<void> {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null) {
      return
    }
    const srcUri: string = await cameraShotService.pickImage()
    if (srcUri === '') {
      return
    }
    const context: common.Context = this.getUIContext().getHostContext() as common.Context
    const ok: boolean = await cameraShotService.saveShot(context, marker.id, srcUri)
    if (!ok) {
      this.showToast('图片保存失败，请重试', true)
      return
    }
    // 先清掉旧图，让卡片立刻回到"无图"（否则换图时新旧图会短暂并存）
    this.selectedMarkerShotPixel = undefined
    this.selectedMarkerShotVersion = this.selectedMarkerShotVersion + 1
    // 再解码新图。文件已经换过，必须重新解，Image 拿的是 PixelMap 引用不是路径
    this.loadCameraShot(marker.id)
    this.showToast('实景图已保存', false)
  }

  /** 删除当前摄像头点位的实景图 */
  private async removeCameraShot(): Promise<void> {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null) {
      return
    }
    const ok: boolean = await cameraShotService.removeShot(marker.id)
    if (ok) {
      this.selectedMarkerShotPixel = undefined
      this.selectedMarkerShotVersion = this.selectedMarkerShotVersion + 1
      this.showToast('实景图已删除', false)
    } else {
      this.showToast('删除失败，请重试', true)
    }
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
    this.bindEngineCallbacks()
    const appContext: common.Context = this.getUIContext().getHostContext() as common.Context
    prepareMapLifecycle(this, appContext)
  }

  aboutToDisappear(): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
      this.toastTimer = -1
    }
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
      // 没有在展示的路线：只同步记录，等下次规划自然用新模式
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

  private showToast(message: string, isError: boolean): void {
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
   * 申请权限 → 拿当前位置 → 开启 Map Kit 蓝色定位点图层 → 移动相机到当前位置。
   * 任何失败都如实提示，但不阻塞地图使用。
   */
  private async autoLocate(): Promise<void> {
    if (this.locating) {
      return
    }
    this.locating = true
    try {
      const context = this.getUIContext().getHostContext() as common.Context
      const result: LocateResult = await LocationService.getCurrentLocation(context)
      if (result.state !== LocateState.SUCCESS || result.position === undefined) {
        logi('auto locate failed: ' + result.state)
        this.showToast(result.message, true)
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
   * 切换摄像头类别筛选：重新渲染点位。
   * 筛选会重建全部点位标记，先收起信息卡避免引用已被筛掉的标记。
   */
  private onCameraFilter(filter: CameraFilterKind): void {
    if (this.cameraFilter === filter) {
      return
    }
    this.cameraFilter = filter
    this.selectedMarker = null
    this.engine.setCameraFilter(filter)
  }

  /**
   * 动态添加标记：在当前地图中心画一个自定义点位。
   * 地图未就绪时如实提示，不假装添加成功。
   */
  private onAddMarker(): void {
    if (!this.engine.isReady()) {
      this.showToast('地图尚未就绪，暂时无法添加标记', true)
      return
    }
    this.customMarkerSeq += 1
    const seq: number = this.customMarkerSeq
    const data: MapMarkerData = {
      id: 'custom-' + seq,
      title: '自定义点位 ' + seq,
      subtitle: '手工添加',
      position: {
        latitude: this.currentCenter.latitude,
        longitude: this.currentCenter.longitude,
        coord: CoordSystem.GCJ02
      },
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.PENDING,
      description: '在当前地图中心手动添加的标记点',
      sourceLabel: '用户手动添加',
      updatedAt: Date.now()
    }
    this.engine.addMarkerData(data).then((ok: boolean): void => {
      if (ok) {
        this.selectMarker(data, false)
        this.showToast('已添加标记', false)
      } else {
        this.showToast('添加标记失败，请重试', true)
      }
    }).catch((err: BusinessError): void => {
      loge('addMarker unexpected: ' + sv(err))
      this.showToast('添加标记失败，请重试', true)
    })
  }

  private onZoomIn(): void {
    this.sendCommand(MapCommandType.ZOOM_IN)
  }

  private onZoomOut(): void {
    this.sendCommand(MapCommandType.ZOOM_OUT)
  }

  /**
   * 刷新搜索历史候选。
   * 输入为空 → 空列表（不弹历史）；有输入 → 匹配项（前缀优先）。
   * 由输入变化与增删历史时调用。
   */
  private refreshSearchHistory(): void {
    updateSearchHistoryBoard(this, searchHistoryService.suggest(this.searchText))
  }

  /**
   * 输入变化：历史候选跟着变（父页面不需要感知输入内容，只用来过滤历史）。
   *
   * 面板只在这个函数里"显式打开"：清空输入时明确关掉，而不是留着一个空面板。
   * 聚焦搜索框本身不弹历史（见 SearchBar.onFocus），避免一进搜索就糊一屏历史。
   */
  private onSearchTextChange(value: string): void {
    const items: SearchHistoryItem[] = searchHistoryService.suggest(value)
    updateSearchHistoryBoard(this, items)
  }

  /** 点选一条历史：立即按该词搜索 */
  private onPickSearchHistory(item: SearchHistoryItem): void {
    hideSearchHistory(this)
    this.onSearchSubmit(item.text)
  }

  /** 删除单条历史 */
  private onRemoveSearchHistory(key: string): void {
    searchHistoryService.remove(key).then((): void => {
      this.refreshSearchHistory()
    }).catch((err: Object): void => {
      loge('remove search history failed: ' + sv(err))
    })
  }

  /** 清空全部历史 */
  private onClearSearchHistory(): void {
    searchHistoryService.clear().then((): void => {
      resetSearchHistory(this)
    }).catch((err: Object): void => {
      loge('clear search history failed: ' + sv(err))
    })
  }

  /**
   * 搜索提交：三级查找。
   * 1) 内置点位数据集（监控/检查站）→ 弹信息卡并移动相机；
   * 2) 内置地标库 → 移动相机；
   * 3) Map Kit 地点检索（site.searchByText）兜底 → 支持任意地点输入，
   *    这是地图应用的默认搜索能力，不再局限于内置数据；
   * 未命中如实提示。空关键字视为清空：收起信息卡，不提示。
   */
  private onSearchSubmit(keyword: string): void {
    const kw: string = keyword.trim()
    if (kw.length === 0) {
      this.selectedMarker = null
      return
    }
    // 有实际搜索动作才记历史：空词、纯空格不算（清空搜索框不该污染历史）
    this.searchHistoryVisible = false
    searchHistoryService.record(kw).then((): void => {
      this.refreshSearchHistory()
    }).catch((err: Object): void => {
      loge('record search history failed: ' + sv(err))
    })
    if (!this.engine.isReady()) {
      this.showToast('地图尚未就绪，暂时无法搜索', true)
      return
    }
    this.markerProvider.fetchMarkers(null, BEIJING_ZOOM)
      .then((result: MarkerFetchResult): void => {
        if (result.available) {
          for (let i = 0; i < result.markers.length; i++) {
            const m: MapMarkerData = result.markers[i]
            if (m.title.indexOf(kw) >= 0 || m.subtitle.indexOf(kw) >= 0) {
              this.selectMarker(m, false)
              this.showToast('已定位点位：' + m.title, false)
              this.focusSearchResult(m.position, 14)
              return
            }
          }
        }
        const lm: LandmarkEntry | null = this.searchLandmarkByKeyword(kw)
        if (lm !== null) {
          this.selectMarker(this.buildLandmarkSearchResult(lm), true)
          this.showToast('已定位地标：' + lm.name, false)
          this.focusSearchResult(landmarkPoint(lm, ''), 13)
          return
        }
        // 内置数据未命中：Map Kit 地点检索兜底（任意地点）
        this.searchPlaceFallback(kw).catch((err: BusinessError): void => {
          loge('place search unexpected: ' + sv(err))
          this.showToast('搜索失败，请重试', true)
        })
      })
      .catch((err: BusinessError): void => {
        loge('search fetch unexpected: ' + sv(err))
        this.showToast('搜索失败，请重试', true)
      })
  }

  /**
   * 地点检索兜底：调用 Map Kit 地点检索查找任意地点。
   * 服务级失败（网络/鉴权）与"没有命中"分开如实提示。
   */
  private async searchPlaceFallback(kw: string): Promise<void> {
    await searchPlaceFallbackAction(this, kw)
  }

  /** 构造地点检索结果的信息卡数据（仅用于展示，不上图、不入点位表） */
  private buildPlaceSearchResult(hit: PlaceHit): MapMarkerData {
    return {
      id: 'poi-' + hit.name,
      title: hit.name,
      subtitle: '地点检索 · ' + (hit.address !== '' ? hit.address : '搜索结果'),
      position: { latitude: hit.latitude, longitude: hit.longitude, coord: CoordSystem.GCJ02 },
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.VERIFIED,
      description: hit.address !== '' ? hit.address : 'Map Kit 地点检索结果',
      sourceLabel: 'Map Kit 地点检索',
      updatedAt: 0
    }
  }

  /**
   * 搜索结果聚焦：高亮靶心标记 + 相机移动。
   * 数据点都画着同款小圆点，光跳转认不出目标；
   * 这里在结果位置叠一个醒目的 24vp 靶心点帮助定位。
   */
  private focusSearchResult(point: GeoPoint, zoom: number): void {
    focusSearchResultAction(this, point, zoom)
  }

  /** 构造地标搜索结果的信息卡数据（仅用于展示，不上图、不入点位表） */
  private buildLandmarkSearchResult(lm: LandmarkEntry): MapMarkerData {
    return {
      id: 'search-' + lm.name,
      title: lm.name,
      subtitle: '搜索结果 · ' + lm.district + (lm.withinSixRing ? ' · 六环内' : ' · 六环外'),
      position: landmarkPoint(lm, ''),
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.PENDING,
      description: '内置地标库整理位置（近似坐标），非精确定位' +
        (lm.captureDirection !== undefined && lm.captureDirection !== ''
          ? '；抓拍方向：' + lm.captureDirection : ''),
      sourceLabel: '内置地标库',
      updatedAt: Date.now()
    }
  }

  /** 在内置地标库中按关键字匹配（双向子串，长名优先） */
  private searchLandmarkByKeyword(kw: string): LandmarkEntry | null {
    let best: LandmarkEntry | null = null
    for (let i = 0; i < BEIJING_LANDMARKS.length; i++) {
      const lm: LandmarkEntry = BEIJING_LANDMARKS[i]
      if (kw.indexOf(lm.name) >= 0 || lm.name.indexOf(kw) >= 0) {
        if (best === null || lm.name.length > best.name.length) {
          best = lm
        }
      }
    }
    return best
  }

  /**
   * 解析违法告知短信、分享点位文本或裸路段文本，在地图标注违法地点：
   * 1. 先按完整短信解析（"…在<路段>，被…记录了『<违法行为>』…"）；
   * 2. 识别不出时按分享点位文本解析
   *    （如"回龙观西大街风雅园三区口 东向西---更新时间：2022/1/19 0:16:19"）；
   * 3. 再识别不出时把整段输入当作告知路段兜底（如"房山区六环路阎村桥北"）；
   * 4. 定位：内置地标库优先（直接锚定地标近似坐标），
   *    未命中时调用 Map Kit 地点检索兜底，并尽量向道路就近贴合
   *    （摄像头在道路上，路侧 POI 锚点贴合到其门前道路范围内）。
   *
   * 【能力边界】两种定位都是近似定位，不是精确定位；
   * 点位如实标记"待核实"，来源注明定位方式。
   * 地标库与地点检索均未命中时如实提示，绝不编坐标。
   */
  private onSmsSubmit(raw: string): void {
    this.smsPanelVisible = false
    if (raw.trim().length === 0) {
      this.showToast('请先粘贴短信内容或输入路段', true)
      return
    }
    if (!this.engine.isReady()) {
      this.showToast('地图尚未就绪，暂时无法标注', true)
      return
    }

    let parse: SmsViolationParse | null = parseViolationSms(raw)
    const isFullSms: boolean = parse !== null
    if (parse === null) {
      parse = parseSharedPointText(raw)
    }
    if (parse === null) {
      parse = parseLocationOnly(raw)
      if (parse === null) {
        this.showToast('未识别出告知路段，请粘贴短信或输入如"房山区六环路阎村桥北"', true)
        return
      }
    }
    const landmark: LandmarkEntry | null = resolveLandmark(parse.locationText, parse.district)
    if (landmark !== null) {
      this.annotateSmsByLandmark(parse, landmark, isFullSms)
      return
    }
    // 内置地标库未命中：Map Kit 地点检索兜底（任意路段文本）
    this.annotateSmsByPlaceSearch(parse, isFullSms).catch((err: BusinessError): void => {
      loge('sms place search unexpected: ' + sv(err))
      this.showToast('标注失败，请重试', true)
    })
  }

  /** 地标库命中路径：直接锚定地标近似坐标标注（摄像头在道路上，不再人为偏移） */
  private annotateSmsByLandmark(parse: SmsViolationParse, landmark: LandmarkEntry, isFullSms: boolean): void {
    const direction: string = extractDirection(parse.locationText, landmark.name)
    const point: GeoPoint = landmarkPoint(landmark, direction)
    const now: number = Date.now()
    this.smsMarkerSeq += 1
    const data: MapMarkerData = {
      id: 'sms-' + this.smsMarkerSeq,
      title: parse.locationText,
      subtitle: isFullSms
        ? ('违法记录' + (parse.timeText !== '' ? ' · ' + parse.timeText : ''))
        : '违法地点标注',
      position: point,
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.PENDING,
      description: this.buildSmsDescription(parse, landmark, isFullSms, now, false),
      sourceLabel: isFullSms ? '交警短信解析（近似定位）' : '路段解析（近似定位）',
      updatedAt: now
    }
    this.placeSmsMarker(data, point)
  }

  /** 地点检索兜底路径：按路段文本调用 Map Kit 地点检索（道路优先贴合）后标注 */
  private async annotateSmsByPlaceSearch(parse: SmsViolationParse, isFullSms: boolean): Promise<void> {
    const context: common.Context = this.getUIContext().getHostContext() as common.Context
    const bias: mapCommon.LatLng = {
      latitude: this.currentCenter.latitude,
      longitude: this.currentCenter.longitude
    }
    const outcome: PlaceSearchResult =
      await placeSearchService.searchRoadOriented(context, parse.locationText, bias)
    if (!outcome.serviceOk) {
      this.showToast(outcome.message, true)
      return
    }
    const hit: PlaceHit | null = outcome.place
    if (hit === null) {
      this.showToast('已识别路段"' + parse.locationText + '"，但内置地标库与地点检索均未命中', true)
      return
    }
    const point: GeoPoint = {
      latitude: hit.latitude,
      longitude: hit.longitude,
      coord: CoordSystem.GCJ02
    }
    const now: number = Date.now()
    this.smsMarkerSeq += 1
    const data: MapMarkerData = {
      id: 'sms-' + this.smsMarkerSeq,
      title: parse.locationText,
      subtitle: isFullSms
        ? ('违法记录' + (parse.timeText !== '' ? ' · ' + parse.timeText : ''))
        : '违法地点标注',
      position: point,
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.PENDING,
      description: this.buildSmsDescription(parse, null, isFullSms, now, outcome.snappedToRoad === true),
      sourceLabel: (isFullSms ? '交警短信解析' : '路段解析') + ' · 地点检索（近似定位）',
      updatedAt: now
    }
    this.placeSmsMarker(data, point)
  }

  /** 把短信/路段标注点上图：信息卡选中 + 相机移动，结果如实提示 */
  private placeSmsMarker(data: MapMarkerData, point: GeoPoint): void {
    this.engine.addMarkerData(data).then((ok: boolean): void => {
      if (ok) {
        this.selectMarker(data, false)
        this.showToast('已在近似位置标注违法记录点', false)
        this.engine.moveCameraTo(point, 14).catch((err: BusinessError): void => {
          loge('moveCameraTo unexpected: ' + sv(err))
        })
      } else {
        this.showToast('标注失败，请重试', true)
      }
    }).catch((err: BusinessError): void => {
      loge('addMarker unexpected: ' + sv(err))
      this.showToast('标注失败，请重试', true)
    })
  }

  /** 当前是否管理员（决定加标记/解析/编辑/删除入口是否渲染） */
  private isAdmin(): boolean {
    return this.userRole === ROLE_ADMIN
  }

  /**
   * 导航到当前选中点位（信息卡"导航"按钮入口）。
   */
  private navigateToSelected(): void {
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
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    petalMaps.openMapNavi(ctx, params).then((): void => {
      logi('openMapNavi ok: ' + target.title)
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

  /**
   * 起终点就地编辑。
   *
   * 设计取舍：只改一端就重规划一次，不做"两端都填完再规划"。
   * 理由是这个面板本质是查询结果页——用户改起点是想看"从这里走会不会被拍"，
   * 立刻重规划能马上看到红圈变化；攒着改完再点确定反而多一步。
   *
   * 坐标口径：地点检索返回的就是底图坐标系（GCJ02），直接拿来当起终点，
   * 不再走 alignPointToMap（那是数据集的 WGS84 点位才需要的）。
   */
  private onEditEndpoint(which: string): void {
    let text: string = which === 'origin' ? this.routeOriginLabel : this.routeDestinationName
    // 起点标签是"当前位置"这类描述而不是地名，直接带进输入框会让用户以为要删
    if (which === 'origin' && (this.routeOriginLabel === '当前位置'
      || this.routeOriginLabel.indexOf('未能获取定位') >= 0)) {
      text = ''
    }
    setEndpointEditorState(this, which, text,
      searchHistoryService.suggest(text).map((item: SearchHistoryItem): string => item.text))
  }

  private onEditTextChange(text: string): void {
    this.editingText = text
    this.editSuggestions = searchHistoryService.suggest(text)
      .map((item: SearchHistoryItem): string => item.text)
  }

  private onCancelEdit(): void {
    clearEndpointEditorState(this)
  }

  /** 「使用我的位置」：清掉手改起点，退回定位默认值 */
  private onUseMyLocation(): void {
    this.routeOriginOverride = null
    this.routeOriginLabel = ''
    this.onCancelEdit()
    if (this.routeTarget !== null) {
      this.planRouteForSelected(this.routeTarget, true)
        .catch((err: Object): void => {
          loge('replan by use-my-location failed: ' + sv(err))
        })
    }
  }

  /**
   * 确认某一端的新值并重规划。
   * 解析失败（地点检索没命中 / 服务不可用）时保留编辑态，让用户直接改，
   * 不静默退出编辑——那样用户会以为改成功了。
   */
  private async onConfirmEndpoint(which: string, text: string): Promise<void> {
    const kw: string = text.trim()
    if (kw === '') {
      if (which === 'origin') {
        this.onUseMyLocation()
      } else {
        this.showToast('终点不能为空', true)
      }
      return
    }
    if (this.routeTarget === null) {
      return
    }
    // 这里不能拿 routeLoading 当锁：规划请求一发起就是 true，而规避重规划要跑好几秒，
    // 用户改完起点想马上再改终点时会被静默吞掉。真正要防的是"两端同时提交"，
    // 用 editingEnd 已清空来判定即可（提交瞬间就清了）。
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    const bias: mapCommon.LatLng = {
      latitude: this.currentCenter.latitude,
      longitude: this.currentCenter.longitude
    }
    let hit: PlaceHit | null = null
    try {
      const outcome: PlaceSearchResult = await placeSearchService.searchPlace(ctx, kw, bias)
      if (!outcome.serviceOk) {
        this.showToast(outcome.message, true)
        return
      }
      hit = outcome.place
    } catch (err) {
      loge('confirm endpoint search failed: ' + sv(err))
      this.showToast('地点检索失败，请重试', true)
      return
    }
    if (hit === null) {
      this.showToast('未找到"' + kw + '"，换个说法试试', true)
      return
    }
    // 检索期间用户可能已关掉面板或换了终点：此时这次结果已经过期，不能拿它去覆盖现状
    if (!this.routePanelVisible || this.routeTarget === null) {
      return
    }
    const point: mapCommon.LatLng = { latitude: hit.latitude, longitude: hit.longitude }
    clearEndpointEditorState(this)
    // 起终点写进搜索历史：这两处是用户真正想导航去的地方，比纯搜索更值得复用
    searchHistoryService.record(kw).then((): void => {
      this.refreshSearchHistory()
    }).catch((err: Object): void => {
      loge('record endpoint history failed: ' + sv(err))
    })

    if (which === 'origin') {
      // 先记下起点再取终点：planRouteForSelected 内部会改 routeTarget，
      // 取值必须发生在调用之前，否则拿到的是被覆盖后的新终点。
      const target: MapMarkerData = this.routeTarget
      this.routeOriginOverride = point
      this.routeOriginLabel = hit.name
      this.planRouteForSelected(target, true)
        .catch((err: Object): void => {
          loge('replan by origin failed: ' + sv(err))
        })
      return
    }
    // 改终点：把点位换成一个虚拟标记，复用原有规划入口（终点对齐/信息卡都走同一条路）。
    // id 必须每次唯一（不能用地点名拼），否则连续两次设成同名地点会撞同一个 id。
    this.endpointSeq++
    const newTarget: MapMarkerData = {
      id: 'route-dest-' + this.endpointSeq,
      title: hit.name,
      subtitle: '路线终点 · ' + (hit.address !== '' ? hit.address : '地点检索结果'),
      position: { latitude: hit.latitude, longitude: hit.longitude, coord: CoordSystem.GCJ02 },
      kind: MarkerKind.CUSTOM,
      verifyStatus: VerifyStatus.VERIFIED,
      description: hit.address !== '' ? hit.address : 'Map Kit 地点检索结果',
      sourceLabel: 'Map Kit 地点检索',
      updatedAt: Date.now()
    }
    this.planRouteForSelected(newTarget, true)
      .catch((err: Object): void => {
        loge('replan by destination failed: ' + sv(err))
      })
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
  private async planRouteForSelected(targetOverride?: MapMarkerData,
    keepOrigin: boolean = false): Promise<void> {
    const target: MapMarkerData | null = targetOverride !== undefined
      ? targetOverride : this.selectedMarker
    if (target === null) {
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
    prepareRoutePlanningState(this, target, keepOrigin)
    this.engine.clearRouteLines()
    this.engine.clearAvoidFailureCircles()

    try {
      // 1. 起点优先级：用户手改过的起点 > 当前位置 > 地图中心（面板如实标注）
      let origin: mapCommon.LatLng | null = this.routeOriginOverride
      if (origin !== null) {
        // 手改起点已经是对齐后的坐标（确认时对齐过），这里不再重复对齐
        if (this.routeOriginLabel === '') {
          this.routeOriginLabel = '指定起点'
        }
      } else {
        const loc: LocateResult = await LocationService.getCurrentLocation(ctx)
        if (loc.state === LocateState.SUCCESS && loc.position !== undefined) {
          // 顺手刷新一次，供后续地标卡算距离（用户走动后距离不该停在旧值）
          this.lastKnownPosition = loc.position
          origin = await this.engine.alignPointToMap(loc.position)
        }
        if (origin !== null) {
          this.routeOriginLabel = '当前位置'
        } else {
          origin = { latitude: this.currentCenter.latitude, longitude: this.currentCenter.longitude }
          this.routeOriginLabel = '地图当前位置（未能获取定位）'
        }
      }

      // 2. 终点对齐到底图坐标系（WGS84 数据集点位必须先对齐，否则路线终点偏数百米）
      const destination: mapCommon.LatLng | null = await this.engine.alignPointToMap(target.position)
      if (destination === null) {
        this.routeLoading = false
        this.routeMessage = '终点坐标无法对齐到底图坐标系，无法规划路线'
        return
      }

      // 3. navi 驾车规划（最多 3 条方案）
      const plan: RoutePlanResult = await routeService.planDrivingRoute(ctx, origin, destination)
      if (!plan.serviceOk || plan.routes.length === 0) {
        this.routeLoading = false
        this.routeMessage = plan.message
        return
      }
      this.routeItems = plan.routes
      this.routeSelectedIndex = 0

      // 4. 摄像头数据集批量对齐（一次网络调用，本次规划内复用）
      await this.buildRouteCameraPool()

      // 5. 每条方案预比对途经摄像头数（面板徽标展示"途经 N 点/无拍摄点"）
      //    口径与交付判据、失败红圈一致：只算"拍向与行进方向不冲突"的在拍点位，
      //    否则会出现徽标显示 3 处、地图上一个红圈都没有的矛盾。
      for (let i = 0; i < this.routeItems.length; i++) {
        const perRoute: Array<MatchedCamera> = RouteService.matchCamerasOnRoute(
          this.routeItems[i].polyline, this.routeCameraPool, ROUTE_CAMERA_THRESHOLD_M)
        const relevant: number = RouteService.countRemainingActiveOnRoute(
          this.routeItems[i].polyline, this.routeCameraPool)
        this.routeItems[i].cameraCount = relevant
        logi('route[' + i + '] cameraCount=' + relevant
          + ' (raw matched=' + perRoute.length + ')')
      }

      // 6. 自动规避：走完全部候选（navi 备选自带干净方案 / 绕行重规划）后，
      //    判成功只有一个标准——当前交付的这条路线自己一处在拍点位都不剩（150 米口径）。
      //    不再出现"少了 N 处就算成功""170 米内剩的点不算数"这类口径：
      //    那些口径会交付一条界面照样画红圈的路线，却顶着一句"规划成功"。
      //    "最快方案本身干净"也不靠假设，统一走 planCameraAvoidingRoute 校验（它会直接返回成功）。
      //    失败 → 不改方案列表（没绕开的路线不展示），只报"规避失败"并用红圈标出没避开的位置。
      let toastMessage: string = ''
      let toastIsError: boolean = false
      let resultText: string = ''
      let resultOk: boolean = false
      // 本轮使用的规划模式：显式取当前值（而不是让 service 内部兜底），
      // 否则文案里的模式名和实际参与运算的模式可能对不上
      const spec: RouteModeSpec = routeModeSpec(this.routePlanMode)
      this.lastPlanMode = spec.value
      const baseOrder: Array<RoutePlanItem> = this.pickAvoidBases()
      let outcome: AvoidPlanOutcome | null = null
      let triedBases: number = 0
      for (let b = 0; b < baseOrder.length; b++) {
        const attempt: AvoidPlanOutcome = await routeService.planCameraAvoidingRoute(
          ctx, origin, destination, baseOrder[b], this.routeCameraPool, spec.value)
        triedBases++
        if (attempt.success && attempt.route !== null) {
          outcome = attempt
          break
        }
        // 记下本轮结果（outcome 始终是最后一次尝试）；失败簇留到循环外统一取，
        // 不在这里逐轮写入——否则多基准方案尝试时，红圈可能来自上一条基准方案的折线。
        outcome = attempt
        logi('avoid attempt ' + b + ' [' + spec.value + '] failed, remaining='
          + attempt.routeActiveCount + ', clear=' + Math.round(
          isFinite(attempt.minClearM) ? Math.min(attempt.minClearM, 99999) : 99999)
          + 'm, try next base if any')
      }
      // 二次校验：交付的路线必须自己一处不剩，成功标记与实际路线不允许对不上
      const deliveredRemaining: number = (outcome !== null && outcome.route !== null)
        ? RouteService.countRemainingActiveOnRoute(outcome.route.polyline, this.routeCameraPool)
        : -1
      if (outcome !== null && outcome.route !== null && deliveredRemaining === 0) {
        // 基准路线本来就干净时，service 会把基准路线本体回传（route === baseOrder[0]）。
        // 那种情况下它已经在列表里了，不能再插一条重复方案。
        if (this.routeItems.indexOf(outcome.route) < 0) {
          this.routeItems = [outcome.route].concat(this.routeItems)
        }
        this.routeSelectedIndex = this.routeItems.indexOf(outcome.route)
        this.routeFailedClusters = []
        resultText = this.describeAvoidSuccess(spec, outcome)
        resultOk = true
        toastMessage = '规划成功：已生成规避路线（' + spec.label + '）'
      } else {
        if (deliveredRemaining > 0) {
          loge('delivered route still has ' + deliveredRemaining + ' active cameras, forced fail')
        }
        // 规避失败：不交付失败路线，方案列表保持 navi 原有方案；红圈标出没避开的位置
        //
        // 红圈/计数必须落在"本轮实际评估过的那条路线"上，不能拿 navi 原始方案顶替：
        // 算法可能已经把路线绕到完全不经过某点位了，此时按原始方案画圈，
        // 圈出的就是跟当前路线毫无关系的设备（4747 实例：原始方案走回龙观西大街，
        // 绕行后的路线压根不到那条街）。
        // evaluatedRoute 是 service 里 bestRoute 本体，failedClusters 也按它算的，两者同源。
        const evalRoute: RoutePlanItem = (outcome !== null && outcome.evaluatedRoute !== undefined)
          ? outcome.evaluatedRoute
          : baseOrder[0]
        if (outcome !== null) {
          this.routeFailedClusters = outcome.failedClusters
        }
        if (this.routeFailedClusters.length === 0) {
          this.routeFailedClusters = RouteService.collectFailedClusters(
            evalRoute, this.routeCameraPool)
        }
        const remaining: number = RouteService.countRemainingActiveOnRoute(
          evalRoute.polyline, this.routeCameraPool)
        // 失败原因分两种，如实说清是哪一种——用户据此决定"换个模式"还是"放弃这条线"
        if (outcome !== null && outcome.routeActiveCount === 0
          && outcome.minClearM < spec.minClearM) {
          resultText = '规避失败（' + spec.label + '）：能找到不经过在拍点位的路线，但它离点位只有 '
            + Math.round(outcome.minClearM) + ' 米，不到本模式要求的 ' + spec.minClearM
            + ' 米。可在"我的"页换成更宽松的模式重试'
        } else if (remaining === 0) {
          // 兜底：评估路线上一个相关点位都没有，就没有"哪里没避开"可标。
          // 硬报 N 处会和空地图自相矛盾，如实说明是净空不达标。
          resultText = '规避失败（' + spec.label + '）：当前路线已不经过在拍点位，'
            + '但离点位的最小距离还没达到本模式要求，可在"我的"页换成更宽松的模式重试'
        } else {
          resultText = '规避失败（' + spec.label + '）：仍有 ' + remaining
            + ' 处在拍点位没能避开（地图红圈标出），已按 ' + triedBases
            + ' 条基准方案尝试，都没有找到全程干净的路线'
        }
        resultOk = false
        toastMessage = '规避失败：没能绕开在拍点位'
        toastIsError = true
      }

      // 7. 画折线 + 途经比对 + 视野适配（规避重规划等耗时步骤全部结束后才解除加载态）
      //    结论先落到面板横幅上（不会自己消失），轻提示再补一次即时反馈。
      this.routeLoading = false
      this.routeResultText = resultText
      this.routeResultOk = resultOk
      this.routeMessage = ''
      await this.applyRouteSelection(true)
      if (toastMessage !== '') {
        this.showToast(toastMessage, toastIsError)
      }
    } catch (err) {
      loge('plan route unexpected: ' + sv(err))
      this.routeLoading = false
      this.routeMessage = '路线规划失败，请稍后重试'
    }
  }

  /**
   * 等待摄像头数据文件加载完成（最多 timeoutMs）。
   * 这里主动触发一次 load()（服务内部幂等，并发复用同一次加载），
   * 再轮询 isLoaded()：加载本身是异步的，页面 aboutToAppear 里那次不保证已完成。
   */
  private async waitCameraData(timeoutMs: number): Promise<boolean> {
    cameraJsonService.load().catch((err: Object): void => {
      loge('camera data load threw: ' + sv(err))
    })
    const deadline: number = Date.now() + timeoutMs
    while (Date.now() < deadline) {
      if (cameraJsonService.isLoaded()) {
        return true
      }
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, CAMERA_LOAD_POLL_MS)
      })
    }
    return cameraJsonService.isLoaded()
  }

  /**
   * 构建途经比对池：内置数据集 + 数据文件的全部摄像头点位
   * （排除 D 类区域提示，非实体摄像头）对齐到底图坐标系。
   */
  private async buildRouteCameraPool(): Promise<void> {
    // 数据文件是异步加载的：没等它完成就建池，池里只有内置十余条，
    // 比对口径会在"只算内置"和"算全量 6327 条"之间跳变，规避算法据此
    // 生成的绕行点也会失效。这里先等加载完成（最多 CAMERA_LOAD_WAIT_MS）。
    if (!cameraJsonService.isLoaded()) {
      const ok: boolean = await this.waitCameraData(CAMERA_LOAD_WAIT_MS)
      logi('route camera pool: wait camera data done, loaded=' + ok)
    }
    const result: MarkerFetchResult = await this.markerProvider.fetchMarkers(null, BEIJING_ZOOM)
    const cameras: MapMarkerData[] = []
    if (result.available) {
      for (let i = 0; i < result.markers.length; i++) {
        const m: MapMarkerData = result.markers[i]
        if (m.kind === MarkerKind.CAMERA && !isRegionHint(m)) {
          cameras.push(m)
        }
      }
    }
    const positions: GeoPoint[] = cameras.map((c: MapMarkerData): GeoPoint => c.position)
    const aligned: Array<mapCommon.LatLng | null> = await this.engine.alignPointsToMap(positions)
    const pool: Array<CameraCandidate> = []
    for (let i = 0; i < cameras.length; i++) {
      pool.push({ data: cameras[i], aligned: aligned[i] })
    }
    logi('route camera pool: ' + pool.length + ' cameras, aligned='
      + pool.filter((c: CameraCandidate): boolean => c.aligned !== null).length)
    this.routeCameraPool = pool
  }

  /** 按当前选中方案画折线（备选灰细 + 主选蓝粗）、比对途经摄像头、移动视野到整条路线 */
  private async applyRouteSelection(fit: boolean): Promise<void> {
    const items: Array<RoutePlanItem> = this.routeItems
    if (items.length === 0) {
      return
    }
    const idx: number = this.routeSelectedIndex
    const primary: Array<mapCommon.LatLng> = items[idx].polyline
    const alts: Array<Array<mapCommon.LatLng>> = []
    for (let i = 0; i < items.length; i++) {
      if (i !== idx) {
        alts.push(items[i].polyline)
      }
    }
    const drawn: boolean = await this.engine.showRouteLines(primary, alts)
    if (!drawn) {
      this.routeMessage = '路线绘制失败，请关闭后重试'
      return
    }
    this.routeCameras = RouteService.matchCamerasOnRoute(primary, this.routeCameraPool, ROUTE_CAMERA_THRESHOLD_M)
    // 规避失败红圈：本次规划有失败簇就保持圈出（切换方案对比时仍可见），无则清掉
    if (this.routeFailedClusters.length > 0) {
      await this.engine.showAvoidFailureCircles(this.routeFailedClusters)
    } else {
      this.engine.clearAvoidFailureCircles()
    }
    if (fit) {
      // 底部预留路线面板高度：路线画线完整落在面板上方的可见地图区域内
      let bottomInsetPx: number = 0
      try {
        bottomInsetPx = Math.round(display.getDefaultDisplaySync().height * ROUTE_PANEL_MAX_HEIGHT_RATIO) + 40
      } catch (err) {
        loge('read display for fitPolyline failed: ' + sv(err))
      }
      this.engine.fitPolyline(primary, 100, bottomInsetPx)
    }
  }

  /**
   * 规避重规划的基准方案候选顺序：最快方案优先，其次按"在拍点位数少的优先、
   * 时长短的优先"排其它备选方案。
   */
  private pickAvoidBases(): Array<RoutePlanItem> {
    return pickAvoidBases(this.routeItems, this.routeCameraPool)
  }

  /** 路线面板：切换主选方案（重画折线 + 重新比对 + 视野适配） */
  private onSelectRoute(index: number): void {
    if (index < 0 || index >= this.routeItems.length || index === this.routeSelectedIndex) {
      return
    }
    this.routeSelectedIndex = index
    const route: RoutePlanItem = this.routeItems[index]
    const active: number = RouteService.countRemainingActiveOnRoute(route.polyline, this.routeCameraPool)
    this.routeResultText = describeSelectedRoute(this.routeItems, index, this.routeCameraPool)
    this.routeResultOk = active === 0
    this.applyRouteSelection(true).catch((err: Object): void => {
      loge('apply route selection threw: ' + sv(err))
    })
  }

  /** 净空距离文案：超出匹配半径时说明"范围内没有在拍点位"，不显示天文数字 */
  private describeClearance(clearM: number): string {
    return describeClearance(clearM)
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
    await startNavFlow(this)
  }

  /** 结束导航（backToRoute=true 时回到路线面板，false 时只停跟踪） */
  private stopNav(backToRoute: boolean): void {
    stopNavTracking(this, backToRoute)
    this.navDrawnM = -1
  }

  /** 一次定位 + 进度刷新（定时器与首次启动共用） */
  private async navTick(): Promise<void> {
    await navTickFlow(this)
  }

  /**
   * 导航中"前方最近的一个在拍拍摄点"：在当前已行驶弧长之后、且仍在路线
   * 比对阈值内的点位里取最近的一个（本应用相对花瓣地图的增量信息）。
   */
  private firstCameraAhead(route: RoutePlanItem, traveledM: number): MatchedCamera | null {
    return firstCameraAhead(route, traveledM, this.routeCameraPool)
  }

  /** 退出路线模式：清折线、清面板状态 */
  private closeRouteMode(): void {
    closeRouteMode(this)
    this.editingText = ''
  }

  /** 管理员：打开标记点编辑面板（仅用户添加的点位） */
  private onEditMarker(): void {
    if (this.selectedMarker === null || this.selectedMarker.kind !== MarkerKind.CUSTOM
      || this.selectedMarkerCompact) {
      return
    }
    this.editingMarker = this.selectedMarker
    this.editPanelVisible = true
  }

  /** 管理员：保存标记点编辑（名称/备注），成功后刷新信息卡 */
  private onEditMarkerSave(title: string, description: string): void {
    this.editPanelVisible = false
    const editing: MapMarkerData | null = this.editingMarker
    this.editingMarker = null
    if (editing === null) {
      return
    }
    const name: string = title.trim()
    if (name.length === 0) {
      this.showToast('标记名称不能为空', true)
      return
    }
    if (!this.engine.isReady()) {
      this.showToast('地图尚未就绪，暂时无法保存', true)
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
    this.engine.addMarkerData(updated).then((ok: boolean): void => {
      if (ok) {
        this.selectMarker(updated, false)
        this.showToast('已保存修改', false)
      } else {
        this.showToast('保存失败，请重试', true)
      }
    }).catch((err: BusinessError): void => {
      loge('edit marker unexpected: ' + sv(err))
      this.showToast('保存失败，请重试', true)
    })
  }

  /** 管理员：删除当前标记点（确认框二次确认后删除；仅用户添加的点位） */
  private onDeleteMarker(): void {
    const marker: MapMarkerData | null = this.selectedMarker
    if (marker === null || marker.kind !== MarkerKind.CUSTOM || this.selectedMarkerCompact) {
      return
    }
    this.getUIContext().showAlertDialog({
      title: '删除标记点',
      message: '确定删除"' + marker.title + '"？删除后不可恢复。',
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '删除',
        action: (): void => {
          this.confirmDeleteMarker(marker.id)
        }
      },
      cancel: (): void => {}
    })
  }

  private confirmDeleteMarker(id: string): void {
    if (this.engine.removeMarkerData(id)) {
      this.selectedMarker = null
      this.showToast('已删除标记点', false)
    } else {
      this.showToast('删除失败，请重试', true)
    }
  }

  /**
   * 组装短信/路段标注点的描述文本，格式参考社区违章点位分享文案：
   *   【六环外】房山区六环路阎村桥北 双向 ---更新时间：2024/4/11 13:12:10
   *   违法行为：…
   *   车辆：…（车牌已脱敏）
   *   违法时间：…
   *   注：更新时间系首次添加时间；位置按地标"…"近似解析，非精确定位。
   * 抓拍方向优先级：分享文本解析 > 地标库整理值 > "方向未知"；
   * 更新时间优先级：分享文本提供 > 首次添加时间；
   * landmark 为 null 表示走地点检索定位，此时不标注六环内外与地标名；
   * roadSnapped 表示检索命中点已就近贴合道路范围。
   */
  private buildSmsDescription(parse: SmsViolationParse, landmark: LandmarkEntry | null,
    isFullSms: boolean, addedAt: number, roadSnapped: boolean): string {
    // 抓拍方向：分享文本 > 地标库整理值 > 方向未知
    let captureDir: string = '方向未知'
    let captureDirFromShare: boolean = false
    if (parse.captureDirection !== undefined && parse.captureDirection !== '') {
      captureDir = parse.captureDirection
      captureDirFromShare = true
    } else if (landmark !== null && landmark.captureDirection !== undefined &&
      landmark.captureDirection !== '') {
      captureDir = landmark.captureDirection
    }
    // 更新时间：分享文本提供 > 首次添加时间
    const hasShareTime: boolean = parse.updatedAtText !== undefined && parse.updatedAtText !== ''
    const updatedLine: string = hasShareTime
      ? ' ---更新时间：' + parse.updatedAtText
      : ' ---更新时间：' + this.formatTimestamp(addedAt)
    const ringLabel: string = landmark !== null ? (landmark.withinSixRing ? '【六环内】' : '【六环外】') : ''
    let desc: string = ringLabel + parse.locationText + ' ' + captureDir + updatedLine
    if (parse.violation !== '') {
      desc += '\n违法行为：' + parse.violation
    }
    if (parse.travelDirection !== '') {
      desc += '\n行车方向：' + parse.travelDirection + '（短信解析）'
    }
    if (parse.vehicleText !== '') {
      desc += '\n车辆：' + maskVehicleInfo(parse.vehicleText) + '（车牌已脱敏）'
    }
    if (parse.timeText !== '') {
      desc += '\n违法时间：' + parse.timeText
    }
    let note: string = '注：' + (hasShareTime ? '更新时间来自分享文本' : '更新时间系首次添加时间')
    if (captureDirFromShare) {
      note += '；抓拍方向来自分享文本'
    } else if (landmark !== null && landmark.captureDirection !== undefined &&
      landmark.captureDirection !== '') {
      note += '；抓拍方向为网友提供的整理值'
    }
    if (!isFullSms) {
      note += '；未提供完整短信，违法行为等要素未知'
    }
    if (landmark !== null) {
      const direction: string = extractDirection(parse.locationText, landmark.name)
      note += '；位置按地标"' + landmark.name + direction + '"近似解析，非精确定位'
    } else if (roadSnapped) {
      note += '；位置按地点检索并就近贴合道路近似解析，非精确定位'
    } else {
      note += '；位置按地点检索结果近似解析，非精确定位'
    }
    desc += '\n' + note + '。'
    return desc
  }

  /** 时间戳 → "2024/4/11 13:12:10"（月日不补零，时分秒补零） */
  private formatTimestamp(ts: number): string {
    const d: Date = new Date(ts)
    const h: string = d.getHours() < 10 ? '0' + d.getHours() : '' + d.getHours()
    const m: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : '' + d.getMinutes()
    const s: string = d.getSeconds() < 10 ? '0' + d.getSeconds() : '' + d.getSeconds()
    return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate() + ' ' + h + ':' + m + ':' + s
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 【全屏地图】MapComponent 放在根 Stack 的第一个子节点，铺满整页。
      // 品牌栏/搜索/筛选/图例不再占据它的高度，全部改为浮在地图之上的绝对定位层，
      // 地图的实际可视面积从原来的"剩余空间"变成整页。
      //
      // 【结构约束不能破】MapComponent 仍必须是 build() 的直接子节点
      // （见文件头第 1 条）：这里它就是根 Stack 的直接子节点，只是不再包在 Column 里。
      if (this.mapAlive) {
        MapComponent({
          mapOptions: this.mapOptions,
          mapCallback: this.onMapCallback
        })
          .width('100%')
          .height('100%')
      }

      // 状态角标、缩放按钮、加载/失败态（随地图一起铺满）
      //
      // 【必须显式给 zIndex】MapComponent 内部除了地图画面，还自带一个铺满全屏、
      // clickable=true 的容器（地图上的"我的位置"按钮等）。它会参与根 Stack 的命中测试，
      // 而兄弟节点的默认 zIndex 全是 0，实测结果是：地图画面上那些"浮在上面的按钮"
      // 看起来能看见、实际点击被地图吃掉（点缩放按钮没反应，点地图任意位置却会弹地点卡）。
      // 给浮层逐层加 zIndex，把它们真正提到地图之上。
      this.MapOverlay()

      // 顶部浮层：搜索/筛选。整体压在地图上，半透明过渡到底图，
      // 不做全屏遮罩——遮罩会让人误以为地图不可操作。
      //
      // 【顺序有讲究】搜索展开时的触摸屏蔽层必须排在 TopFloatingBar 之前插入
      // （见下方 SearchTouchMask），靠 zIndex 精确卡在两者之间；不能排到它后面，
      // 否则同 zIndex 下后插入的会盖住搜索框本身。
      if (this.searchExpanded) {
        this.SearchTouchMask()
      }

      this.TopFloatingBar()

      // 信息图例：改到底部悬浮，内容过长时横向滚动
      this.BottomLegendBar()

      // 标记信息卡：必须排在色标卡之后、且层级更高（Z_MARKER_CARD > Z_TOPBAR），
      // 否则底部"路线 / 导航"按钮会被色标卡压住（详见 Z_MARKER_CARD 注释）
      if (this.selectedMarker !== null) {
        this.MarkerInfoCardLayer()
      }

      // 全屏实景图：排在信息卡之后、层级更高，点缩略图后整屏看图
      if (this.shotViewerVisible) {
        this.ShotViewerLayer()
      }

      // 各面板（短信解析/标记编辑）保持全屏覆盖，层级在浮层之上
      SmsParsePanel({
        visible: this.smsPanelVisible,
        onClose: () => {
          this.smsPanelVisible = false
        },
        onSubmit: (text: string) => {
          this.onSmsSubmit(text)
        }
      })
        .zIndex(Z_PANEL)

      MarkerEditPanel({
        visible: this.editPanelVisible,
        initialTitle: this.editingMarker !== null ? this.editingMarker.title : '',
        initialDescription: this.editingMarker !== null ? this.editingMarker.description : '',
        onClose: () => {
          this.editPanelVisible = false
          this.editingMarker = null
        },
        onSave: (title: string, description: string) => {
          this.onEditMarkerSave(title, description)
        }
      })
        .zIndex(Z_PANEL)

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
          this.navigateTo(this.routeTarget)
        }
      })
        .zIndex(Z_PANEL)

      // 路线面板同样必须全屏挂载（理由同 NavPanel）：底部对齐、不被裁切
      RoutePanel({
        visible: this.routePanelVisible,
        loading: this.routeLoading,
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
        routes: this.routeItems,
        selectedIndex: this.routeSelectedIndex,
        matchedCameras: this.routeCameras,
        message: this.routeMessage,
        resultText: this.routeResultText,
        resultOk: this.routeResultOk,
        onSelectRoute: (index: number): void => {
          this.onSelectRoute(index)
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
        onClose: (): void => {
          this.closeRouteMode()
        }
      })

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
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }

  /**
   * 搜索框展开时的地图触摸屏蔽层（透明、全屏）。
   *
   * 【解决什么问题】花瓣地图 SDK 自带"双击放大"，且不提供关闭开关
   * （@hms.core.mapCommon.d.ts 里只有 zoomControlsEnabled，那是 +/- 按钮的开关）。
   * 在搜索框里连点两下想选词/定位光标时，第二下会落到下面的 MapComponent 上，
   * 整张地图跳一级缩放——输入法还在，地图却动了。
   *
   * 【为什么在 SDK 之外下手】试过在搜索框上挂 TapGesture(count:2) 并让它
   * parallelGesture 并行识别：TextInput 内部自己消费了触摸序列，手势拿不到
   * 第二次点击的完整触点，实测双击后地图照样放大。唯一可靠的是别让触摸
   * 到达地图——在它上面压一层透明、可命中的全屏容器。
   *
   * 【只在地图区生效，不挡搜索框】层级卡在 Z_OVERLAY 与 Z_TOPBAR 之间：
   * 盖住地图，但搜索框和它下面的候选面板仍在上面，正常接收输入。
   *
   * 【为什么用 Block 而不是 Transparent】Transparent 是"自己不吃、继续下传"，
   * 那样地图照样收到双击。这里要的就是把触摸截住。
   */
  @Builder
  SearchTouchMask() {
    Column()
      .width('100%')
      .height('100%')
      // 必须完全透明且没有背景色：这层只是用来挡触摸，不能改变视觉
      .backgroundColor(Color.Transparent)
      .hitTestBehavior(HitTestMode.Block)
      .zIndex(Z_SEARCH_MASK)
  }

  /**
   * 顶部悬浮栏：搜索 + 筛选（+ 管理员入口）。
   * 从"占一截高度"改成"浮在图上"后，三件事必须一起处理，否则只是把遮挡换个地方：
   *   1) 给一个自上而下的深色渐变底，白字压在地图浅色路面上才看得清；
   *   2) 只让子元素吃点击（hitTestBehavior），渐变本身不拦截地图拖动——
   *      否则地图上半屏拖不动，用户会以为卡死；
   *   3) 搜索历史下拉需要更高层级 + 不透明底，面板展开时不能透出下面的按钮。
   *
   * 【不再有品牌标题行】"京行地图""北京交通信息地图"两行字原本压在地图最上沿，
   * 全屏后它们既占视野又和搜索框抢注意力，应用名在桌面图标和关于页里已经足够。
   * 省下的高度直接还给地图。原来挂在品牌行右侧的"解析"入口
   * 改为与搜索区同行右对齐——搜索折叠成图标后，那一行右侧正好空出位置。
   */
  @Builder
  TopFloatingBar() {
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
            },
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
              this.selectedMarker = null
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
          // 筛选 chips：与胶囊同高同圆角，紧跟在搜索右侧
          Row({ space: 6 }) {
            ForEach(CAMERA_FILTERS, (filter: CameraFilterKind) => {
              Text(cameraFilterLabel(filter))
                .fontSize(TEXT_CHIP_TIGHT)
                .fontColor(this.cameraFilter === filter ? COLOR_TEXT_BRAND_BUTTON : COLOR_TEXT_SECONDARY)
                .backgroundColor(this.cameraFilter === filter ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .textAlign(TextAlign.Center)
                .layoutWeight(1)
                .height(32)
                .maxLines(1)
                .padding({ left: 2, right: 2 })
                .onClick(() => {
                  this.onCameraFilter(filter)
                })
            }, (filter: CameraFilterKind) => filter)
          }
          .layoutWeight(1)

          // 解析入口（管理员专属）：同行最右，空间紧张时最先让位
          if (this.isAdmin()) {
            Text('解析')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_BRAND_BUTTON)
              .height(32)
              .padding({ left: 10, right: 10 })
              .textAlign(TextAlign.Center)
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .opacity(0.94)
              .onClick(() => {
                this.smsPanelVisible = true
              })
          }
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      // 折叠态让背景透上来，展开态必须是实底（下拉历史面板要压住地图字）
      .backgroundColor(this.searchExpanded ? COLOR_PAGE_BACKGROUND : Color.Transparent)
      // 只让这一行里的实际控件吃点击：展开态整行是实底，透明层会变成一片
      // 看不见的点击墙，把下面的地图拖动一起拦住
      .hitTestBehavior(HitTestMode.Transparent)
      // 顶部留 8：胶囊不能贴到状态栏下沿。实测状态栏区到 131px（约 33vp），
      // 胶囊上沿只差 6px 时会被状态栏的深色压住上边框，看起来像被裁掉一截。
      .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 8, bottom: 6 })
      // 历史面板浮在地图之上；不透明底由 SearchBar 自己保证
      .zIndex(10)
    }
    .width('100%')
    // 只让实际控件吃点击：整块渐变区不拦地图拖动
    .hitTestBehavior(HitTestMode.Transparent)
    // 【内边距必须由外层 Row 承担，不能写在这里】
    // Column 自身加 top/bottom padding 会把渐变底一起撑高，多出来的那条
    // 在渐变末端已经是全透明，等于凭空在地图上盖了一条看不见的可视区域。
    //
    // 【顶部必须从不透明起步】0.0 处低于 100% 时，状态栏那条深色会和渐变
    // 顶沿融成一片，搜索胶囊上边框正好落在这条过渡带里，看起来像被裁掉一截。
    // 实测把 0.0 设成 55% 不透明就是这个症状，与胶囊的 padding 无关。
    //
    // 【淡出点必须晚于控件下沿】顶栏只有一行、控件高 32、上下 padding 8/6，
    // 控件底边落在 (8+32)/(8+32+6) = 87% 处。原先 0.7 就开始淡出，
    // chips 底边正好压在过渡带上，四个标签的下半截和地图路名糊在一起。
    // 0.92 之后才淡出，控件全程坐在实底上。
    .linearGradient({
      angle: 180,
      colors: [
        [COLOR_PAGE_BACKGROUND, 0.0],
        [COLOR_PAGE_BACKGROUND, 0.92],
        ['#B3' + '101923', 0.97],
        ['#00' + '101923', 1.0]
      ]
    })
    // 必须显式提层：地图自带的可点击容器会抢走浮层的点击（详见 Z_TOPBAR 注释）
    .zIndex(Z_TOPBAR)
  }

  /**
   * 底部浮层：色标图例（+ 管理员"加标记"）悬浮在地图下沿。
   *
   * 【色标与操作分开】色标是只读说明，按钮是可点操作，性质不同：
   * 混在一块卡片里，卡片只能按最宽的内容撑开，色标被拉得很稀，
   * 用户也分不清哪行是"看"的、哪行是"点"的。
   * 现在各自一块卡片，中间留空让出地图——底部区域本来就该尽量透出路面。
   *
   * 仍然只让子元素吃点击，避免挡住地图底部区域的拖动与缩放。
   */
  @Builder
  BottomLegendBar() {
    // 外层撑满整页只负责把两块卡片顶到底部，自身不画东西、也不吃点击。
    Column() {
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

        // ---------- 操作卡（管理员专属） ----------
        //
        // 【只剩"加标记"】定位 / 刷新 / 复位三个入口已按需求取消：
        // 定位交给地图右下角自带的圆钮，刷新与复位属于调试期才需要的手动干预，
        // 常驻在底栏只会占地方。这里只保留管理员手动补点的唯一入口，
        // 普通用户态下整块卡片不挂载。
        if (this.isAdmin()) {
          Row() {
            Text('加标记')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_ACCENT_LIGHT)
              .height(32)
              .padding({ left: 10, right: 10 })
              .textAlign(TextAlign.Center)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .backgroundColor(COLOR_ACCENT_FILL)
              .onClick(() => {
                this.onAddMarker()
              })
          }
          .padding({ left: 6, right: 6, top: 6, bottom: 6 })
          .backgroundColor(COLOR_SCRIM_NAV)
          .borderRadius(SIZE_CARD_RADIUS)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)
      // 让开地图控件自带的"我的位置"按钮（固定在右下角，实测 [1145,2330][1280,2465]，
      // 画在地图内部、层级压不住）。不让位的话那个圆钮的半透明底会从卡片下沿透出来，
      // 看着像漏了个洞，点卡片右端也容易误触成地图定位。
      .padding({ right: MAP_LOCATE_BTN_RESERVED })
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

      Text(label)
        .fontSize(TEXT_NAV)
        .fontColor(COLOR_BORDER_TEXT)
        .maxLines(1)
    }
    .width('50%')
    .margin({ bottom: 3 })
  }

  /**
   * 左上角视野状态角标：缩放级别 / 中心点经纬度 / 已画点位数 / 数据源缺失提示。
   *
   * 只给管理员看：这些是巡检和排障用的运行态信息，普通用户看不懂，
   * 常驻压在地图左上角还会挡住路名和 POI。
   */
  @Builder
  ViewStatusBadge() {
    // 限宽防止长坐标横向溢出撞到右侧缩放按钮：全屏后右侧按钮是浮在地图上的，
    // 角标一旦变宽就会和它叠在一起（实测 4 位小数坐标正好压住 + 号）。
    Column() {
      Text(zoomLabel(this.currentZoom) + ' · Z' + this.currentZoom.toFixed(1))
        .fontSize(TEXT_NAV)
        .fontColor(COLOR_TEXT_MUTED)
        .padding({ left: 8, right: 8, top: 4, bottom: 4 })
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_BUTTON_RADIUS)
        .opacity(0.92)

      if (this.mapReady === MapReadyState.READY) {
        // 3 位小数≈百米的量级，看视野位置够用；4 位会把角标撑宽到压住缩放按钮
        Text(this.currentCenter.latitude.toFixed(3) + ', ' + this.currentCenter.longitude.toFixed(3))
          .fontSize(TEXT_NAV)
          .fontColor(COLOR_TEXT_MUTED)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .opacity(0.8)
          .margin({ top: 6 })
          .maxLines(1)
      }

      if (this.mapReady === MapReadyState.READY && this.markerCount > 0) {
        Text('点位 ' + this.markerCount)
          .fontSize(TEXT_NAV)
          .fontColor(COLOR_TEXT_MUTED)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .opacity(0.8)
          .margin({ top: 6 })
      }

      if (this.mapReady === MapReadyState.READY && !this.markerProvider.isAvailable()) {
        Text('数据源尚未接入')
          .fontSize(TEXT_NAV)
          .fontColor(COLOR_STATUS_WARNING)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .margin({ top: 6 })
          .opacity(0.92)
      }
    }
    .alignItems(HorizontalAlign.Start)
    // 顶部让出悬浮栏高度：地图全屏后顶栏是浮层，角标压上去会和搜索叠字。
    // 再多留 26vp：顶栏渐变到 chips 下方才完全透明，角标贴着常会和第一排 POI 图标打架。
    .padding({ top: TOP_BAR_RESERVED + 26, left: 10 })
  }

  /** 地图浮层：状态角标、缩放按钮、加载/失败态 */
  @Builder
  MapOverlay() {
    // 用 TopStart 对齐：角标必须贴左。原来用 TopEnd 时所有子项都往右顶，
    // 角标一旦收窄宽度就会被推到屏幕右侧、盖在路名上（实测）。
    Stack({ alignContent: Alignment.TopStart }) {
      // 左上角：视野状态（缩放级别 + 中心点坐标 + 点位数量）
      //
      // 【仅管理员可见】这些是调试/巡检用的运行态信息，普通用户看不懂也用不上，
      // 压在地图上反而挡路名。整块用 if 收掉，而不是改透明度——
      // 不挂载就不会占位，也不会参与命中测试。
      if (this.isAdmin()) {
        this.ViewStatusBadge()
      }

      // 右侧缩放按钮单独包一层右对齐 Stack：
      // 外层已改成 TopStart（为了让角标贴左），Stack 的子节点不能各自 alignSelf，
      // 只能再嵌一层 TopEnd，两层各管一侧，互不干扰。
      Stack({ alignContent: Alignment.TopEnd }) {
        Column() {
          Text('+')
            .fontSize(22)
            .fontColor(this.mapReady === MapReadyState.READY ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
            .width(40)
            .height(40)
            .textAlign(TextAlign.Center)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(8)
            .opacity(0.94)
            .onClick(() => {
              this.onZoomIn()
            })

          Text('−')
            .fontSize(22)
            .fontColor(this.mapReady === MapReadyState.READY ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
            .width(40)
            .height(40)
            .textAlign(TextAlign.Center)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(8)
            .opacity(0.94)
            .margin({ top: 8 })
            .onClick(() => {
              this.onZoomOut()
            })
        }
        .margin({ top: TOP_BAR_RESERVED, right: 10 })
      }
      // 这层只负责把缩放按钮推到右侧，不铺满整页：
      // 铺满 + Transparent 仍会参与命中测试并抢走下层（图例/底栏）的点击，
      // 所以高度收到内容高度 + 顶部让位，宽度保持满宽（否则 TopEnd 无法把按钮推到右边）。
      .width('100%')
      .height(TOP_BAR_RESERVED + 180)
      .hitTestBehavior(HitTestMode.Transparent)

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
   * 标记点信息卡层：从地图底部弹出（2.5.3 点击识别 + 2.5.4 信息展示）。
   *
   * 单独成层的原因是层级：卡片底部的"路线 / 导航"按钮行与底部色标卡几何重叠，
   * 挂在 Z_OVERLAY 里会被色标卡（Z_TOPBAR）盖住并吃掉点击。
   *
   * 【还要让出色标卡的高度】只提层级不够——两个浮层上下叠着，色标仍然糊在按钮上。
   * 所以容器底部留出 LEGEND_BAR_RESERVED，让卡片屁股停在色标卡上沿之上，
   * 形成"信息卡在上、色标卡在下"两个独立区块，互不遮挡。
   */
  @Builder
  MarkerInfoCardLayer() {
    // 【三层结构：拦截层 / 卡片 / 蒙层】
    //   1) 拦截层（Z_MODAL_SCRIM）：全屏 Block，专门吃掉卡片外的一切触摸。
    //      它必须是"除卡片外最高的层"，否则底部 TabBar、MapOverlay 的定位按钮、
    //      导航面板这些更高的兄弟节点会继续接住触摸——实测症状就是卡片弹出后
    //      整页冻住：✕ 点不动、顶栏点不开、点地图空白也关不掉（详见常量注释）。
    //   2) 卡片（Z_MARKER_CARD_TOP）：只占卡片自身大小，往上抬一层，正常可点。
    //   3) 蒙层（正下方同级）：卡片底下的暗化，纯视觉，不吃任何触摸。
    //
    // 【历史坑，别再改回去】
    //   1. 别把拦截层改成 Transparent——卡片外拖动会直传 MapComponent；
    //   2. 别为了"只占卡片高度"去掉 .height('100%')——Stack 的 Bottom 对齐
    //      失去参照系，卡片会跑到屏幕顶部而不是底部；
    //   3. 别把卡片和拦截层放回同一个 zIndex。同层下命中测试按兄弟顺序走，
    //      而卡片之外那些更高的层照样吃触摸，问题会以"点不动"的形式复现。
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .hitTestBehavior(HitTestMode.Block)
        .zIndex(Z_MODAL_SCRIM)

      Stack({ alignContent: Alignment.Bottom }) {
        // 卡片底下的暗化：让用户一眼看出"现在是在看这张卡"。
        // 纯视觉，必须去掉命中测试，否则它会把卡片自己的按钮挡掉。
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(COLOR_SCRIM_LIGHT)
          .hitTestBehavior(HitTestMode.None)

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
          shotPixel: this.selectedMarkerShotPixel,
          shotVersion: this.selectedMarkerShotVersion,
          adminMode: this.isAdmin(),
          onUploadShot: () => {
            this.uploadCameraShot().catch((err: Object): void => {
              loge('upload camera shot threw: ' + sv(err))
            })
          },
          onRemoveShot: () => {
            this.removeCameraShot().catch((err: Object): void => {
              loge('remove camera shot threw: ' + sv(err))
            })
          },
          onToggleFavorite: () => {
            this.togglePlaceFavorite().catch((err: Object): void => {
              loge('toggle place favorite threw: ' + sv(err))
            })
          },
          onEdit: () => {
            this.onEditMarker()
          },
          onDelete: () => {
            this.onDeleteMarker()
          },
          onNavigate: () => {
            this.navigateToSelected()
          },
          onPlanRoute: () => {
            this.planRouteForSelected().catch((err: Object): void => {
              loge('plan route threw: ' + sv(err))
            })
          },
          onOpenShot: () => {
            this.openShotViewer()
          },
          onClose: () => {
            this.selectedMarker = null
          }
        })
      }
      .width('100%')
      // 必须撑满：Stack 的 Bottom 对齐以容器为参照，容器一缩卡片就跑到顶部（见上方注释）。
      .height('100%')
      // 让底部色标卡：色标卡内容高约 46vp + 上下 6/3 内边距 + 底部 8 外边距 ≈ 60，
      // 再留 8 的呼吸，取 62。不让位的话卡片按钮行会正好压在色标卡上。
      .padding({ bottom: LEGEND_BAR_RESERVED })
      // 只让卡片自己吃触摸：这一层还承担着"暗化全屏"的视觉，不能跟着一起拦截。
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
          .fontSize(TEXT_BODY)
          .fontColor(Color.White)
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .backgroundColor(COLOR_SCRIM_LIGHT)
          .borderRadius(18)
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
        } else {
          // 解码中/解码失败都给个文字态，不能是一片纯黑让人以为卡死
          Text('正在加载实景图…')
            .fontSize(TEXT_BODY)
            .fontColor(Color.White)
            .opacity(0.7)
        }
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        this.closeShotViewer()
      })

      // 底部点位名：让人知道这张图属于哪个点位
      Text(this.shotViewerTitle)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(Color.White)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor(COLOR_SCRIM_LIGHT)
        .borderRadius(SIZE_BUTTON_RADIUS)
        .margin({ bottom: 28, left: 16, right: 16 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
    .zIndex(Z_SHOT_VIEWER)
  }
}
