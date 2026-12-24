/**
 * 京行 - 地图内核封装（纯逻辑，不含 UI）
 *
 * 【为什么是 class 而不是 @Component】
 * 实测结论：MapComponent 放在独立的 @Component struct 里时（哪怕那个 struct 的 build()
 * 只有 MapComponent 一个根节点），mapCallback 可能永远不触发，而地图却能正常渲染。
 * 表现极具迷惑性：图出来了、能缩放拖动，就是拿不到 MapComponentController，
 * 导致所有程序化能力（定位跳转、缩放指令、画点）全部失效。
 *
 * 2026-11-03 真机复核补充：把 MapComponent 写进页面的 @Builder 方法里再从 build()
 * 调用，同样会出现 mapCallback 不触发（底图照常渲染、加载态永远挂着）。
 * 结论升级为：MapComponent 必须作为页面 build() 里的**直接子节点**出现，
 * 不要包 @Component，也不要包 @Builder。
 *
 * 【日志约定：一律走 logi/logw/loge，不直接调 hilog】
 * 2026-11-03 踩坑：hilog.info(domain, tag, 'x=%{public}d', value) 在 value 不是合法数字
 * （undefined / NaN）时会抛异常；而 mapCallback 是从原生层回调进来的，异常会被原生
 * 回调包装层静默吞掉，表现为"这一行之后的逻辑全部消失且无任何报错"。
 * 排查时非常容易被误读成"事件没来"。统一改成单参数 %{public}s + 提前拼好字符串，
 * 任何值都不会让日志本身失败。
 *
 * 【就绪判定：mapLoad 为主 + 健康检查兜底】
 * mapCallback 成功只代表控件对象建起来了，鉴权与首帧是之后异步做的；
 * getCameraPosition() 在鉴权失败时也能返回正常值（探针工程 PROBE-2 实测），
 * 所以它单独不能作为"地图可用"的证据。
 *
 * 2026-11-03 真机实测时序（推翻了此前"mapLoad 早于 mapCallback"的猜测）：
 *   mapCallback fired → attach（绑监听）→ 约 +220ms mapLoad → READY
 * 正常路径下 mapLoad 一定收得到。健康检查仍然保留，是因为地图加载还依赖网络与鉴权，
 * 慢路径下仍可能"事件迟迟不来"，与其让用户永远转圈，不如主动体检给出确定结论：
 *   1. mapLoad 事件到达 → 就绪（权威信号）；
 *   2. attach 后 2.5s 仍无 mapLoad → 健康检查：
 *      getCameraPosition 可用（内核活着）且 rectifyCoordinate 成功
 *      （云端鉴权可达）→ 补判就绪；
 *   3. rectifyCoordinate 返回 10026xxxxx 鉴权错误 → 显式失败
 *      （这正是 AGC 未开通地图服务时的状态，不能假装可用）；
 *   4. 网络类错误 → 继续等，看门狗 20s 到点如实报失败。
 *      （2026-11-03 真机实测：冷启动时原生引擎 8s 后仍未完成渲染线程
 *       初始化，8s 看门狗会误杀本可成功的加载，放宽到 20s。）
 *
 * 【坐标系】
 * 系统定位给的是 WGS84；底图实际使用哪种坐标系由华为地图服务决定。
 * 不做任何猜测：优先用 map.rectifyCoordinate() 问服务端"这个点应对应底图哪个坐标"，
 * 失败再回退到 map.convertCoordinate(WGS84→GCJ02) 的本地换算，
 * 都不行就如实报错，绝不把未对齐的坐标直接画到地图上造成数百米偏移。
 *
 * 依赖边界：本类不认识任何具体数据源，只通过 MapMarkerProvider 接口取点。
 */

import { common } from '@kit.AbilityKit'
import { mapCommon, map } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { image } from '@kit.ImageKit'
import {
  CANVAS_ACCENT_LIGHT,
  CANVAS_ENDPOINT_DEST,
  CANVAS_ENDPOINT_START,
  SIZE_BOTTOM_GESTURE_SAFE_AREA,
  SIZE_FLOATING_NAV_RESERVED
} from '../utils/AppTheme'
import {
  CameraClass,
  cameraClassOf,
  CameraFilterKind,
  CoordSystem,
  GeoBounds,
  GeoPoint,
  MapMarkerData,
  MapMarkerProvider,
  MarkerFetchResult,
  MarkerKind,
  matchesCameraFilter
} from '../models/MapDataSource'
import { beijingDay, isRecentlyAdded } from '../models/CameraRecency'
import { VerifyStatus } from '../models/RoadModel'
import { AvoidFailedCluster } from '../services/RouteService'
// 抽稀算法与地图引擎无关，抽到独立文件供点位管线共用
import { buildNestedLodIndexTiers, resolveLodTier } from './MarkerThinning'
import {
  BASE_DPI,
  buildIconPixels,
  buildRecentIconPixels,
  recentIconSize,
  DEFAULT_DENSITY,
  IconGlyph,
  MAX_ICON_PX,
  markerIconColor,
  markerIconGlyph,
  markerStyleKey,
  MIN_ICON_PX,
  ORDERED_STYLE_KEYS,
  parseHexColor,
  RgbColor
} from './MapIconRenderer'

const DOMAIN: number = 0x0100
const TAG: string = 'MapEngine'

/**
 * 日志出口。只接受拼好的字符串，避免 hilog 因参数类型不合法而抛异常。
 * 见文件头【日志约定】。
 */
function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

function loge(msg: string): void {
  hilog.error(DOMAIN, TAG, '%{public}s', msg)
}

/** 把任意值安全转成可打印字符串，永远不抛异常 */
function sv(value: Object): string {
  if (value === undefined) {
    return 'undef'
  }
  if (value === null) {
    return 'null'
  }
  return String(value)
}

/** 实例序号，用于区分页面是否被重建。用模块级计数器，避免静态字段初始化顺序坑。 */
let engineSeq: number = 0

/** 北京默认视野中心 */
export const BEIJING_CENTER: mapCommon.LatLng = { latitude: 40.07493, longitude: 116.32751 }

/** 北京默认缩放级别：能看全六环 */
export const BEIJING_ZOOM: number = 10.5

/**
 * 首次渲染兜底超时（毫秒）：cameraIdle 迟迟不来（定位权限弹窗、定位失败）时
 * 也按时加载点位，绝不让地图一直空着。
 */
const INITIAL_RENDER_FALLBACK_MS: number = 3000

/**
 * cameraIdle 后切换 LOD 档位的延迟（毫秒）。
 *
 * 海量点图层切档只是 setItems 原地换点集（同进程、无图标回传），成本很低；
 * 保留一小段延迟是为了让相机落定后再换点，并把连续缩放合并成一次切换。
 */
const CAMERA_IDLE_RENDER_DELAY_MS: number = 80

/**
 * 标记图标尺寸（vp，像素单位与 vp 一致）。
 * 统一"圆形底色 + 白色图形"样式：摄像头点位内嵌白色摄像头图形，
 * 区域提示内嵌白色定位图形（不用摄像头图形，避免误解为执法点），
 * 颜色按 A/B/C/D 分类着色，功能图标按不小于 24vp 绘制。
 */
const MARKER_DOT_SIZE: number = 24

/** 搜索结果高亮靶心图标尺寸（vp），大于普通圆点以示区分 */
const HIGHLIGHT_DOT_SIZE: number = 24
/** 圆点内芯与光晕的半径差（vp），即白边宽度 */
const MARKER_DOT_RING: number = 2

/**
 * 路线折线配色（ARGB）。
 *
 * 【为什么是"白描边 + 蓝线芯"双层】底图里灰色道路、浅色街区、水系都偏灰白，
 * 单层蓝色线在浅色底图上对比度不足，缩远后几乎糊成一条。主流地图（高德/百度/
 * 花瓣）都用地色描边把线从底图上"抠"出来，这里用白色描边（比深色描边更贴合
 * 浅色底图，也不会在夜间深色底图上变成一条黑边）。描边比线芯宽 4vp，两侧各露
 * 2vp，视觉上是一条干净的白边蓝线。
 */
const ROUTE_LINE_MAIN_COLOR: number = 0xFF1A73E8
const ROUTE_LINE_MAIN_CASING_COLOR: number = 0xFFFFFFFF
const ROUTE_LINE_ALT_COLOR: number = 0xCC8E9AA6
const ROUTE_LINE_ALT_CASING_COLOR: number = 0xE6FFFFFF
/** 路线折线宽度（vp）：主选粗、备选细，视觉区分主备方案 */
const ROUTE_LINE_MAIN_WIDTH: number = 14
const ROUTE_LINE_ALT_WIDTH: number = 9
/** 描边宽度 = 线芯 + 4vp（每侧露出 2vp） */
const ROUTE_LINE_CASING_EXTRA_WIDTH: number = 4
/**
 * 路线层级：描边在下、线芯在上，且整体高于全部标记点（标记 zIndex 默认 0），
 * 保证路口密集处线不会被图标盖断。主选与备选各自一组，主选数值更大。
 */
const ROUTE_Z_ALT_CASING: number = 100
const ROUTE_Z_ALT_LINE: number = 101
const ROUTE_Z_MAIN_CASING: number = 110
const ROUTE_Z_MAIN_LINE: number = 111

/**
 * 路线端点图钉（起 / 终）的尺寸与层级。
 *
 * 【为什么图钉的 zIndex 要高于折线】折线是 100+，本来就压在所有标记点之上
 * （见上面 ROUTE_Z_* 的说明），目的是让密集路口的线不被摄像头图标切断。
 * 端点图钉如果沿用标记默认的 0，尖端会被 14vp 宽的线芯盖住，看着像悬空色块。
 * 给它 120，线端藏进图钉底部，视觉上"这条线从这个钉接到那个钉"。
 */
const ROUTE_ENDPOINT_PIN_WIDTH: number = 34
const ROUTE_ENDPOINT_PIN_HEIGHT: number = 44
const ROUTE_Z_ENDPOINT_MARKER: number = 120
/** 尖端在图标高度上的位置（图钉尖对准坐标点，不是图标中心） */
const ROUTE_ENDPOINT_ANCHOR_V: number = 0.95

/**
 * 应用内导航：已行驶段置灰、未行驶段亮蓝，剩余段再叠一层白描边。
 * 进度切片与主选线同宽同色，切换"规划 → 导航"时视觉不跳变。
 */
const ROUTE_LINE_NAV_BASE_COLOR: number = 0xFFBFC8D2
const ROUTE_LINE_NAV_REMAIN_CASING_COLOR: number = 0xFFFFFFFF
const ROUTE_LINE_NAV_HEAD_COLOR: number = 0xFF1A73E8
const ROUTE_LINE_NAV_HEAD_WIDTH: number = 14

/** 弧长折算用的地球近似半径（米）与弧度换算（导航进度描线切片用） */
const NAV_EARTH_RADIUS_M: number = 6371000
const NAV_DEG_TO_RAD: number = Math.PI / 180

/** 规避失败红圈样式（ARGB）：红描边 + 低透明红填充，圈出无法避开的在拍点位簇 */
const AVOID_FAIL_CIRCLE_STROKE: number = 0xFFE64340
const AVOID_FAIL_CIRCLE_FILL: number = 0x26E64340
const AVOID_FAIL_CIRCLE_STROKE_WIDTH: number = 6

/**
 * 失败点位徽标的边长（vp）。
 *
 * 【为什么除了红圈还要一个徽标】红圈是**地理尺寸**的（半径 22~34 米，只圈住
 * 设备本体，见 RouteService 的 AVOID_FAIL_CIRCLE_*）。路线总览时整条路线十几
 * 公里铺满一屏，1 像素折合几十米，44~68 米直径的圈只有 1~2 像素——等于看不见，
 * 用户得手动放大才找得到"哪里没避开"，而红圈存在的意义恰恰是"一眼看出失败了"。
 *
 * 徽标走 marker 图标，尺寸按 vp 固定、不随缩放变化，所以任何比例尺下都在。
 * 分工：徽标负责"这里有失败"（可发现性），红圈负责"具体是哪台设备"（精确性）。
 *
 * 【为什么不是实心红圆】地图上几千个摄像头点位本身就是"红底白相机"的实心圆盘，
 * 尺寸也接近，实心红徽标混在里面认不出来（实测截图几乎同色同大小）。
 * 徽标做成"白盘 + 红环 + 红字"，与点位图标颜色正好反过来、轮廓又是环不是盘，
 * 两个维度同时拉开距离。
 */
const AVOID_FAIL_BADGE_SIZE: number = 36
/**
 * 徽标层级：高于路线折线（100~111，否则被线盖住），
 * 略低于端点图钉（120，起终点是路线的锚，优先级更高）。
 */
const AVOID_FAIL_BADGE_Z: number = 119

/** "我的位置"标记优先级，高于全部业务点位 */
const MY_LOCATION_PRIORITY: number = 0

/** 看门狗：超过该时长仍未就绪就判定失败，给出可操作的提示 */
const WATCHDOG_MS: number = 20000

/** 健康检查：attach 后等这么久还没收到 mapLoad 就开始主动体检 */
const HEALTH_DELAY_MS: number = 2500
/** 健康检查最多尝试次数（覆盖 mapCallback 未回调 / 内核未起 / 网络慢三种情况） */
const HEALTH_MAX_ATTEMPTS: number = 7

/**
 * 真正与"鉴权/开通状态"相关的 Map Kit 错误码（ArkTS API 错误码表）：
 * 1002600003 = App authentication failed（身份校验失败）
 * 1002600004 = The Map permission is not enabled（未开通地图服务）
 * 注意：1002600013 = 当前路由地未知，属于网络类可重试错误，不能当鉴权失败报给用户。
 */
const MAP_ERR_AUTH_FAILED: number = 1002600003
const MAP_ERR_NOT_ENABLED: number = 1002600004

/** 地图可用性状态 */
export enum MapReadyState {
  INITIALIZING = 'initializing',
  READY = 'ready',
  FAILED = 'failed'
}

/** 地图当前视野状态，回写给页面层 */
export interface MapViewState {
  zoom: number
  center: GeoPoint
}

/** 指令类型 */
export enum MapCommandType {
  NONE = 'none',
  /** 回到北京默认视野 */
  RESET = 'reset',
  /** 移动到指定坐标（必须是底图坐标系，即已对齐的坐标） */
  MOVE_TO = 'move_to',
  /** 放大 */
  ZOOM_IN = 'zoom_in',
  /** 缩小 */
  ZOOM_OUT = 'zoom_out'
}

/** 一条地图指令。seq 每次递增，用于去重触发。 */
export interface MapCommand {
  type: MapCommandType
  seq: number
  /** MOVE_TO 时的目标坐标 */
  target?: GeoPoint
  /** MOVE_TO 时的目标缩放级别 */
  zoom?: number
}

export const EMPTY_COMMAND: MapCommand = { type: MapCommandType.NONE, seq: 0 }

/** 定位后把"我的位置"落到地图上的结果。每一项都如实，不合并成功与失败。 */
export interface MyLocationResult {
  /** 相机是否成功移动 */
  moved: boolean
  /** "我的位置"标记是否成功画上 */
  marked: boolean
  /** 对齐到底图坐标系后的坐标，转换失败时为 undefined */
  mapCoord?: GeoPoint
  /** 失败原因（成功时为空字符串） */
  message: string
}

/** 点击底图建筑物/POI 的命中信息（坐标为底图坐标系） */
export interface MapPoiHit {
  /** Map Kit 的 POI ID */
  id: string
  /** POI 名称 */
  name: string
  /** 位置 */
  position: GeoPoint
}

/**
 * 地图内核包装。
 *
 * 页面在 mapCallback 里 `engine.attach(ctrl)`，之后所有操作都走 engine。
 * 页面通过 engine 的几个 on* 回调把状态写回自己的 @State。
 */
export class MapEngine {
  readonly uid: number = ++engineSeq

  onReadyStateChange: (state: MapReadyState, detail: string) => void = () => {}
  onViewStateChange: (state: MapViewState) => void = () => {}
  /** 点击数据源标记时回调完整点位数据（含名称、类型、描述） */
  onMarkerClick: (data: MapMarkerData) => void = () => {}
  /** 点击底图上的建筑物/POI 时回调（非本应用添加的地图要素） */
  onPoiClick: (poi: MapPoiHit) => void = () => {}
  /** 长按地图空白处时回调（坐标为底图坐标系） */
  onMapLongClick: (point: GeoPoint) => void = () => {}
  /** 单击地图空白处时回调（坐标为底图坐标系） */
  onMapClick: (point: GeoPoint) => void = () => {}
  /** 地图上数据源标记数量变化时回调（添加/清除/刷新后） */
  onMarkerCountChange: (count: number) => void = () => {}

  private ctrl: map.MapComponentController | undefined = undefined
  /**
   * 生命周期代际：attach/dispose/resetForReload 每次递增。
   * 健康检查在 await 坐标转换期间、事件回调在重载之后触发时，
   * 捕获的旧代际与当前不一致就说明控制器已换/页面已销毁，
   * 旧回调不得再把新生命周期标 READY 或触发旧视口加载。
   */
  private lifecycleSeq: number = 0
  private ready: MapReadyState = MapReadyState.INITIALIZING
  private detail: string = ''
  /** 路线模式当前画在图上的折线（备选 + 主选），退出/重画时整体移除 */
  private routePolylines: Array<map.MapPolyline> = []
  /**
   * 路线端点图钉（起 / 终）。随 clearRouteLines 一起清（退出路线模式/切换方案）。
   * 导航过程中不会被动到：导航描线走 beginNavProgressLine / updateNavProgressLine，
   * 只碰自己那三条线，不经过 clearRouteLines。
   * 起点图钉只在"手改过起点"时才放：起点默认是当前位置，那里已经有蓝色定位点，
   * 再压一个绿钉是重复信息。
   */
  private routeDestMarker: map.Marker | undefined = undefined
  private routeOriginMarker: map.Marker | undefined = undefined
  private routeDestIcon: image.PixelMap | undefined = undefined
  private routeOriginIcon: image.PixelMap | undefined = undefined
  /**
   * 导航描线的三条线：描边（整条）/ 已走段（整条）/ 剩余段。
   * 导航开始时建一次，之后每次进度更新只对剩余段 setPoints——不重建，才不会闪。
   */
  private navCasingLine: map.MapPolyline | undefined = undefined
  private navBaseLine: map.MapPolyline | undefined = undefined
  private navHeadLine: map.MapPolyline | undefined = undefined
  /** 规避失败时圈出的在拍点位簇红圈，切换方案/退出路线模式时移除 */
  private avoidCircles: Array<map.MapCircle> = []
  /** 与红圈同位置的失败徽标（屏幕尺寸恒定，缩放后依然可见） */
  private avoidBadges: Array<map.Marker> = []
  /** 失败徽标的像素图，首次绘制后复用 */
  private avoidBadgeIcon: image.PixelMap | undefined = undefined
  /** 红圈绘制代际：addCircle 返回前发生清理时，迟到句柄立即移除 */
  private avoidDrawSeq: number = 0
  private watchdogTimer: number = -1
  private healthTimer: number = -1
  private healthAttempt: number = 0
  private lastCommandSeq: number = 0
  private markersEnabled: boolean = true
  private trafficEnabled: boolean = false
  /**
   * 当前底图类型（Map Kit 自带"地图图层"：标准/地形/卫星/混合）。
   * 记住选择是为了地图重载（销毁重建）后能恢复，不回退到默认标准图。
   */
  private mapType: mapCommon.MapType = mapCommon.MapType.STANDARD
  /** 摄像头类别筛选：渲染前按它过滤数据源点位（自定义点位不受影响） */
  private recentOnly: boolean = false
  private recencyDay: number = beijingDay(Date.now())
  private cameraFilter: CameraFilterKind = CameraFilterKind.ALL
  private provider: MapMarkerProvider | null = null
  /** 用于 rectifyCoordinate 的上下文，页面在 aboutToAppear 里注入 */
  private context: common.Context | undefined = undefined
  /** 屏幕密度，生成点位图标时按它把 vp 换算成物理像素；取不到时用 DEFAULT_DENSITY */
  private displayDensity: number = DEFAULT_DENSITY

  /** "我的位置"标记。独立于数据源标记，不受图层开关影响（定位到了就该显示）。 */
  private myLocationMarker: map.Marker | undefined = undefined
  /** 放置"我的位置"标记时使用的坐标（底图坐标系），点击标记时用于组装信息 */
  private myLocationMarkerPos: GeoPoint | undefined = undefined
  /** Map Kit 自带"我的位置"图层（蓝色定位点）是否已开启。开启后不再重复画自定义标记。 */
  private myLocationLayerOn: boolean = false
  /**
   * 应用当前是否在前台。由页面根据 EntryAbility 的前后台信号写入。
   * 退后台必须关掉"我的位置"图层——连续定位与方向跟随都会持有定位/传感器资源，
   * 应用市场按"应用退后台禁止使用传感器"直接驳回（见 setForeground）。
   */
  private foreground: boolean = true
  /**
   * 用户是否已同意隐私政策。**初值必须是 false**。
   *
   * 定位图层不是纯视觉开关——setMyLocationEnabled(true) 会让 Map Kit 在
   * mapservice 进程里持续取位置。用户同意隐私政策前打开它，等于"同意前
   * 获取位置"，应用市场按审核 7.5 直接判严重违规（2026-12-02 被驳回过一次）。
   * 同意后由页面调 setPrivacyAgreed(true) 恢复。
   */
  private privacyAgreed: boolean = false
  /** 圆点图标缓存（颜色 → PixelMap），密集点位复用同一份图标，不逐点重画 */
  private dotIconCache: Map<string, image.PixelMap> = new Map<string, image.PixelMap>()
  /**
   * WGS84 → 底图坐标的对齐缓存（坐标串 → 对齐结果）。
   * 【为什么必须缓存】对齐走的是 map.rectifyCoordinate，那是一次服务端调用；
   * 点位坐标永远不变，却每次重渲染都要重新问一遍——它一旦慢（真机走网络时
   * 可能是几百毫秒到秒级），整个点位刷新就被它拖住，表现就是"点位半天不出来"。
   * 按坐标串缓存后，同一批点位只在第一次渲染付一次代价。
   * 【容量上限】只进不出会随使用缓慢累积（数百 KB 级），写满上限整体清空：
   * 点位坐标不变，清空后按需重算即可，代价可控。
   */
  private rectifyCache: Map<string, mapCommon.LatLng> = new Map<string, mapCommon.LatLng>()
  /** 对齐缓存容量上限：数据集点位量级为几千，上限留足余量又封住增长 */
  private static readonly RECTIFY_CACHE_MAX: number = 4000
  /**
   * 数据源点位的常驻海量点图层（按「颜色+图形+新增角标」分桶，常规样式至多 9 个）。
   * 图标只在创建图层时传一次；缩放/平移不产生任何跨进程图标回调。
   */
  private massOverlays: Map<string, map.MassPointOverlay> = new Map<string, map.MassPointOverlay>()
  /** 点位 id → 点位数据。点击回调里按 itemId 直接回查 */
  private massItemData: Map<string, MapMarkerData> = new Map<string, MapMarkerData>()
  private massOverlaySeq: number = 0
  /** 当前已落地的 LOD 档位（-1 = 尚未落地）与对应数据源/筛选，用于判定是否需要重绘 */
  private currentLodTier: number = -1
  private lodAppliedSrc: MapMarkerData[] | null = null
  private lodAppliedFilter: CameraFilterKind = CameraFilterKind.ALL
  /** 三档嵌套 LOD 点集缓存（数据源数组 + 筛选未变时复用） */
  private lodCacheSrc: MapMarkerData[] | null = null
  private lodCacheFilter: CameraFilterKind = CameraFilterKind.ALL
  private lodCacheTiers: Array<Array<MapMarkerData>> | null = null
  /** 聚合图层内的数据源点位数 */
  private clusterItemCount: number = 0
  /** 聚合同步序号：防止多次 syncMarkers 并发交错导致旧结果覆盖新结果 */
  private clusterSyncSeq: number = 0
  /**
   * 点位请求序号：renderMarkers 发起 fetch 之前分配。
   * 慢旧视口的 fetch 晚完成时会拿到比快新视口更大的序号（若在完成后分配），
   * 导致旧数据清除并覆盖新视口点位；提前分配后，fetch 完成时先比对序号，
   * 不是最新的请求直接丢弃，无权调用 applyEmpty/syncMarkers。
   */
  private markerRequestSeq: number = 0
  /**
   * 路线折线绘制代际：showRouteLines/beginNavProgressLine/clearRouteLines/dispose
   * 每次调用都递增。addPolyline 是异步的，清理后旧绘制仍可能继续向
   * routePolylines 追加句柄——捕获序号的旧绘制在每个 await 后校验，
   * 失效时立即移除刚创建的句柄并返回。
   */
  private routeDrawSeq: number = 0
  /** 首次渲染挂起中：等 cameraIdle（定位把相机带到目标位置）触发首刷，避免先按默认城市视野慢加载 */
  private initialRenderPending: boolean = false
  /** 首次渲染兜底定时器 id */
  private initialRenderTimer: number = -1
  /** cameraIdle 重建的合并定时器 id（见 CAMERA_IDLE_RENDER_DELAY_MS） */
  private idleRenderTimer: number = -1
  /** 本轮被合并掉的 idle 次数，只用于日志 */
  private idleRenderCoalesced: number = 0
  /** 搜索结果高亮标记（临时 UI 提示，不属于数据点位/用户点位，不参与计数） */
  private highlightMarker: map.Marker | undefined
  /** 搜索结果高亮图标（靶心样式，单例缓存） */
  private highlightIcon: image.PixelMap | undefined
  /** 手动途经点标记（与路线面板联动，按添加顺序编号） */
  private viaWaypointMarkers: Array<map.Marker> = []
  /** 手动避让点标记（与路线面板联动，按添加顺序编号，琥珀色与途经点的品牌蓝区分） */
  private avoidPointMarkers: Array<map.Marker> = []

  /** 当前是否已就绪。页面用它决定按钮是否可点。 */
  isReady(): boolean {
    return this.ready === MapReadyState.READY
  }

  getReadyState(): MapReadyState {
    return this.ready
  }

  /** 当前已画上的数据源标记数量（"我的位置"标记不计入）。 */
  markerCount(): number {
    return this.clusterItemCount
  }

  /** 调试用：内部状态的可读快照 */
  debugSnapshot(): string {
    return 'e' + this.uid + ' ' + this.ready + '/' + (this.ctrl === undefined ? 'noctrl' : 'ctrl')
  }

  /** 页面在 aboutToAppear 里注入上下文（rectifyCoordinate 需要） */
  setContext(context: common.Context): void {
    this.context = context
    try {
      // screenDensity 是 DPI（本机实测 640），vp→px 的缩放比 = DPI / 160。
      // 直接把 DPI 当缩放比用会让图标边长放大 160 倍，构建像素数组时卡死主线程。
      const dpi: number = context.resourceManager.getDeviceCapabilitySync().screenDensity
      if (dpi !== undefined && dpi > 0) {
        this.displayDensity = dpi / BASE_DPI
      }
    } catch (err) {
      logw('read screenDensity failed, use default: ' + sv(err))
    }
    logi('display density=' + this.displayDensity)
  }

  /**
   * 绑定控制器并绑定地图事件。
   * 只做绑定，不做任何"看起来就绪"的判定——就绪只由 mapLoad 事件宣布。
   *
   * 内部每一步都独立 try/catch：这里是从原生回调栈进来的，
   * 任何一处抛异常都会被原生层静默吞掉，导致后面全部逻辑"人间蒸发"。
   */
  attach(ctrl: map.MapComponentController): void {
    // 新控制器 = 新生命周期：旧控制器的事件/健康检查回调全部作废
    this.lifecycleSeq += 1
    const attachSeq: number = this.lifecycleSeq
    this.ctrl = ctrl
    logi('attach uid=' + this.uid + ' seq=' + attachSeq)
    try {
      this.bindEvents(ctrl)
    } catch (err) {
      loge('bindEvents threw: ' + sv(err))
    }
    try {
      ctrl.setTrafficEnabled(this.trafficEnabled)
    } catch (err) {
      logw('setTrafficEnabled on attach failed: ' + sv(err))
    }
    // 恢复用户上一次选择的底图类型（默认 STANDARD 时也无副作用）
    try {
      ctrl.setMapType(this.mapType)
    } catch (err) {
      logw('setMapType on attach failed: ' + sv(err))
    }
    // 启用 Map Kit 内置"回到当前位置"按钮：
    // 它在地图上常驻右下角（系统默认位置）。
    //
    // 【权限必须由应用申请，SDK 不会代劳】SDK 跑在独立 mapservice 进程里，
    // 拿不到应用的 UIAbility 上下文，无法替应用拉起权限弹窗——
    // 未授权时点击内置按钮 SDK 只会静默失败（表现就是"点了没反应"）。
    // 权限申请由下方 myLocationButtonClick 回调交给应用层处理
    // （见 MapEngineBindings.onNativeMyLocationClick → autoLocate(false)）。
    //
    // 【必须同时开 myLocationEnabled】只开 setMyLocationControlsEnabled(true)
    // 按钮会显示但点击没反应——SDK 内部要拿到定位图层开启状态才响应点击。
    // 未授予权限时调用 setMyLocationEnabled(true) 是安全的：不会自动弹框。
    // 【隐私门禁】未同意隐私政策时不显示定位按钮。
    // 控件本身不取位置，但未同意状态下界面里不该出现任何定位入口——
    // 用户误点会触发权限申请，同样算"同意前申请权限"（审核 7.5）。
    try {
      ctrl.setMyLocationControlsEnabled(this.privacyAgreed)
    } catch (err) {
      logw('setMyLocationControlsEnabled failed: ' + sv(err))
    }
    // 地图画布向下延伸了底部手势区（SIZE_BOTTOM_GESTURE_SAFE_AREA）并铺到底栏下供液态玻璃折射，
    // 通过 setPadding 将内置定位按钮与华为地图 Logo 上移避开手势区与悬浮胶囊
    try {
      ctrl.setPadding({
        left: 0,
        top: 0,
        right: 0,
        bottom: Math.round((SIZE_FLOATING_NAV_RESERVED + SIZE_BOTTOM_GESTURE_SAFE_AREA) * this.displayDensity)
      })
    } catch (err) {
      logw('setPadding failed: ' + sv(err))
    }
    this.myLocationLayerOn = true
    this.applyMyLocationLayer(ctrl)

    // 内置按钮点击回调：SDK 不申请权限也不定位（未授权时），
    // 一切交给应用层（onNativeMyLocationClick → autoLocate(false)）。
    try {
      ctrl.on('myLocationButtonClick', () => {
        this.handleNativeMyLocationClick()
      })
    } catch (err) {
      logw('on myLocationButtonClick failed: ' + sv(err))
    }
    // mapLoad 可能已在控制器回调前派发完（缓存命中的快路径），健康检查兜底
    try {
      this.scheduleHealthCheck(attachSeq)
    } catch (err) {
      loge('scheduleHealthCheck threw: ' + sv(err))
    }
  }

  /** 控件创建失败时调用，直接进失败态 */
  markControlFailed(detail: string): void {
    this.fail(detail)
  }

  /**
   * 武装看门狗。页面 aboutToAppear 与地图重载后都要调用。
   * 关键点：即使 mapCallback 一直不回调（ctrl 拿不到），看门狗照样生效，
   * 页面不会永远停在"地图加载中"。
   */
  armWatchdog(): void {
    if (this.watchdogTimer !== -1) {
      clearTimeout(this.watchdogTimer)
      this.watchdogTimer = -1
    }
    if (this.ready !== MapReadyState.INITIALIZING) {
      return
    }
    this.watchdogTimer = setTimeout(() => {
      this.watchdogTimer = -1
      if (this.ready === MapReadyState.INITIALIZING) {
        this.fail('地图加载超时，请检查网络后重试')
      }
    }, WATCHDOG_MS)
  }

  /** 页面销毁时清理，避免动画/定时器在组件销毁后继续跑 */
  dispose(): void {
    // 生命周期代际 +1：旧控制器的事件/健康检查回调一律作废
    this.lifecycleSeq += 1
    // 绘制代际 +1：dispose 后还在 await 的折线绘制不得再登记句柄
    this.routeDrawSeq += 1
    this.markerRequestSeq += 1
    this.clusterSyncSeq += 1
    this.clearRouteLines()
    this.clearAvoidFailureCircles()
    this.clearTimers()
    this.applyEmpty()
    this.clearSearchHighlight()
    this.removeMyLocationMarker()
    this.releaseDotIcons()
    this.releaseHighlightIcon()
    this.releaseEndpointIcons()
    this.releaseAvoidBadgeIcon()
    // 对齐缓存与聚合点击数据表随页面销毁一起释放：
    // 只进不出的 Map 属慢速内存爬升，违背"页面销毁即释放"的清理纪律
    this.rectifyCache.clear()
    this.massItemData.clear()
    this.clusterItemCount = 0
    const ctrl = this.ctrl
    if (ctrl !== undefined) {
      try {
        ctrl.clear()
      } catch (err) {
        logw('clear on dispose failed: ' + sv(err))
      }
    }
    this.ctrl = undefined
    this.ready = MapReadyState.INITIALIZING
    this.detail = ''
  }

  /**
   * 重载地图前的状态复位（配合页面对 MapComponent 的销毁重建）。
   * 与 dispose 的区别：不清 provider / 开关等配置，只是回到"等待新控制器"的状态。
   */
  resetForReload(): void {
    // 生命周期代际 +1：旧控制器的事件/健康检查回调一律作废
    this.lifecycleSeq += 1
    // 绘制代际 +1：重载后旧控制器的折线绘制一律失效
    this.routeDrawSeq += 1
    this.markerRequestSeq += 1
    this.clusterSyncSeq += 1
    this.clearRouteLines()
    this.clearAvoidFailureCircles()
    this.clearTimers()
    this.applyEmpty()
    this.removeMyLocationMarker()
    this.ctrl = undefined
    this.ready = MapReadyState.INITIALIZING
    this.detail = ''
    this.lastCommandSeq = 0
    this.healthAttempt = 0
  }

  // ==============================
  // 就绪判定
  // ==============================

  private clearTimers(): void {
    if (this.watchdogTimer !== -1) {
      clearTimeout(this.watchdogTimer)
      this.watchdogTimer = -1
    }
    if (this.healthTimer !== -1) {
      clearTimeout(this.healthTimer)
      this.healthTimer = -1
    }
    if (this.idleRenderTimer !== -1) {
      clearTimeout(this.idleRenderTimer)
      this.idleRenderTimer = -1
    }
    // 首刷兜底定时器也必须在 dispose/reload 时撤掉：它只在 markReady 时武装一次，
    // 漏撤就会在页面销毁后仍持有整个 MapEngine（含已释放的图标与控制器），
    // 3 秒后再跑一遍取点逻辑。挂起态一并复位，避免新控制器接手时沿用旧标记。
    this.clearInitialRenderTimer()
    this.initialRenderPending = false
  }

  /**
   * 健康检查调度与执行。
   *
   * 为什么不能只等 mapLoad：快路径下事件可能在监听绑定前就派发完。
   * 为什么不能只靠 getCameraPosition：鉴权失败时它照样返回正常值（PROBE-2 实测）。
   * 所以这里组合两个信号：内核活着（camera 可读）+ 云端可达且鉴权通过（rectify 成功）。
   */
  private scheduleHealthCheck(lifeSeq?: number): void {
    if (this.healthTimer !== -1) {
      clearTimeout(this.healthTimer)
      this.healthTimer = -1
    }
    const seq: number = lifeSeq === undefined ? this.lifecycleSeq : lifeSeq
    this.healthTimer = setTimeout(() => {
      this.healthTimer = -1
      this.runHealthCheck(seq).catch((err: Object) => {
        loge('runHealthCheck threw: ' + sv(err))
      })
    }, HEALTH_DELAY_MS)
  }

  private async runHealthCheck(lifeSeq: number): Promise<void> {
    // 代际不符：重载/销毁已经把这一轮健康检查作废，旧控制器不得再干预新生命周期
    if (lifeSeq !== this.lifecycleSeq) {
      logi('health check dropped: stale lifecycle seq=' + lifeSeq + ' current=' + this.lifecycleSeq)
      return
    }
    if (this.ready !== MapReadyState.INITIALIZING) {
      return
    }
    const ctrl = this.ctrl
    logi('health check #' + (this.healthAttempt + 1) + ' ctrl=' +
      (ctrl === undefined ? 'undef' : 'ok') + ' ctx=' +
      (this.context === undefined ? 'undef' : 'ok'))

    // 情况一：mapCallback 一直没回调（组件结构写错时的典型症状）
    if (ctrl === undefined) {
      this.healthAttempt += 1
      if (this.healthAttempt >= HEALTH_MAX_ATTEMPTS) {
        this.fail('地图控件初始化异常，请点击下方"重载地图"重试')
      } else {
        this.scheduleHealthCheck(lifeSeq)
      }
      return
    }

    // 情况二：内核还没起来，再给一轮机会
    let cameraOk: boolean = false
    try {
      const pos: mapCommon.CameraPosition = ctrl.getCameraPosition()
      cameraOk = pos !== undefined && pos.target !== undefined
    } catch (err) {
      logw('health check: getCameraPosition threw ' + sv(err))
      cameraOk = false
    }
    if (!cameraOk) {
      this.healthAttempt += 1
      if (this.healthAttempt >= HEALTH_MAX_ATTEMPTS) {
        this.fail('地图引擎长时间未就绪，请点击下方"重载地图"重试')
      } else {
        this.scheduleHealthCheck(lifeSeq)
      }
      return
    }

    // 情况三：内核活着，但 mapLoad 一直没来——问云端要鉴权结论
    if (this.context !== undefined) {
      try {
        const ask: Array<mapCommon.CoordinateLatLng> = [
          { coordinateType: mapCommon.CoordinateType.WGS84, location: BEIJING_CENTER }
        ]
        const out: Array<mapCommon.CoordinateLatLng> = await map.rectifyCoordinate(this.context, ask)
        // await 期间可能发生重载/销毁：代际与控制器身份都要重新确认，
        // 否则旧控制器会把新生命周期错误标记为 READY
        if (lifeSeq !== this.lifecycleSeq || this.ctrl !== ctrl) {
          logi('health catch-up dropped: lifecycle changed during rectify')
          return
        }
        if (out !== undefined && out.length > 0 && out[0].location !== undefined) {
          logi('health catch-up: kernel alive + cloud auth ok, mapLoad missed (race)')
          this.markReady(ctrl, 'health catch-up')
          return
        }
        logw('health check: rectify returned empty, keep waiting')
      } catch (err) {
        if (lifeSeq !== this.lifecycleSeq || this.ctrl !== ctrl) {
          logi('health failure dropped: lifecycle changed during rectify')
          return
        }
        const e = err as BusinessError
        if (e.code === MAP_ERR_AUTH_FAILED || e.code === MAP_ERR_NOT_ENABLED) {
          this.fail('地图服务鉴权未通过（错误码 ' + sv(e.code) + '），请检查 AGC 地图服务配置与签名')
          return
        }
        logw('health check: rectify failed ' + sv(e.code) + ' ' + sv(e.message) + ', keep waiting')
      }
    } else {
      logw('health check: no context injected, cannot verify cloud auth')
    }

    // 网络/其他原因：不算失败，继续等下一轮或看门狗
    if (lifeSeq !== this.lifecycleSeq || this.ctrl !== ctrl) {
      return
    }
    this.healthAttempt += 1
    if (this.healthAttempt >= HEALTH_MAX_ATTEMPTS) {
      this.fail('地图加载超时，请检查网络后重试')
    } else {
      this.scheduleHealthCheck(lifeSeq)
    }
  }

  private markReady(ctrl: map.MapComponentController, source: string): void {
    if (this.ready === MapReadyState.READY) {
      return
    }
    if (this.ready === MapReadyState.FAILED) {
      // 迟到的 mapLoad 仍然是成功，允许从失败态恢复
      logi('late mapLoad after FAIL, recovering')
    }
    this.clearTimers()
    this.ready = MapReadyState.READY
    this.detail = ''
    logi('[READY] source=' + source)
    this.onReadyStateChange(MapReadyState.READY, '')
    this.pushViewState(ctrl)
    // 【就绪即画，不等定位】原实现挂起首刷、等定位把相机带走后由 cameraIdle 加载，
    // 等不到就走 3 秒兜底——用户看到的就是"地图出来了、点位半天不来"。
    // 现在地图就绪时视口已经可用，直接按当前视口画一遍（实测 40~50ms，
    // 全城点位走三档 LOD 海量点图层，首刷只建 5 个常驻图层）。
    this.scheduleInitialRender()
  }

  private fail(text: string): void {
    if (this.ready !== MapReadyState.INITIALIZING) {
      return
    }
    loge('map failed: ' + text)
    this.clearTimers()
    this.ready = MapReadyState.FAILED
    this.detail = text
    this.onReadyStateChange(MapReadyState.FAILED, text)
  }

  // ==============================
  // 事件
  // ==============================

  private bindEvents(ctrl: map.MapComponentController): void {
    const events = ctrl.getEventManager()
    logi('bindEvents: eventManager=' + (events === undefined ? 'undef' : 'ok'))

    events.on('mapLoad', () => {
      // 旧控制器迟到的 mapLoad 不得把新生命周期标 READY（重载后两个控制器并存）
      if (this.ctrl !== ctrl) {
        logi('event mapLoad dropped: stale controller')
        return
      }
      logi('event mapLoad')
      this.markReady(ctrl, 'mapLoad event')
    })

    events.on('cameraIdle', () => {
      // 同上：旧控制器的 cameraIdle 不得触发新生命周期的视口加载
      if (this.ctrl !== ctrl) {
        return
      }
      this.pushViewState(ctrl)
      this.onCameraIdle(ctrl)
    })

    logi('bindEvents: mapLoad + cameraIdle registered')

    events.on('markerClick', (marker: map.Marker) => {
      if (this.ctrl !== ctrl) {
        return
      }
      if (this.myLocationMarker !== undefined && marker.getId() === this.myLocationMarker.getId()) {
        const pos = this.myLocationMarkerPos
        if (pos !== undefined) {
          const myLocData: MapMarkerData = {
            id: 'my_location',
            title: '我的位置',
            subtitle: '系统定位',
            position: pos,
            kind: MarkerKind.CUSTOM,
            verifyStatus: VerifyStatus.VERIFIED,
            description: '当前设备所在位置（系统定位）',
            sourceLabel: '系统定位',
            updatedAt: 0
          }
          this.onMarkerClick(myLocData)
        }
        return
      }
    })

    logi('bindEvents: markerClick registered')

    // 数据源点位点击：海量点图层直接回传 itemId，O(1) 回查，不再靠坐标串反查
    events.on('massPointOverlayClick', (overlay: map.MassPointOverlay, item: mapCommon.MassPointItem) => {
      if (this.ctrl !== ctrl) {
        return
      }
      try {
        const data: MapMarkerData | undefined = this.massItemData.get(item.itemId)
        if (data !== undefined) {
          this.onMarkerClick(data)
        } else {
          logw('mass point click: item not resolvable, id=' + sv(item.itemId))
        }
      } catch (err) {
        loge('massPointOverlayClick handler threw: ' + sv(err))
      }
    })

    /*
     * 点击底图上的建筑物/POI。
     *
     * 【为什么必须自己接】Map Kit 的 poiClick 只是一个纯事件，SDK 不会为它
     * 渲染任何内置信息面板——实测把这里的监听摘掉后，点建筑、点 POI 图标
     * 前后两张截图逐像素完全一致，界面没有任何反应。所谓"地图默认地标信息"
     * 在这个 SDK 里并不存在，只能由应用侧画。
     * 所以这里继续接住事件，但页面侧改走"底图要素"的轻量展示（不带核实徽标、
     * 不带路线/导航），与本应用点位（摄像头/手动标记/短信标注）的富卡片分开。
     */
    // 【每个带参回调都要自己 try/catch】这几个回调是从原生事件栈进来的，
    // 内部一旦抛异常会被原生层静默吞掉，表现为"事件根本没派发"——
    // 排查时极易误判成 SDK 不支持。日志里必须留得下痕迹。
    events.on('poiClick', (poi: mapCommon.Poi) => {
      if (this.ctrl !== ctrl) {
        return
      }
      try {
        logi('event poiClick: id=' + sv(poi.id) + ' name=' + sv(poi.name))
        this.onPoiClick({
          id: poi.id,
          name: poi.name,
          // 底图要素坐标即底图坐标系，直接使用，不做二次换算
          position: {
            latitude: poi.position.latitude,
            longitude: poi.position.longitude,
            coord: CoordSystem.GCJ02
          }
        })
      } catch (err) {
        loge('poiClick handler threw: ' + sv(err))
      }
    })

    // 长按地图空白处：回调位置坐标，由页面决定弹位置信息卡
    events.on('mapLongClick', (pos: mapCommon.LatLng) => {
      if (this.ctrl !== ctrl) {
        return
      }
      try {
        logi('event mapLongClick: ' + sv(pos.latitude) + ',' + sv(pos.longitude))
        this.onMapLongClick({
          latitude: pos.latitude,
          longitude: pos.longitude,
          coord: CoordSystem.GCJ02
        })
      } catch (err) {
        loge('mapLongClick handler threw: ' + sv(err))
      }
    })

    // 单击地图空白处：页面用它收起信息卡
    events.on('mapClick', (pos: mapCommon.LatLng) => {
      if (this.ctrl !== ctrl) {
        return
      }
      try {
        logi('event mapClick: ' + sv(pos.latitude) + ',' + sv(pos.longitude))
        this.onMapClick({
          latitude: pos.latitude,
          longitude: pos.longitude,
          coord: CoordSystem.GCJ02
        })
      } catch (err) {
        loge('mapClick handler threw: ' + sv(err))
      }
    })

    logi('bindEvents: poiClick + mapLongClick + mapClick registered')
  }

  private pushViewState(ctrl: map.MapComponentController): void {
    try {
      const pos: mapCommon.CameraPosition = ctrl.getCameraPosition()
      const state: MapViewState = {
        zoom: pos.zoom,
        center: {
          latitude: pos.target.latitude,
          longitude: pos.target.longitude,
          // 底图坐标系以 rectifyCoordinate 探测结果为准，中心点仅用于展示与日志
          coord: CoordSystem.GCJ02
        }
      }
      this.onViewStateChange(state)
    } catch (err) {
      const e = err as BusinessError
      logw('getCameraPosition failed: ' + sv(e.code) + ' ' + sv(e.message))
    }
  }

  // ==============================
  // 坐标对齐
  // ==============================

  /**
   * 把任意坐标系的点对齐到底图坐标系。
   *
   * 1) WGS84：先问 map.rectifyCoordinate（权威，服务端告知底图坐标系与修正值）；
   * 2) 回退 map.convertCoordinateSync(WGS84→GCJ02)（本地换算，Map Kit 文档写明仅支持该方向）；
   * 3) 都失败返回 null，调用方必须如实报错，绝不能把原始 WGS84 直接画上。
   *
   * GCJ02 输入直接原样返回（若底图其实是 WGS84，rectifyCoordinate 的日志会暴露差异，
   * 那时候再统一改，不静默转换）。
   */
  private async toMapCoord(point: GeoPoint): Promise<mapCommon.LatLng | null> {
    const input: mapCommon.LatLng = { latitude: point.latitude, longitude: point.longitude }
    if (point.coord !== CoordSystem.WGS84) {
      return input
    }
    const key: string = MapEngine.coordKey(point.latitude, point.longitude)
    const hit: mapCommon.LatLng | undefined = this.rectifyCache.get(key)
    if (hit !== undefined) {
      return { latitude: hit.latitude, longitude: hit.longitude }
    }

    if (this.context !== undefined) {
      try {
        const ask: Array<mapCommon.CoordinateLatLng> = [
          { coordinateType: mapCommon.CoordinateType.WGS84, location: input }
        ]
        const out: Array<mapCommon.CoordinateLatLng> = await map.rectifyCoordinate(this.context, ask)
        if (out !== undefined && out.length > 0 && out[0].location !== undefined) {
          const fixed: mapCommon.LatLng = out[0].location
          logi('rectify wgs84(' + input.latitude + ',' + input.longitude + ') -> type=' +
            sv(out[0].coordinateType) + ' (' + fixed.latitude + ',' + fixed.longitude + ')')
          const result: mapCommon.LatLng = { latitude: fixed.latitude, longitude: fixed.longitude }
          this.cacheRectify(key, result)
          return { latitude: result.latitude, longitude: result.longitude }
        }
        logw('rectifyCoordinate returned empty result')
      } catch (err) {
        const e = err as BusinessError
        logw('rectifyCoordinate failed: ' + sv(e.code) + ' ' + sv(e.message))
      }
    }

    try {
      const local: mapCommon.LatLng =
        map.convertCoordinateSync(mapCommon.CoordinateType.WGS84, mapCommon.CoordinateType.GCJ02, input)
      logi('fallback convert wgs84(' + input.latitude + ',' + input.longitude + ') -> (' +
        local.latitude + ',' + local.longitude + ')')
      const result: mapCommon.LatLng = { latitude: local.latitude, longitude: local.longitude }
      this.cacheRectify(key, result)
      return { latitude: result.latitude, longitude: result.longitude }
    } catch (err) {
      const e = err as BusinessError
      loge('convertCoordinateSync failed: ' + sv(e.code) + ' ' + sv(e.message))
      return null
    }
  }

  /**
   * 坐标缓存键：保留 6 位小数（约 0.1 米），足以区分不同点位，
   * 又不会被浮点末位差异拆成两个键。
   */
  private static coordKey(lat: number, lng: number): string {
    return lat.toFixed(6) + ',' + lng.toFixed(6)
  }

  /**
   * 对齐缓存写入（带容量上限）：超限整体清空后重算按需回填。
   * 所有 rectifyCache.set 必须走这里，不许直写。
   */
  private cacheRectify(key: string, value: mapCommon.LatLng): void {
    if (this.rectifyCache.size >= MapEngine.RECTIFY_CACHE_MAX) {
      this.rectifyCache.clear()
      logi('rectify cache reached cap, cleared')
    }
    this.rectifyCache.set(key, value)
  }

  /**
   * WGS84 → 底图坐标的纯本地换算（不走网络）：命中缓存用缓存，
   * 否则 convertCoordinateSync 本地换算并写缓存。
   *
   * 【专用场景】渲染路径的兜底。批量 rectify 失败（网络抖动/鉴权闪断）时，
   * 绝不能退化为逐点 toMapCoord——那是最坏 1500 次串行网络请求，
   * 主线程异步队列被长时间占用，渲染停顿、流量与射频功耗尖峰。
   * 本地换算与服务的 rectify 同为 WGS84→GCJ02，精度差异可忽略。
   * 失败返回 null。
   */
  private localWgs84ToMap(point: GeoPoint): mapCommon.LatLng | null {
    const input: mapCommon.LatLng = { latitude: point.latitude, longitude: point.longitude }
    const key: string = MapEngine.coordKey(point.latitude, point.longitude)
    const hit: mapCommon.LatLng | undefined = this.rectifyCache.get(key)
    if (hit !== undefined) {
      return { latitude: hit.latitude, longitude: hit.longitude }
    }
    try {
      const local: mapCommon.LatLng =
        map.convertCoordinateSync(mapCommon.CoordinateType.WGS84, mapCommon.CoordinateType.GCJ02, input)
      const result: mapCommon.LatLng = { latitude: local.latitude, longitude: local.longitude }
      this.cacheRectify(key, result)
      return { latitude: result.latitude, longitude: result.longitude }
    } catch (err) {
      const e = err as BusinessError
      logw('local convert wgs84(' + input.latitude + ',' + input.longitude
        + ') failed: ' + sv(e.code) + ' ' + sv(e.message))
      return null
    }
  }

  /**
   * 【公开】把任意坐标系点位对齐到底图坐标系（WGS84 走权威换算，GCJ02 原样返回）。
   * 路线规划的起终点必须先过这里，否则会产生数百米偏移。失败返回 null。
   */
  async alignPointToMap(point: GeoPoint): Promise<mapCommon.LatLng | null> {
    return this.toMapCoord(point)
  }

  /**
   * 【公开】批量对齐：WGS84 点走一次 rectifyCoordinate 网络调用（数量不一致或失败时
   * 逐点兜底 toMapCoord），GCJ02 点原样返回。返回数组与入参等长，对齐失败的项为 null。
   * 供"路线途经摄像头比对"把 WGS84 数据集点位换到与路线折线同一坐标系。
   */
  async alignPointsToMap(points: GeoPoint[]): Promise<Array<mapCommon.LatLng | null>> {
    const out: Array<mapCommon.LatLng | null> = new Array<mapCommon.LatLng | null>()
    for (let i = 0; i < points.length; i++) {
      out.push(null)
    }
    const wgsIndexes: Array<number> = []
    // 命中缓存的不再进批量请求：点位坐标不变，对齐结果一次算定即可
    const pending: Array<number> = []
    for (let i = 0; i < points.length; i++) {
      if (points[i].coord === CoordSystem.WGS84) {
        wgsIndexes.push(i)
        const hit: mapCommon.LatLng | undefined =
          this.rectifyCache.get(MapEngine.coordKey(points[i].latitude, points[i].longitude))
        if (hit !== undefined) {
          out[i] = { latitude: hit.latitude, longitude: hit.longitude }
        } else {
          pending.push(i)
        }
      } else {
        out[i] = { latitude: points[i].latitude, longitude: points[i].longitude }
      }
    }
    if (wgsIndexes.length === 0) {
      return out
    }

    // 批量权威换算（一次网络调用）
    if (this.context !== undefined && pending.length > 0) {
      try {
        const ask: Array<mapCommon.CoordinateLatLng> = pending.map((idx: number): mapCommon.CoordinateLatLng => {
          return {
            coordinateType: mapCommon.CoordinateType.WGS84,
            location: { latitude: points[idx].latitude, longitude: points[idx].longitude }
          }
        })
        const fixed: Array<mapCommon.CoordinateLatLng> = await map.rectifyCoordinate(this.context, ask)
        if (fixed !== undefined && fixed.length === ask.length) {
          for (let i = 0; i < pending.length; i++) {
            if (fixed[i].location !== undefined) {
              const aligned: mapCommon.LatLng =
                { latitude: fixed[i].location.latitude, longitude: fixed[i].location.longitude }
              out[pending[i]] = aligned
              this.cacheRectify(
                MapEngine.coordKey(points[pending[i]].latitude, points[pending[i]].longitude), aligned)
            }
          }
        } else {
          logw('batch align size mismatch: ' + ask.length + ' -> ' + sv(fixed))
        }
      } catch (err) {
        const e = err as BusinessError
        logw('batch rectify failed: ' + sv(e.code) + ' ' + sv(e.message))
      }
    }

    // 逐点兜底：批量结果缺失的项单独走 toMapCoord
    for (let i = 0; i < wgsIndexes.length; i++) {
      const idx: number = wgsIndexes[i]
      if (out[idx] === null) {
        const one: mapCommon.LatLng | null = await this.toMapCoord(points[idx])
        if (one !== null) {
          out[idx] = one
        }
      }
    }
    return out
  }

  // ==============================
  // 路线折线
  // ==============================

  /**
   * 画路线：先画全部备选、再画主选（主选在最上层，不会被备选压住）。
   * 重复调用自动清掉旧线再画。折线坐标必须是底图坐标系
   * （navi 路径规划返回的 overviewPolyline 本身就是，直接可用）。
   *
   * showOriginPin 为 true 时给起点也放一个绿「起」钉。调用方按
   * "起点是否手改过"（routeOriginOverride !== null）传值：默认起点是当前位置，
   * 那里已经有蓝色定位点，再压一个绿钉是重复信息。
   */
  async showRouteLines(primary: mapCommon.LatLng[],
    alternatives: Array<mapCommon.LatLng[]>,
    showOriginPin: boolean = false): Promise<boolean> {
    this.clearRouteLines()
    const drawSeq: number = this.routeDrawSeq
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      logw('showRouteLines dropped: not ready')
      return false
    }
    try {
      for (let i = 0; i < alternatives.length; i++) {
        const pts: mapCommon.LatLng[] = alternatives[i]
        if (pts.length < 2) {
          continue
        }
        await this.drawCasedLine(ROUTE_LINE_ALT_COLOR, ROUTE_LINE_ALT_CASING_COLOR,
          ROUTE_LINE_ALT_WIDTH, ROUTE_Z_ALT_CASING, ROUTE_Z_ALT_LINE, pts, drawSeq)
        if (drawSeq !== this.routeDrawSeq) {
          return false
        }
      }
      if (primary.length >= 2) {
        await this.drawCasedLine(ROUTE_LINE_MAIN_COLOR, ROUTE_LINE_MAIN_CASING_COLOR,
          ROUTE_LINE_MAIN_WIDTH, ROUTE_Z_MAIN_CASING, ROUTE_Z_MAIN_LINE, primary, drawSeq)
        if (drawSeq !== this.routeDrawSeq) {
          return false
        }
        // 终点图钉取主选折线的最后一个点：那是 navi 把终点吸附到路网后的真实落点，
        // 比用户输入的地址坐标更贴合画出来的线（输入点常常落在路中间或院内）。
        await this.showRouteDestMarker(primary[primary.length - 1], drawSeq)
        if (drawSeq !== this.routeDrawSeq) {
          return false
        }
        // 起点同理取第一个点；只有手改过起点才放钉
        if (showOriginPin) {
          await this.showRouteOriginMarker(primary[0], drawSeq)
          if (drawSeq !== this.routeDrawSeq) {
            return false
          }
        }
      }
      this.onCameraIdle(ctrl)
      logi('route lines drawn: alt=' + (this.routePolylines.length - 2) + ' primary=1')
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('addPolyline failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /**
   * 画一条"白描边 + 彩色线芯"的双层折线，句柄全部收进 routePolylines。
   *
   * 【为什么不是画完再 append】Map Kit 的 addPolyline 是异步的，两个 await 并行
   * 时返回顺序不保证，反了就会出现"描边盖住线芯、整条路变白"。这里严格
   * 顺序 await，描边先落地。
   */
  private async drawCasedLine(color: number, casingColor: number, width: number,
    zCasing: number, zLine: number, points: mapCommon.LatLng[], drawSeq: number): Promise<void> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    const casing: map.MapPolyline = await ctrl.addPolyline({
      points: points,
      clickable: false,
      color: casingColor,
      width: width + ROUTE_LINE_CASING_EXTRA_WIDTH,
      zIndex: zCasing,
      startCap: mapCommon.CapStyle.ROUND,
      endCap: mapCommon.CapStyle.ROUND,
      jointType: mapCommon.JointType.ROUND
    })
    // await 返回时代际可能已变（清理/重画/销毁）：句柄不再登记，
    // 立即移除，防止"清理后旧线落地"的残留
    if (drawSeq !== this.routeDrawSeq) {
      this.removePolylineQuietly(casing)
      return
    }
    this.routePolylines.push(casing)
    const line: map.MapPolyline = await ctrl.addPolyline({
      points: points,
      clickable: false,
      color: color,
      width: width,
      zIndex: zLine,
      startCap: mapCommon.CapStyle.ROUND,
      endCap: mapCommon.CapStyle.ROUND,
      jointType: mapCommon.JointType.ROUND
    })
    if (drawSeq !== this.routeDrawSeq) {
      this.removePolylineQuietly(line)
      return
    }
    this.routePolylines.push(line)
  }

  private removePolylineQuietly(polyline: map.MapPolyline): void {
    try {
      polyline.remove()
    } catch (err) {
      logw('stale polyline remove failed: ' + sv(err))
    }
  }

  /** 清除路线折线、两端图钉与导航描线（进入/退出路线模式、切换方案时调用） */
  clearRouteLines(): void {
    // 代际 +1：任何还在 await addPolyline 的旧绘制不得再登记句柄
    this.routeDrawSeq += 1
    for (let i = 0; i < this.routePolylines.length; i++) {
      try {
        this.routePolylines[i].remove()
      } catch (err) {
        logw('route line remove failed: ' + sv(err))
      }
    }
    const hadRoute: boolean = this.routePolylines.length > 0
    this.routePolylines = []
    if (hadRoute && this.ctrl !== undefined && this.currentLodTier >= 0) {
      this.onCameraIdle(this.ctrl)
    }
    this.clearRouteDestMarker()
    this.clearRouteOriginMarker()
    this.clearNavProgressLine()
  }

  /**
   * 放一个端点图钉。坐标已是底图坐标系（navi 返回的 overviewPolyline 点）。
   * drawSeq 用来丢弃迟到句柄：addMarker 是异步的，绘制途中用户切方案/退出，
   * 这个迟到的图钉必须立刻移除，否则会留在图上指向上一轮的位置。
   * 返回 undefined 表示没放成（控制器未就绪 / 抛错 / 已过期），调用方据此决定要不要记句柄。
   */
  private async placeEndpointMarker(p: mapCommon.LatLng, drawSeq: number,
    title: string, icon: image.PixelMap | undefined): Promise<map.Marker | undefined> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return undefined
    }
    try {
      const marker: map.Marker = await ctrl.addMarker({
        position: { latitude: p.latitude, longitude: p.longitude },
        title: title,
        clickable: false,
        anchorU: 0.5,
        anchorV: ROUTE_ENDPOINT_ANCHOR_V,
        zIndex: ROUTE_Z_ENDPOINT_MARKER,
        icon: icon
      })
      if (drawSeq !== this.routeDrawSeq) {
        try {
          marker.remove()
        } catch (err) {
          logw('stale endpoint marker remove failed: ' + sv(err))
        }
        return undefined
      }
      return marker
    } catch (err) {
      const e = err as BusinessError
      loge('add ' + title + ' marker failed: ' + sv(e.code) + ' ' + sv(e.message))
      return undefined
    }
  }

  /** 放终点图钉 */
  private async showRouteDestMarker(p: mapCommon.LatLng, drawSeq: number): Promise<void> {
    this.clearRouteDestMarker()
    const marker: map.Marker | undefined = await this.placeEndpointMarker(p, drawSeq,
      '终点', this.getRouteDestIcon())
    if (marker !== undefined) {
      this.routeDestMarker = marker
    }
  }

  /** 放起点图钉（只在手改过起点时调用，默认起点是当前位置、已有蓝色定位点） */
  private async showRouteOriginMarker(p: mapCommon.LatLng, drawSeq: number): Promise<void> {
    this.clearRouteOriginMarker()
    const marker: map.Marker | undefined = await this.placeEndpointMarker(p, drawSeq,
      '起点', this.getRouteOriginIcon())
    if (marker !== undefined) {
      this.routeOriginMarker = marker
    }
  }

  /** 移除终点图钉（图标本体保留复用，不释放） */
  private clearRouteDestMarker(): void {
    if (this.routeDestMarker !== undefined) {
      try {
        this.routeDestMarker.remove()
      } catch (err) {
        logw('remove dest marker failed: ' + sv(err))
      }
      this.routeDestMarker = undefined
    }
  }

  /** 移除起点图钉（图标本体保留复用，不释放） */
  private clearRouteOriginMarker(): void {
    if (this.routeOriginMarker !== undefined) {
      try {
        this.routeOriginMarker.remove()
      } catch (err) {
        logw('remove origin marker failed: ' + sv(err))
      }
      this.routeOriginMarker = undefined
    }
  }

  /**
   * 生成终点图钉（红底「终」），首次调用时绘制并缓存。
   */
  private getRouteDestIcon(): image.PixelMap | undefined {
    if (this.routeDestIcon === undefined) {
      this.routeDestIcon = this.drawEndpointPin('终', CANVAS_ENDPOINT_DEST)
    }
    return this.routeDestIcon
  }

  /** 生成起点图钉（绿底「起」），首次调用时绘制并缓存。 */
  private getRouteOriginIcon(): image.PixelMap | undefined {
    if (this.routeOriginIcon === undefined) {
      this.routeOriginIcon = this.drawEndpointPin('起', CANVAS_ENDPOINT_START)
    }
    return this.routeOriginIcon
  }

  /**
   * 画一个端点图钉：白描边 + 彩底 + 白芯 + 单字。
   *
   * 【配色跟路线面板对齐】面板里「起」是绿、「终」是红（EndpointRow 的配色），
   * 图钉用同样的两个颜色，面板说去哪、图上就有一个同色落点，不用二次解释。
   * 白色光晕圈沿用途经点/搜索靶心的做法，负责与底图和折线拉开层次。
   */
  private drawEndpointPin(label: string, color: string): image.PixelMap | undefined {
    try {
      const w: number = ROUTE_ENDPOINT_PIN_WIDTH
      const h: number = ROUTE_ENDPOINT_PIN_HEIGHT
      const offCanvas: OffscreenCanvas = new OffscreenCanvas(w, h)
      const settings: RenderingContextSettings = new RenderingContextSettings(true)
      const ctx: OffscreenCanvasRenderingContext2D = offCanvas.getContext('2d', settings)
      const cx: number = w / 2
      const r: number = w / 2 - 2
      const cy: number = r + 2
      // 白色光晕：比主体大 2vp
      this.tracePin(ctx, cx, cy, r + 2, h - 1)
      ctx.fillStyle = '#FFFFFF'
      ctx.fill()
      // 彩色主体
      this.tracePin(ctx, cx, cy, r, h - 3)
      ctx.fillStyle = color
      ctx.fill()
      // 白色内芯
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(cx, cy, r - 6, 0, 6.28)
      ctx.fill()
      // 单字：白芯上对比清晰（字号压到白芯直径以内，不留出边）
      ctx.fillStyle = color
      ctx.font = 'bold ' + String(Math.round(w * 0.38)) + 'px sans-serif'
      ctx.textAlign = 'center'
      ctx.textBaseline = 'middle'
      ctx.fillText(label, cx, cy + 1)
      logi('endpoint pin icon created: ' + label)
      return ctx.getPixelMap(0, 0, w, h)
    } catch (err) {
      logw('create endpoint pin icon failed: ' + sv(err))
      return undefined
    }
  }

  /**
   * 描一条图钉路径：圆头（挖掉底部一段圆弧）+ 下方尖角，只描不填。
   * 圆弧从 0.85π 画到 2.15π，正好绕开底部 0.3π 的缺口，两肩与尖角接得上。
   */
  private tracePin(ctx: OffscreenCanvasRenderingContext2D, cx: number, cy: number,
    r: number, tipY: number): void {
    ctx.beginPath()
    ctx.arc(cx, cy, r, Math.PI * 0.85, Math.PI * 2.15)
    ctx.lineTo(cx, tipY)
    ctx.closePath()
  }

  /** 释放两个端点图钉的像素图（页面销毁时调用，否则占着两块位图内存） */
  private releaseEndpointIcons(): void {
    if (this.routeDestIcon !== undefined) {
      try {
        this.routeDestIcon.release()
      } catch (err) {
        logw('release dest icon failed: ' + sv(err))
      }
      this.routeDestIcon = undefined
    }
    if (this.routeOriginIcon !== undefined) {
      try {
        this.routeOriginIcon.release()
      } catch (err) {
        logw('release origin icon failed: ' + sv(err))
      }
      this.routeOriginIcon = undefined
    }
  }

  /**
   * 开始导航描线：整条路线先铺一层白描边、再铺一层灰底（= 已走过），
   * "当前投影点 → 终点"的剩余段再叠一层亮蓝，剩余路程一眼可见。
   * Map Kit 单条 polyline 只有一种颜色，所以进度段按折线点切片单独画。
   *
   * 【为什么三条线只建这一次】原来每次进度更新都是"清掉全部 → 重新 add 三条"。
   * addPolyline 是异步的，remove 与 add 之间有一两帧画面上根本没有线；2 秒一次的
   * tick 叠上 40 米的步长，视觉上就是"线一跳一跳地闪"。改成建一次之后：
   * 描边和已走段覆盖整条路线、点永不变化，只有剩余段每次 setPoints 原地换点。
   */
  async beginNavProgressLine(points: mapCommon.LatLng[]): Promise<boolean> {
    this.clearNavProgressLine()
    const drawSeq: number = this.routeDrawSeq
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      logw('beginNavProgressLine dropped: not ready')
      return false
    }
    if (points.length < 2) {
      return true
    }
    try {
      // 底盘白描边：剩余段与已行驶段共用同一条边，避免接缝处露出毛边
      const casing: map.MapPolyline = await ctrl.addPolyline({
        points: points,
        clickable: false,
        color: ROUTE_LINE_NAV_REMAIN_CASING_COLOR,
        width: ROUTE_LINE_MAIN_WIDTH + ROUTE_LINE_CASING_EXTRA_WIDTH,
        zIndex: ROUTE_Z_MAIN_CASING,
        startCap: mapCommon.CapStyle.ROUND,
        endCap: mapCommon.CapStyle.ROUND,
        jointType: mapCommon.JointType.ROUND
      })
      if (drawSeq !== this.routeDrawSeq) {
        this.removePolylineQuietly(casing)
        return false
      }
      this.navCasingLine = casing
      // 已行驶段：整条铺灰，剩余段再覆盖上去
      const base: map.MapPolyline = await ctrl.addPolyline({
        points: points,
        clickable: false,
        color: ROUTE_LINE_NAV_BASE_COLOR,
        width: ROUTE_LINE_MAIN_WIDTH,
        zIndex: ROUTE_Z_MAIN_LINE,
        startCap: mapCommon.CapStyle.ROUND,
        endCap: mapCommon.CapStyle.ROUND,
        jointType: mapCommon.JointType.ROUND
      })
      if (drawSeq !== this.routeDrawSeq) {
        this.removePolylineQuietly(base)
        return false
      }
      this.navBaseLine = base
      // 剩余段：先按整条建出来，第一次 update 就会换成真正的剩余点
      const head: map.MapPolyline = await ctrl.addPolyline({
        points: points,
        clickable: false,
        color: ROUTE_LINE_NAV_HEAD_COLOR,
        width: ROUTE_LINE_NAV_HEAD_WIDTH,
        zIndex: ROUTE_Z_MAIN_LINE + 1,
        startCap: mapCommon.CapStyle.ROUND,
        endCap: mapCommon.CapStyle.ROUND,
        jointType: mapCommon.JointType.ROUND
      })
      if (drawSeq !== this.routeDrawSeq) {
        this.removePolylineQuietly(head)
        return false
      }
      this.navHeadLine = head
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('beginNavProgressLine failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /**
   * 更新导航进度：只改"剩余段"的点。同步调用、没有 await，
   * 不存在"清空到重画之间"的空窗，所以不会闪。
   */
  updateNavProgressLine(points: mapCommon.LatLng[], traveledM: number): void {
    const head = this.navHeadLine
    if (head === undefined) {
      return
    }
    const remain: mapCommon.LatLng[] = MapEngine.sliceFromArclen(points, traveledM)
    try {
      if (remain.length < 2) {
        // 剩余段没有长度（已到终点）：隐藏，而不是画成一个圆点
        head.setVisible(false)
        return
      }
      head.setPoints(remain)
      head.setVisible(true)
    } catch (err) {
      logw('update nav progress line failed: ' + sv(err))
    }
  }

  /** 移除导航描线的三条线（结束导航/退出路线/销毁时调用） */
  clearNavProgressLine(): void {
    if (this.navCasingLine !== undefined) {
      this.removePolylineQuietly(this.navCasingLine)
      this.navCasingLine = undefined
    }
    if (this.navBaseLine !== undefined) {
      this.removePolylineQuietly(this.navBaseLine)
      this.navBaseLine = undefined
    }
    if (this.navHeadLine !== undefined) {
      this.removePolylineQuietly(this.navHeadLine)
      this.navHeadLine = undefined
    }
  }

  /**
   * 取折线"弧长 targetM 处 → 终点"的点序列（开头接一个插值点，接缝平滑）。
   * 与 sliceByArclen 互补，两者拼起来正好是整条线。
   */
  private static sliceFromArclen(points: mapCommon.LatLng[], targetM: number): mapCommon.LatLng[] {
    const out: mapCommon.LatLng[] = []
    if (points.length === 0) {
      return out
    }
    if (targetM <= 0) {
      return points.slice()
    }
    const kLat: number = NAV_DEG_TO_RAD * NAV_EARTH_RADIUS_M
    let acc: number = 0
    for (let i = 0; i + 1 < points.length; i++) {
      const a: mapCommon.LatLng = points[i]
      const b: mapCommon.LatLng = points[i + 1]
      const latMid: number = (a.latitude + b.latitude) * 0.5 * NAV_DEG_TO_RAD
      const kLon: number = Math.cos(latMid) * NAV_DEG_TO_RAD * NAV_EARTH_RADIUS_M
      const dNorth: number = (b.latitude - a.latitude) * kLat
      const dEast: number = (b.longitude - a.longitude) * kLon
      const segM: number = Math.sqrt(dNorth * dNorth + dEast * dEast)
      if (acc + segM >= targetM) {
        const t: number = segM <= 0 ? 0 : (targetM - acc) / segM
        out.push({
          latitude: a.latitude + (b.latitude - a.latitude) * t,
          longitude: a.longitude + (b.longitude - a.longitude) * t
        })
        for (let j = i + 1; j < points.length; j++) {
          out.push(points[j])
        }
        return out
      }
      acc += segM
    }
    // 已走到终点之后：没有剩余段
    return out
  }

  /**
   * 规避失败时标出仍无法避开的在拍点位（"哪里失败"可视化）。
   *
   * 【两层标注，各管一件事】
   * ① 红圈（MapCircle）：半径 22~34 米，地理尺寸，精确圈住设备本体。只在小比例尺
   *    （放大后）看得见——这是它的正确用法，不是缺陷。
   * ② 徽标（Marker）：36vp 固定尺寸，任何缩放都可见，负责"一眼看出这里有失败"。
   * 没有 ② 的时候用户必须手动放大才能找到失败位置，等于失败提示没起作用。
   *
   * 重复调用先清旧的再画。簇中心/半径由 RouteService 比对得出（底图坐标系）。
   */
  async showAvoidFailureCircles(clusters: Array<AvoidFailedCluster>): Promise<boolean> {
    this.clearAvoidFailureCircles()
    const drawSeq: number = this.avoidDrawSeq
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      logw('showAvoidFailureCircles dropped: not ready')
      return false
    }
    try {
      const badgeIcon: image.PixelMap | undefined = this.getAvoidFailBadgeIcon()
      for (let i = 0; i < clusters.length; i++) {
        const circle: map.MapCircle = await ctrl.addCircle({
          center: clusters[i].center,
          radius: clusters[i].radiusM,
          clickable: false,
          fillColor: AVOID_FAIL_CIRCLE_FILL,
          strokeColor: AVOID_FAIL_CIRCLE_STROKE,
          strokeWidth: AVOID_FAIL_CIRCLE_STROKE_WIDTH
        })
        if (drawSeq !== this.avoidDrawSeq || this.ctrl !== ctrl) {
          try {
            circle.remove()
          } catch (removeErr) {
            logw('stale avoid circle remove failed: ' + sv(removeErr))
          }
          return false
        }
        this.avoidCircles.push(circle)
        // 徽标画不出来（图标生成失败）时至少还有红圈，不因此整体报失败
        if (badgeIcon !== undefined) {
          const badge: map.Marker | undefined = await this.placeAvoidBadge(clusters[i],
            drawSeq, badgeIcon)
          if (badge !== undefined) {
            this.avoidBadges.push(badge)
          }
        }
      }
      if (drawSeq !== this.avoidDrawSeq || this.ctrl !== ctrl) {
        return false
      }
      logi('avoid failure marks drawn: circles=' + this.avoidCircles.length
        + ' badges=' + this.avoidBadges.length)
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('addCircle failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /**
   * 放一个失败徽标。anchor 取 0.5/0.5：徽标是同心圆，中心对准点位本身，
   * 不像图钉要拿尖端去对坐标。
   */
  private async placeAvoidBadge(cluster: AvoidFailedCluster, drawSeq: number,
    icon: image.PixelMap): Promise<map.Marker | undefined> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return undefined
    }
    try {
      const marker: map.Marker = await ctrl.addMarker({
        position: { latitude: cluster.center.latitude, longitude: cluster.center.longitude },
        clickable: false,
        anchorU: 0.5,
        anchorV: 0.5,
        zIndex: AVOID_FAIL_BADGE_Z,
        // 失败徽标不能被别的标记挤掉：它与端点图钉可能落在同一路口
        forceVisible: true,
        icon: icon
      })
      if (drawSeq !== this.avoidDrawSeq || this.ctrl !== ctrl) {
        try {
          marker.remove()
        } catch (err) {
          logw('stale avoid badge remove failed: ' + sv(err))
        }
        return undefined
      }
      return marker
    } catch (err) {
      const e = err as BusinessError
      loge('add avoid badge failed: ' + sv(e.code) + ' ' + sv(e.message))
      return undefined
    }
  }

  /** 生成失败徽标（首次调用绘制并缓存） */
  private getAvoidFailBadgeIcon(): image.PixelMap | undefined {
    if (this.avoidBadgeIcon === undefined) {
      this.avoidBadgeIcon = this.drawAvoidFailBadge()
    }
    return this.avoidBadgeIcon
  }

  /**
   * 画失败徽标：白色实心盘 + 红色粗环 + 环心红「!」。
   *
   * 【为什么是这个结构】底图上的摄像头点位图标是"红盘 + 白色相机"，
   * 徽标必须与它反向才分得出来：白盘 + 红环 + 红字，颜色正好倒过来，
   * 轮廓又是空心环（点位全是实心盘），两个维度同时拉开距离。
   * 白盘还得是**实心**的：空心环会让底下的点位图标透上来，环心与「!」打架。
   *
   * 「!」比「×」更贴"规划没成功"的语义——× 容易被读成"删除这个点位"。
   *
   * 【字号偏大的原因】OffscreenCanvas 画出来的位图会被按屏幕密度整体放大，
   * 而「!」的实际墨迹只有字号的一半多，按 0.42 倍字号画出来缩到屏幕上就成了一
   * 个小点（实测截图里几乎看不见）。取 0.52 倍，墨迹正好填满环心。
   */
  private drawAvoidFailBadge(): image.PixelMap | undefined {
    try {
      const size: number = AVOID_FAIL_BADGE_SIZE
      const offCanvas: OffscreenCanvas = new OffscreenCanvas(size, size)
      const settings: RenderingContextSettings = new RenderingContextSettings(true)
      const ctx: OffscreenCanvasRenderingContext2D = offCanvas.getContext('2d', settings)
      const c: number = size / 2
      const ringR: number = size * 0.36
      const ringW: number = size * 0.16
      // 白色实心盘：与红环外沿齐平，挡住底下的点位图标
      ctx.beginPath()
      ctx.fillStyle = '#FFFFFF'
      ctx.arc(c, c, ringR + ringW / 2, 0, 6.28)
      ctx.fill()
      // 红色粗环
      ctx.beginPath()
      ctx.strokeStyle = '#E64340'
      ctx.lineWidth = ringW
      ctx.arc(c, c, ringR, 0, 6.28)
      ctx.stroke()
      // 环心「!」
      ctx.fillStyle = '#E64340'
      ctx.font = 'bold ' + String(Math.round(size * 0.52)) + 'px sans-serif'
      ctx.textAlign = 'center'
      ctx.textBaseline = 'middle'
      ctx.fillText('!', c, c)
      logi('avoid fail badge icon created')
      return ctx.getPixelMap(0, 0, size, size)
    } catch (err) {
      logw('create avoid fail badge icon failed: ' + sv(err))
      return undefined
    }
  }

  /** 清除规避失败标注（红圈 + 徽标；切换到无失败标记的方案、退出路线模式时调用） */
  clearAvoidFailureCircles(): void {
    this.avoidDrawSeq += 1
    for (let i = 0; i < this.avoidCircles.length; i++) {
      try {
        this.avoidCircles[i].remove()
      } catch (err) {
        logw('avoid circle remove failed: ' + sv(err))
      }
    }
    this.avoidCircles = []
    for (let i = 0; i < this.avoidBadges.length; i++) {
      try {
        this.avoidBadges[i].remove()
      } catch (err) {
        logw('avoid badge remove failed: ' + sv(err))
      }
    }
    this.avoidBadges = []
  }

  /** 释放失败徽标的像素图（页面销毁时调用；图标可重建，不必长期占内存） */
  private releaseAvoidBadgeIcon(): void {
    if (this.avoidBadgeIcon !== undefined) {
      try {
        this.avoidBadgeIcon.release()
      } catch (err) {
        logw('release avoid badge icon failed: ' + sv(err))
      }
      this.avoidBadgeIcon = undefined
    }
  }

  /**
   * 移动相机到能完整看到整条折线的视野。
   * padding 为像素边距；bottomInsetPx > 0 时底部额外预留该高度（像素），
   * 用于底部面板（路线画线保持在面板上方可见），走四方向独立留白重载。
   */
  fitPolyline(points: mapCommon.LatLng[], padding: number, bottomInsetPx?: number): void {
    const ctrl = this.ctrl
    if (ctrl === undefined || points.length < 2) {
      return
    }
    let minLat: number = points[0].latitude
    let maxLat: number = points[0].latitude
    let minLon: number = points[0].longitude
    let maxLon: number = points[0].longitude
    for (let i = 1; i < points.length; i++) {
      if (points[i].latitude < minLat) {
        minLat = points[i].latitude
      }
      if (points[i].latitude > maxLat) {
        maxLat = points[i].latitude
      }
      if (points[i].longitude < minLon) {
        minLon = points[i].longitude
      }
      if (points[i].longitude > maxLon) {
        maxLon = points[i].longitude
      }
    }
    const bounds: mapCommon.LatLngBounds = {
      northeast: { latitude: maxLat, longitude: maxLon },
      southwest: { latitude: minLat, longitude: minLon }
    }
    try {
      if (bottomInsetPx !== undefined && bottomInsetPx > 0) {
        const pad: mapCommon.Padding = {
          left: padding,
          top: padding,
          right: padding,
          bottom: Math.max(bottomInsetPx, padding)
        }
        ctrl.animateCamera(map.newLatLngBounds(bounds, pad), 500)
      } else {
        ctrl.animateCamera(map.newLatLngBounds(bounds, padding), 500)
      }
    } catch (err) {
      logw('fitPolyline failed: ' + sv(err))
    }
  }

  // ==============================
  // 指令
  // ==============================

  /** 执行一条指令。seq 与上次相同则忽略，天然去重。 */
  exec(cmd: MapCommand): boolean {
    if (cmd === undefined || cmd.seq === this.lastCommandSeq) {
      return false
    }
    this.lastCommandSeq = cmd.seq
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      logw('command ' + cmd.type + ' dropped: not ready')
      return false
    }
    switch (cmd.type) {
      case MapCommandType.RESET:
        ctrl.animateCamera(map.newCameraPosition({ target: BEIJING_CENTER, zoom: BEIJING_ZOOM }), 400)
        return true
      case MapCommandType.ZOOM_IN:
        ctrl.animateCamera(map.zoomIn(), 250)
        return true
      case MapCommandType.ZOOM_OUT:
        ctrl.animateCamera(map.zoomOut(), 250)
        return true
      case MapCommandType.MOVE_TO:
        if (cmd.target !== undefined) {
          ctrl.animateCamera(
            map.newLatLng({ latitude: cmd.target.latitude, longitude: cmd.target.longitude }, cmd.zoom),
            400
          )
          return true
        }
        return false
      default:
        return false
    }
  }

  /**
   * 定位成功后调用：把 WGS84 定位点对齐到底图，画"我的位置"标记并把相机移过去。
   * 任何一步失败都体现在返回值里，由页面如实提示。
   */
  async showMyLocation(point: GeoPoint, zoom: number): Promise<MyLocationResult> {
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      return { moved: false, marked: false, message: '地图尚未就绪' }
    }

    const aligned: mapCommon.LatLng | null = await this.toMapCoord(point)
    if (aligned === null) {
      return { moved: false, marked: false, message: '定位坐标无法对齐到底图，已放弃标注' }
    }
    const mapCoord: GeoPoint =
      { latitude: aligned.latitude, longitude: aligned.longitude, coord: CoordSystem.GCJ02 }

    // 系统定位图层已开启时，蓝色定位点已在地图上，不再重复画自定义标记
    const marked: boolean = this.myLocationLayerOn ? true : await this.placeMyLocationMarker(ctrl, aligned)
    let moved: boolean = true
    try {
      ctrl.animateCamera(map.newLatLng(aligned, zoom), 400)
    } catch (err) {
      const e = err as BusinessError
      loge('animateCamera to my location failed: ' + sv(e.code))
      moved = false
    }
    return { moved: moved, marked: marked, mapCoord: mapCoord, message: '' }
  }

  private async placeMyLocationMarker(
    ctrl: map.MapComponentController,
    position: mapCommon.LatLng
  ): Promise<boolean> {
    this.removeMyLocationMarker()
    try {
      const marker: map.Marker = await ctrl.addMarker({
        position: { latitude: position.latitude, longitude: position.longitude },
        title: '我的位置',
        clickable: true,
        // 定位点是用户最关心的信息，优先级最高
        priority: MY_LOCATION_PRIORITY,
        forceVisible: true
      })
      this.myLocationMarker = marker
      this.myLocationMarkerPos = {
        latitude: position.latitude,
        longitude: position.longitude,
        coord: CoordSystem.GCJ02
      }
      logi('my location marker added id=' + sv(marker.getId()))
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('addMarker my location failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  private removeMyLocationMarker(): void {
    const marker = this.myLocationMarker
    if (marker === undefined) {
      return
    }
    try {
      marker.remove()
    } catch (err) {
      logw('remove my location marker failed: ' + sv(err))
    }
    this.myLocationMarker = undefined
    this.myLocationMarkerPos = undefined
  }

  // ==============================
  // 图层
  // ==============================

  /** 路况图层开关（Map Kit 自带能力，即时生效） */
  setTrafficEnabled(enabled: boolean): void {
    this.trafficEnabled = enabled
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    try {
      ctrl.setTrafficEnabled(enabled)
      logi('traffic layer ' + (enabled ? 'on' : 'off'))
    } catch (err) {
      logw('setTrafficEnabled failed: ' + sv(err))
    }
  }

  /**
   * 底图类型切换（Map Kit 自带"地图图层"：标准 / 地形 / 卫星 / 混合）。
   * 即时生效；选择会被记住，地图重载（销毁重建）后按当前值恢复。
   * NONE（空地图）对用户无意义，不对外提供。
   */
  setMapType(mapType: mapCommon.MapType): void {
    this.mapType = mapType
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    try {
      ctrl.setMapType(mapType)
      logi('map type -> ' + mapType)
    } catch (err) {
      logw('setMapType failed: ' + sv(err))
    }
  }

  /** 当前底图类型 */
  getMapType(): mapCommon.MapType {
    return this.mapType
  }

  /** 路况图层当前是否开启（图层面板开关的初始态来源） */
  isTrafficEnabled(): boolean {
    return this.trafficEnabled
  }

  /** 我的位置图层固定使用普通定位样式，不启用需要方向传感器的朝向跟随。 */
  setMyLocationLayerEnabled(enabled: boolean): void {
    this.myLocationLayerOn = enabled
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    this.applyMyLocationLayer(ctrl)
    logi('my location layer ' + (enabled ? 'on' : 'off'))
  }

  /**
   * 写入隐私政策同意状态并立刻重放定位图层。
   *
   * 同意前 applyMyLocationLayer 一直按关闭处理（不碰系统定位）；
   * 同意后调这里一次，图层按用户原开关恢复，不需要页面另写一套恢复逻辑。
   */
  setPrivacyAgreed(agreed: boolean): void {
    if (this.privacyAgreed === agreed) {
      return
    }
    this.privacyAgreed = agreed
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    // 定位按钮与定位图层一起恢复/关闭：两者都是"同意后才允许出现"的能力
    try {
      ctrl.setMyLocationControlsEnabled(agreed)
    } catch (err) {
      logw('setMyLocationControlsEnabled on consent change failed: ' + sv(err))
    }
    this.applyMyLocationLayer(ctrl)
    logi('privacy agreed=' + agreed + ', my location layer=' +
      (this.myLocationLayerOn && this.foreground && agreed ? 'on' : 'off'))
  }

  /** 退后台关闭定位图层，回前台按用户原开关恢复，避免后台持续定位。 */
  setForeground(foreground: boolean): void {
    if (this.foreground === foreground) {
      return
    }
    this.foreground = foreground
    // 退后台先把挂起的渲染任务撤掉：视口防抖与首刷兜底定时器到期都会调
    // renderMarkers()，在后台跑一遍取点 + 重建聚合层既无用，也会让系统把
    // "退后台仍在活动"记到应用头上。这里不动看门狗/健康检查，回前台还要用。
    if (!foreground) {
      if (this.idleRenderTimer !== -1) {
        clearTimeout(this.idleRenderTimer)
        this.idleRenderTimer = -1
      }
      this.idleRenderCoalesced = 0
      this.clearInitialRenderTimer()
    }
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    this.applyMyLocationLayer(ctrl)
    logi('app foreground=' + foreground + ', my location layer=' +
      (this.myLocationLayerOn && foreground ? 'on' : 'off'))
  }

  /**
   * 定位图层只在前台、用户开启、**且已同意隐私政策**时启用，样式始终不读取设备朝向。
   * 三个条件缺一不可：privacyAgreed 是审核 7.5 的硬要求（见字段说明）。
   */
  private applyMyLocationLayer(ctrl: map.MapComponentController): void {
    const enabled: boolean = this.myLocationLayerOn && this.foreground && this.privacyAgreed
    try {
      this.applyMyLocationStyle(ctrl)
      ctrl.setMyLocationEnabled(enabled)
    } catch (err) {
      logw('setMyLocationEnabled(' + enabled + ') failed: ' + sv(err))
    }
  }

  /** 普通定位样式不订阅方向传感器，透明精度圈避免干扰点位。 */
  private applyMyLocationStyle(ctrl: map.MapComponentController): void {
    const style: mapCommon.MyLocationStyle = {
      anchorU: 0.5,
      anchorV: 0.5,
      displayType: mapCommon.MyLocationDisplayType.DEFAULT,
      radiusFillColor: 0x00000000
    }
    try {
      ctrl.setMyLocationStyle(style).catch((err: BusinessError) => {
        logw('setMyLocationStyle failed: ' + sv(err))
      })
    } catch (err) {
      logw('setMyLocationStyle threw: ' + sv(err))
    }
  }

  /**
   * 原生「回到当前位置」按钮点击处理。
   * SDK 不会替应用申请权限（mapservice 进程无应用上下文），未授权时
   * SDK 也不会定位/移相机——所以这里只保留"确保图层开着"，真正的
   * 权限申请 + 定位 + 移相机全部交给宿主回调
   * （MapEngineBindings → autoLocate(false)）完成。
   */
  private handleNativeMyLocationClick(): void {
    // 开启定位图层（蓝点常驻）
    this.setMyLocationLayerEnabled(true)
    // 交给应用层：申请权限 → 取位置 → 移相机
    if (this.onNativeMyLocationClick !== undefined) {
      this.onNativeMyLocationClick()
    }
  }

  /** 宿主回调：原生定位按钮被点击时通知 MapPage 做权限申请+定位 */
  onNativeMyLocationClick?: () => void

  /** 绑定标记点数据源。传 null 表示不画点。 */
  setMarkerProvider(provider: MapMarkerProvider | null): void {
    this.markerRequestSeq += 1
    this.clusterSyncSeq += 1
    this.provider = provider
  }

  /**
   * 点位渲染开关。
   * 保留这个内部状态是为了让数据源切换（换 provider）时能干净地清空旧点位；
   * 对外没有暴露成用户可关的开关——监控点位是应用主体内容，不该能被关掉。
   */
  setMarkersEnabled(enabled: boolean): void {
    if (this.markersEnabled === enabled) {
      return
    }
    this.markersEnabled = enabled
    this.markerRequestSeq += 1
    this.clusterSyncSeq += 1
    if (this.ready === MapReadyState.READY) {
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
    }
  }

  /**
   * 设置摄像头类别筛选（全部展示 / 仅进京证 / 仅高峰期 / 仅六环内），
   * 立即重渲染点位。只作用于数据源点位；用户手动添加的自定义点位不受影响。
   */
  setCameraFilter(filter: CameraFilterKind): void {
    if (this.cameraFilter === filter) {
      return
    }
    this.cameraFilter = filter
    logi('camera filter: ' + filter)
    if (this.ready === MapReadyState.READY) {
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
    }
  }

  /** 与类别筛选取交集；自定义点和区域提示不属于最近收录摄像头。 */
  async setRecentOnly(enabled: boolean): Promise<number> {
    if (this.recentOnly !== enabled) {
      this.recentOnly = enabled
      this.lodCacheTiers = null
      this.lodAppliedSrc = null
    }
    return this.refreshMarkers()
  }

  /** 北京零点或回前台时失效，静止地图也会移除过期角标。 */
  async refreshRecentDay(): Promise<void> {
    if (this.recencyDay !== beijingDay(Date.now())) {
      await this.refreshMarkers()
    }
  }

  /** 当前摄像头类别筛选 */
  getCameraFilter(): CameraFilterKind {
    return this.cameraFilter
  }

  // ==============================
  // 标记点
  // ==============================

  private readBounds(ctrl: map.MapComponentController): GeoBounds | null {
    try {
      // getVisibleRegion 挂在 Projection 上，不在 controller 上
      const region: mapCommon.VisibleRegion = ctrl.getProjection().getVisibleRegion()
      const bounds: mapCommon.LatLngBounds = region.bounds
      const result: GeoBounds = {
        southwest: {
          latitude: bounds.southwest.latitude,
          longitude: bounds.southwest.longitude,
          coord: CoordSystem.GCJ02
        },
        northeast: {
          latitude: bounds.northeast.latitude,
          longitude: bounds.northeast.longitude,
          coord: CoordSystem.GCJ02
        }
      }
      return result
    } catch (err) {
      logw('getVisibleRegion failed: ' + sv(err))
      return null
    }
  }

  /**
   * 首次渲染：地图就绪就按当前视口画一遍，同时留一个兜底定时器。
   * 视口还不可用（拿不到可视范围、范围退化）时不抢跑，交给 cameraIdle 与兜底定时器。
   */
  private scheduleInitialRender(): void {
    this.initialRenderPending = true
    this.clearInitialRenderTimer()
    this.initialRenderTimer = setTimeout(() => {
      this.initialRenderTimer = -1
      if (this.ready !== MapReadyState.READY || !this.markersEnabled || this.provider === null) {
        return
      }
      // 就绪时那次渲染已经把点位画上了就不重复画（这里只兜"没画上"的情况）
      if (this.clusterItemCount > 0) {
        return
      }
      logi('initial render fallback fired')
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
    }, INITIAL_RENDER_FALLBACK_MS)

    // 立刻画一遍（不等定位、不等 cameraIdle、不等兜底）。兜底定时器仍然留着，
    // 但它的回调会先看地图上有没有点位，画上了就直接返回。
    const ctrl: map.MapComponentController | undefined = this.ctrl
    if (ctrl === undefined) {
      return
    }
    const b: GeoBounds | null = this.readBounds(ctrl)
    if (b === null || !(b.northeast.latitude > b.southwest.latitude) ||
      !(b.northeast.longitude > b.southwest.longitude)) {
      logi('initial render skipped: viewport not usable yet')
      return
    }
    this.renderMarkers().catch((err: Object) => {
      loge('renderMarkers threw: ' + sv(err))
    })
  }

  private clearInitialRenderTimer(): void {
    if (this.initialRenderTimer !== -1) {
      clearTimeout(this.initialRenderTimer)
      this.initialRenderTimer = -1
    }
  }

  /**
   * cameraIdle：只在 LOD 档位变化时才重绘。
   * - 首刷挂起中：立刻按当前视口加载，不等定位。
   * - 其余情况：平移、同档位内缩放都不碰点位（海量点图层由原生 GPU 缩放，0 次 ArkTS 调用）；
   *   只有 zoom 越过档位阈值（含滞回）时才 setItems 原地换点集，合并连续缩放。
   */
  private onCameraIdle(ctrl: map.MapComponentController): void {
    if (this.ready !== MapReadyState.READY || !this.markersEnabled || this.provider === null) {
      return
    }
    if (this.initialRenderPending) {
      logi('cameraIdle: initial render (immediate)')
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
      return
    }
    if (this.currentLodTier < 0) {
      // 还没有成功落地过任何一档：补一次（数据晚到、上次渲染失败都会走到这里）
      this.scheduleIdleRender()
      return
    }
    const target: number = resolveLodTier(this.readZoom(ctrl), this.currentLodTier, this.routePolylines.length > 0)
    if (target === this.currentLodTier) {
      return
    }
    logi('cameraIdle: lod tier ' + this.currentLodTier + ' -> ' + target)
    this.scheduleIdleRender()
  }

  /**
   * 把 cameraIdle 触发的重建推迟到画面落定之后，并合并连续缩放。
   *
   * 【为什么不在 cameraIdle 里直接重建】见 CAMERA_IDLE_RENDER_DELAY_MS 的说明：
   * 重建一次要换掉整层 1500 个图元、约 1000 次跨进程图标传输，而 idle 那一刻
   * 地图表面还在合成最后一帧。持续放大缩小时每一次都会撞上，画面就会撕裂/花屏。
   * 首刷不排队（`initialRenderPending` 分支直接调 renderMarkers），这里只处理
   * "已经有图层、只是视口变了"的增量重建。
   */
  private scheduleIdleRender(): void {
    this.idleRenderCoalesced += 1
    if (this.idleRenderTimer !== -1) {
      clearTimeout(this.idleRenderTimer)
    }
    this.idleRenderTimer = setTimeout(() => {
      this.idleRenderTimer = -1
      const merged: number = this.idleRenderCoalesced
      this.idleRenderCoalesced = 0
      logi('[perf] idle render fired (merged=' + merged + ')')
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
    }, CAMERA_IDLE_RENDER_DELAY_MS)
  }

  private readZoom(ctrl: map.MapComponentController): number {
    try {
      return ctrl.getCameraPosition().zoom
    } catch (err) {
      logw('read zoom failed: ' + sv(err))
      return BEIJING_ZOOM
    }
  }

  /**
   * 按「数据源数组 + 摄像头类别筛选」缓存三档嵌套 LOD 点集。
   * 数据源数组（合并缓存）在数据换版前不变，筛选切换才重算；重算是纯本地分桶，约几毫秒。
   */
  private lodTiersFor(src: MapMarkerData[]): Array<Array<MapMarkerData>> {
    const cached: Array<Array<MapMarkerData>> | null = this.lodCacheTiers
    if (cached !== null && this.lodCacheSrc === src && this.lodCacheFilter === this.cameraFilter) {
      return cached
    }
    const t0: number = Date.now()
    const filtered: MapMarkerData[] = []
    for (let i = 0; i < src.length; i++) {
      if (matchesCameraFilter(src[i], this.cameraFilter)
        && (!this.recentOnly || (src[i].kind === MarkerKind.CAMERA
          && isRecentlyAdded(src[i].firstSeenAt, t0)))) {
        filtered.push(src[i])
      }
    }
    const idxTiers: Array<Array<number>> = buildNestedLodIndexTiers(filtered)
    const tiers: Array<Array<MapMarkerData>> = []
    for (let t = 0; t < idxTiers.length; t++) {
      const list: MapMarkerData[] = []
      const idx: Array<number> = idxTiers[t]
      for (let i = 0; i < idx.length; i++) {
        list.push(filtered[idx[i]])
      }
      tiers.push(list)
    }
    this.lodCacheSrc = src
    this.lodCacheFilter = this.cameraFilter
    this.lodCacheTiers = tiers
    logi('[perf] lod tiers built: ' + tiers[0].length + '/' + tiers[1].length + '/' + tiers[2].length
      + ' in ' + (Date.now() - t0) + 'ms')
    return tiers
  }

  private async renderMarkers(): Promise<void> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    // 正在渲染就把排队中的 idle 重建取消：本次渲染已经覆盖了它要画的东西
    if (this.idleRenderTimer !== -1) {
      clearTimeout(this.idleRenderTimer)
      this.idleRenderTimer = -1
      this.idleRenderCoalesced = 0
    }
    // 本次渲染即首刷的落地：清掉挂起态；兜底定时器不在这里取消（回调里看地图上有没有点位）
    this.initialRenderPending = false
    const provider = this.provider
    if (!this.markersEnabled || provider === null) {
      this.applyEmpty()
      this.emitMarkerCount()
      return
    }
    // 请求序号在 fetch 之前分配：慢旧请求晚完成时序号必定小于后发请求，不会覆盖新结果
    const reqSeq: number = ++this.markerRequestSeq
    const isStale = (): boolean => {
      return reqSeq !== this.markerRequestSeq
    }
    const t0: number = Date.now()
    const zoom: number = this.readZoom(ctrl)
    let result: MarkerFetchResult
    try {
      // 不再按视口取点：全城只有约 6400 点，整份交给海量点图层，平移/缩小永远没有空白边
      result = await provider.fetchMarkers(null, zoom)
    } catch (err) {
      loge('fetchMarkers failed: ' + sv(err))
      if (!isStale()) {
        this.applyEmpty()
        this.emitMarkerCount()
      }
      return
    }
    if (isStale()) {
      logi('renderMarkers: stale request dropped (seq=' + reqSeq + ')')
      return
    }
    const tFetch: number = Date.now()

    // 数据源未接入：保持空地图。这是真实状态，不是"附近没有点位"。
    if (!result.available) {
      this.applyEmpty()
      this.emitMarkerCount()
      return
    }

    const day: number = beijingDay(Date.now())
    if (day !== this.recencyDay) {
      this.recencyDay = day
      this.lodCacheTiers = null
      this.lodAppliedSrc = null
    }
    const tiers: Array<Array<MapMarkerData>> = this.lodTiersFor(result.markers)
    const tier: number = resolveLodTier(zoom, this.currentLodTier, this.routePolylines.length > 0)
    if (tier === this.currentLodTier && this.lodAppliedSrc === result.markers
      && this.lodAppliedFilter === this.cameraFilter) {
      this.emitMarkerCount()
      return
    }
    const applied: boolean = await this.syncMarkers(ctrl, tiers[tier], reqSeq, true)
    if (isStale()) {
      return
    }
    if (applied) {
      this.currentLodTier = tier
      this.lodAppliedSrc = result.markers
      this.lodAppliedFilter = this.cameraFilter
    }
    logi('[perf] renderMarkers: fetch=' + (tFetch - t0) + 'ms total=' + (Date.now() - t0)
      + 'ms tier=' + tier + ' zoom=' + Math.round(zoom * 100) / 100 + ' shown=' + tiers[tier].length
      + '/' + result.markers.length)
    this.emitMarkerCount()
  }

  private applyEmpty(): void {
    this.massItemData.clear()
    this.removeAllMassOverlays()
    this.clusterItemCount = 0
    this.currentLodTier = -1
    this.lodAppliedSrc = null
  }

  private emitMarkerCount(): void {
    this.onMarkerCountChange(this.markerCount())
  }

  /**
   * 把某一 LOD 档位的点位集合同步到常驻 MassPointOverlay。
   *
   * 【为什么用 MassPointOverlay】原 ClusterOverlay（1vp）每次重建要 ~1000 次 getCustomIcon
   * 跨进程回调 + 捏合帧内持续重算聚类。这里按「颜色+图形+新增角标」分成至多 9 个常驻图层，
   * 每层只在创建时传一次图标；平移与同档位缩放完全不碰 ArkTS，跨档只 setItems 原地换点。
   *
   * 坐标：数据集为 GCJ02 直接使用；内置少量 WGS84 点走本地换算（纯同步、零网络）。
   * 返回本次同步是否真正落地（被更新请求淘汰、图层创建失败返回 false）。
   */
  private async syncMarkers(ctrl: map.MapComponentController, markers: MapMarkerData[],
    reqSeq: number, showRecentBadge: boolean): Promise<boolean> {
    const t0: number = Date.now()
    const isStale = (): boolean => {
      return reqSeq !== this.markerRequestSeq || this.ctrl !== ctrl
    }
    if (isStale()) {
      return false
    }
    const buckets: Map<string, Array<mapCommon.MassPointItem>> = new Map<string, Array<mapCommon.MassPointItem>>()
    const styleColor: Map<string, string> = new Map<string, string>()
    const styleGlyph: Map<string, IconGlyph> = new Map<string, IconGlyph>()
    const nextData: Map<string, MapMarkerData> = new Map<string, MapMarkerData>()
    let alignFailed: number = 0
    let total: number = 0
    for (let i = 0; i < markers.length; i++) {
      const item: MapMarkerData = markers[i]
      let lat: number = item.position.latitude
      let lng: number = item.position.longitude
      if (item.position.coord === CoordSystem.WGS84) {
        const aligned: mapCommon.LatLng | null = this.localWgs84ToMap(item.position)
        if (aligned === null) {
          alignFailed += 1
          continue
        }
        lat = aligned.latitude
        lng = aligned.longitude
      }
      const color: string = markerIconColor(item)
      const glyph: IconGlyph = markerIconGlyph(item)
      const recent: boolean = showRecentBadge && item.kind === MarkerKind.CAMERA
        && isRecentlyAdded(item.firstSeenAt, t0)
      const key: string = markerStyleKey(color, glyph, recent)
      let bucket: Array<mapCommon.MassPointItem> | undefined = buckets.get(key)
      if (bucket === undefined) {
        bucket = []
        buckets.set(key, bucket)
        styleColor.set(key, color)
        styleGlyph.set(key, glyph)
      }
      const mpi: mapCommon.MassPointItem = { itemId: item.id, position: { latitude: lat, longitude: lng } }
      bucket.push(mpi)
      nextData.set(item.id, item)
      total += 1
    }
    if (alignFailed > 0) {
      loge('syncMarkers: ' + alignFailed + ' points skipped, 坐标无法对齐到底图')
    }
    const tBuild: number = Date.now()

    // 点击回查表先于图层更新发布：旧层存活期间点击仍能命中（同 id 数据不变）
    this.massItemData = nextData
    const runSeq: number = ++this.clusterSyncSeq

    // 绘制次序（底→顶）：灰 < 蓝钉 < 蓝相机 < 橙 < 红。新建的图层落在已有图层之上，
    // 所以出现「新样式排名低于已有最高排名」时整体撤掉重建，保证重点执法点不被灰点盖住。
    const orderedKeys: Array<string> = []
    for (let i = 0; i < ORDERED_STYLE_KEYS.length; i++) {
      orderedKeys.push(ORDERED_STYLE_KEYS[i])
    }
    buckets.forEach((_v: Array<mapCommon.MassPointItem>, key: string) => {
      if (orderedKeys.indexOf(key) < 0) {
        orderedKeys.push(key)
      }
    })
    let maxExistingRank: number = -1
    let minCreateRank: number = orderedKeys.length
    for (let r = 0; r < orderedKeys.length; r++) {
      const k: string = orderedKeys[r]
      const has: boolean = (buckets.get(k)?.length ?? 0) > 0
      if (this.massOverlays.has(k)) {
        maxExistingRank = r
      } else if (has && r < minCreateRank) {
        minCreateRank = r
      }
    }
    if (minCreateRank < maxExistingRank) {
      this.removeAllMassOverlays()
    }

    try {
      for (let r = 0; r < orderedKeys.length; r++) {
        const key: string = orderedKeys[r]
        const items: Array<mapCommon.MassPointItem> | undefined = buckets.get(key)
        const existing: map.MassPointOverlay | undefined = this.massOverlays.get(key)
        if (items === undefined || items.length === 0) {
          if (existing !== undefined) {
            this.removeMassOverlayQuietly(existing)
            this.massOverlays.delete(key)
          }
          continue
        }
        if (existing !== undefined) {
          existing.setItems(items)
          continue
        }
        const color: string | undefined = styleColor.get(key)
        const glyph: IconGlyph | undefined = styleGlyph.get(key)
        if (color === undefined || glyph === undefined) {
          continue
        }
        const icon: image.PixelMap | undefined = this.getMarkerIcon(color, glyph, key.endsWith('#new'))
        if (icon === undefined) {
          logw('mass overlay skipped: icon build failed for ' + key)
          continue
        }
        const overlay: map.MassPointOverlay = await ctrl.addMassPointOverlay({
          id: 'jx-mass-' + this.uid + '-' + (++this.massOverlaySeq),
          items: items,
          icon: icon,
          anchorU: 0.5,
          anchorV: 0.5
        })
        if (runSeq !== this.clusterSyncSeq || isStale()) {
          this.removeMassOverlayQuietly(overlay)
          return false
        }
        this.massOverlays.set(key, overlay)
      }
    } catch (err) {
      const e = err as BusinessError
      loge('mass point overlay sync failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
    this.clusterItemCount = total
    logi('[perf] syncMarkers(mass): build=' + (tBuild - t0) + 'ms total=' + (Date.now() - t0)
      + 'ms points=' + total + ' layers=' + this.massOverlays.size)
    return !isStale()
  }

  private removeMassOverlayQuietly(overlay: map.MassPointOverlay): void {
    try {
      overlay.remove()
    } catch (err) {
      logw('mass overlay remove failed: ' + sv(err))
    }
  }

  private removeAllMassOverlays(): void {
    this.massOverlays.forEach((overlay: map.MassPointOverlay) => {
      this.removeMassOverlayQuietly(overlay)
    })
    this.massOverlays.clear()
  }

  // ==============================
  // 标记图标
  // ==============================

  /**
   * 生成标记图标（纯像素数组 → PixelMap），同"颜色+图形"缓存复用。
   *
   * 【为什么不用 OffscreenCanvas】
   * 原实现用 OffscreenCanvasRenderingContext2D.getPixelMap() 取像素。
   * SDK 里 getPixelMap 只声明在 CanvasRenderer 上，而 OffscreenCanvasRenderingContext2D
   * 虽 extends CanvasRenderer，但运行时是否暴露该 C 接口并不保证——真机上标记图标
   * 从未生效。改为直接按像素填充构造 PixelMap：
   *   · 只依赖 image.ImageKit 的公开同步接口，无隐式 C 接口依赖；
   *   · 圆底 + 白色图形（摄像头/定位）在 CPU 上算，图形边缘 3x3 超采样抗锯齿，
   *     圆面固定 24vp，角标通过对称留白扩展，开销可忽略。
   * 返回 undefined 时调用方退回默认图钉样式，不影响点位上图。
   */
  private getMarkerIcon(color: string, glyph: IconGlyph, recent: boolean = false): image.PixelMap | undefined {
    const cacheKey: string = markerStyleKey(color, glyph, recent)
    const cached: image.PixelMap | undefined = this.dotIconCache.get(cacheKey)
    if (cached !== undefined) {
      return cached
    }
    try {
      // 物理像素尺寸：vp × 屏幕密度，保证在不同密度设备上视觉大小一致
      const density: number = this.displayDensity > 0 ? this.displayDensity : DEFAULT_DENSITY
      const sizePx: number = Math.min(MAX_ICON_PX, Math.max(MIN_ICON_PX, Math.round(MARKER_DOT_SIZE * density)))
      const outputSize: number = recent ? recentIconSize(sizePx) : sizePx
      const buf: ArrayBuffer = recent ? buildRecentIconPixels(sizePx, parseHexColor(color), glyph)
        : buildIconPixels(sizePx, parseHexColor(color), glyph)
      // 【关键】srcPixelFormat 必须显式声明为 RGBA_8888：
      // SDK 的默认值是 BGRA_8888，不声明会把像素缓冲的红蓝通道互换，
      // 表现为 A类红点变蓝、D类蓝点变橙（模拟器/真机均已实测复现）。
      const pm: image.PixelMap = image.createPixelMapFromPixelsSync(buf, {
        size: { width: outputSize, height: outputSize },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        alphaType: image.AlphaType.PREMUL,
        editable: false
      })
      this.dotIconCache.set(cacheKey, pm)
      logi('marker icon created: ' + cacheKey + ' px=' + sizePx)
      return pm
    } catch (err) {
      logw('create marker icon failed: ' + sv(err))
      return undefined
    }
  }

  /** 释放缓存的圆点图标资源 */
  private releaseDotIcons(): void {
    this.dotIconCache.forEach((pm: image.PixelMap) => {
      try {
        pm.release()
      } catch (err) {
        logw('release dot icon failed: ' + sv(err))
      }
    })
    this.dotIconCache.clear()
  }


  // ==============================
  // 标记刷新与清除
  // ==============================

  /** 清除全部标记，同时清掉搜索高亮 */
  clearMarkers(): void {
    this.markerRequestSeq += 1
    this.clusterSyncSeq += 1
    this.applyEmpty()
    this.clearSearchHighlight()
    this.emitMarkerCount()
    logi('markers cleared')
  }

  /** 重新从数据源拉取并刷新标记，返回刷新后的标记数量 */
  async refreshMarkers(): Promise<number> {
    await this.renderMarkers()
    return this.markerCount()
  }

  /**
   * 把相机移动到指定坐标（自动做坐标系对齐），返回是否成功。
   * 用于解析短信标注后把视野带到违法地点附近。
   */
  async moveCameraTo(point: GeoPoint, zoom: number): Promise<boolean> {
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      return false
    }
    const aligned: mapCommon.LatLng | null = await this.toMapCoord(point)
    if (aligned === null) {
      logw('moveCameraTo: 坐标无法对齐到底图')
      return false
    }
    try {
      ctrl.animateCamera(map.newLatLng(aligned, zoom), 400)
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('moveCameraTo failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  // ==============================
  // 搜索结果高亮
  // ==============================

  /**
   * 显示搜索结果高亮标记：在结果位置画一个醒目的靶心圆点，
   * 让用户跳转后能立即认出目标（数据点都画着同款小圆点，光跳过去认不出来）。
   * 临时 UI 提示：不进数据映射表、不进用户点位记录、不计入计数。
   * 重复调用先清旧标记；清除标记时一并清掉。
   */
  async showSearchHighlight(point: GeoPoint): Promise<boolean> {
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      return false
    }
    this.clearSearchHighlight()
    const aligned: mapCommon.LatLng | null = await this.toMapCoord(point)
    if (aligned === null) {
      logw('showSearchHighlight: 坐标无法对齐到底图')
      return false
    }
    try {
      this.highlightMarker = await ctrl.addMarker({
        position: aligned,
        title: '搜索结果',
        clickable: false,
        anchorU: 0.5,
        anchorV: 0.5,
        icon: this.getHighlightIcon()
      })
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('showSearchHighlight failed: ' + sv(e.code) + ' ' + sv(e.message))
      this.highlightMarker = undefined
      return false
    }
  }

  /** 清除搜索结果高亮标记 */
  clearSearchHighlight(): void {
    if (this.highlightMarker !== undefined) {
      try {
        this.highlightMarker.remove()
      } catch (err) {
        logw('clear search highlight failed: ' + sv(err))
      }
      this.highlightMarker = undefined
    }
  }

  /**
   * 同步手动途经点标记到地图。
   *
   * 途经点是路线面板打开时长按地图添加的，面板列表和地图标记必须一一对应：
   *   - 添加：在对应位置画一个品牌蓝圆环节点（带序号，与面板列表编号对应）；
   *   - 删除：移除对应 marker，剩余 marker 重编号（因为面板列表会重排）；
   *   - 清空：全部移除（关闭路线面板时调用）。
   *
   * 坐标已经是底图坐标系（GCJ02），不需要再 alignPointToMap。
   */
  async syncViaWaypointMarkers(points: Array<mapCommon.LatLng>): Promise<void> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    // 先清掉旧的，再按新列表画——编号会变，重画最保险
    this.clearViaWaypointMarkers()
    for (let i = 0; i < points.length; i++) {
      const p = points[i]
      try {
        const marker: map.Marker = await ctrl.addMarker({
          position: { latitude: p.latitude, longitude: p.longitude },
          title: '途经点 ' + (i + 1),
          clickable: false,
          anchorU: 0.5,
          anchorV: 0.5,
          icon: this.getViaWaypointIcon(i + 1)
        })
        this.viaWaypointMarkers.push(marker)
      } catch (err) {
        const e = err as BusinessError
        loge('add via waypoint marker failed: ' + sv(e.code) + ' ' + sv(e.message))
      }
    }
  }

  /** 清除所有手动途经点标记 */
  clearViaWaypointMarkers(): void {
    for (let i = 0; i < this.viaWaypointMarkers.length; i++) {
      try {
        this.viaWaypointMarkers[i].remove()
      } catch (err) {
        logw('remove via waypoint marker failed: ' + sv(err))
      }
    }
    this.viaWaypointMarkers = []
  }

  /**
   * 生成途经点图标：与路线面板的途经点节点样式统一——品牌蓝圆环 + 序号。
   * 白色光晕圈负责与底图/路线折线拉开层次，蓝环 + 白芯呼应面板的"空心圆环 + 中心点"，
   * 序号保留（面板列表按添加顺序编号，地图上一眼对应第几站）。
   * 32vp 尺寸，比摄像头点位大一圈，确保在路线上可辨认。
   */
  private getViaWaypointIcon(order: number): image.PixelMap | undefined {
    try {
      const size: number = 32
      const offCanvas: OffscreenCanvas = new OffscreenCanvas(size, size)
      const settings: RenderingContextSettings = new RenderingContextSettings(true)
      const ctx: OffscreenCanvasRenderingContext2D = offCanvas.getContext('2d', settings)
      const c: number = size / 2
      // 白色光晕圈：与地图底色/路线折线拉开层次（同搜索靶心图标的做法）
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(c, c, c, 0, 6.28)
      ctx.fill()
      // 品牌蓝圆环主体（accent_light，地图上比深 accent 更醒目）
      ctx.fillStyle = CANVAS_ACCENT_LIGHT
      ctx.beginPath()
      ctx.arc(c, c, c - 3, 0, 6.28)
      ctx.fill()
      // 白色内芯：留出 4px 蓝环，形成"路线节点"的圆环观感
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(c, c, c - 7, 0, 6.28)
      ctx.fill()
      // 品牌蓝序号：白芯上对比清晰
      ctx.fillStyle = '#0E7FD6'
      ctx.font = 'bold ' + String(Math.round(size * 0.45)) + 'px sans-serif'
      ctx.textAlign = 'center'
      ctx.textBaseline = 'middle'
      ctx.fillText(String(order), c, c + 1)
      return ctx.getPixelMap(0, 0, size, size)
    } catch (err) {
      logw('create via waypoint icon failed: ' + sv(err))
      return undefined
    }
  }

  /**
   * 同步手动避让点标记到地图（与 syncViaWaypointMarkers 同构）。
   *
   * 避让点是路线模式下长按地图设置的"路线不要经过这里"，面板列表和地图
   * 标记一一对应：添加画琥珀色「避」字圆点（带序号），删除/清空时对应移除。
   * 坐标已是底图坐标系（GCJ02），不需要再 alignPointToMap。
   */
  async syncAvoidPointMarkers(points: Array<mapCommon.LatLng>): Promise<void> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    this.clearAvoidPointMarkers()
    for (let i = 0; i < points.length; i++) {
      const p = points[i]
      try {
        const marker: map.Marker = await ctrl.addMarker({
          position: { latitude: p.latitude, longitude: p.longitude },
          title: '避让点 ' + (i + 1),
          clickable: false,
          anchorU: 0.5,
          anchorV: 0.5,
          icon: this.getAvoidPointIcon(i + 1)
        })
        this.avoidPointMarkers.push(marker)
      } catch (err) {
        const e = err as BusinessError
        loge('add avoid point marker failed: ' + sv(e.code) + ' ' + sv(e.message))
      }
    }
  }

  /** 清除所有手动避让点标记 */
  clearAvoidPointMarkers(): void {
    for (let i = 0; i < this.avoidPointMarkers.length; i++) {
      try {
        this.avoidPointMarkers[i].remove()
      } catch (err) {
        logw('remove avoid point marker failed: ' + sv(err))
      }
    }
    this.avoidPointMarkers = []
  }

  /**
   * 生成避让点图标：琥珀色警示语言，与途经点的品牌蓝"路线节点"一眼区分——
   * 蓝 = 要经过的一站，琥珀 = 要躲开的位置。
   * 结构与途经点图标同构（白光晕 + 彩环 + 白芯 + 彩色字符），32vp。
   */
  private getAvoidPointIcon(order: number): image.PixelMap | undefined {
    try {
      const size: number = 32
      const offCanvas: OffscreenCanvas = new OffscreenCanvas(size, size)
      const settings: RenderingContextSettings = new RenderingContextSettings(true)
      const ctx: OffscreenCanvasRenderingContext2D = offCanvas.getContext('2d', settings)
      const c: number = size / 2
      // 白色光晕圈：与底图/路线折线拉开层次
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(c, c, c, 0, 6.28)
      ctx.fill()
      // 琥珀色圆环主体（status_warning 同色值）
      ctx.fillStyle = '#B57B14'
      ctx.beginPath()
      ctx.arc(c, c, c - 3, 0, 6.28)
      ctx.fill()
      // 白色内芯：留出 4px 琥珀环
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(c, c, c - 7, 0, 6.28)
      ctx.fill()
      // 琥珀「避」字 + 序号：单字辨语义，序号对应面板列表
      ctx.fillStyle = '#B57B14'
      ctx.font = 'bold ' + String(Math.round(size * 0.34)) + 'px sans-serif'
      ctx.textAlign = 'center'
      ctx.textBaseline = 'middle'
      ctx.fillText('避' + String(order), c, c + 1)
      return ctx.getPixelMap(0, 0, size, size)
    } catch (err) {
      logw('create avoid point icon failed: ' + sv(err))
      return undefined
    }
  }

  /**
   * 生成搜索结果靶心图标（24vp，大于普通 16vp 圆点）：
   * 白色光晕圈 + 浅蓝外环 + 白色内芯，与状态色圆点明显区分。
   */
  private getHighlightIcon(): image.PixelMap | undefined {
    if (this.highlightIcon !== undefined) {
      return this.highlightIcon
    }
    try {
      const offCanvas: OffscreenCanvas = new OffscreenCanvas(HIGHLIGHT_DOT_SIZE, HIGHLIGHT_DOT_SIZE)
      const settings: RenderingContextSettings = new RenderingContextSettings(true)
      const ctx: OffscreenCanvasRenderingContext2D = offCanvas.getContext('2d', settings)
      const c: number = HIGHLIGHT_DOT_SIZE / 2
      // 白色光晕圈
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(c, c, c, 0, 6.28)
      ctx.fill()
      // 浅蓝外环（品牌色系，区别于绿/橙状态点）
      ctx.fillStyle = CANVAS_ACCENT_LIGHT
      ctx.beginPath()
      ctx.arc(c, c, c - 2, 0, 6.28)
      ctx.fill()
      // 白色内芯（靶心）
      ctx.fillStyle = '#FFFFFF'
      ctx.beginPath()
      ctx.arc(c, c, HIGHLIGHT_DOT_SIZE / 6, 0, 6.28)
      ctx.fill()
      this.highlightIcon = ctx.getPixelMap(0, 0, HIGHLIGHT_DOT_SIZE, HIGHLIGHT_DOT_SIZE)
      logi('highlight icon created')
      return this.highlightIcon
    } catch (err) {
      logw('create highlight icon failed: ' + sv(err))
      return undefined
    }
  }

  /** 释放搜索结果高亮图标资源 */
  private releaseHighlightIcon(): void {
    if (this.highlightIcon !== undefined) {
      try {
        this.highlightIcon.release()
      } catch (err) {
        logw('release highlight icon failed: ' + sv(err))
      }
      this.highlightIcon = undefined
    }
  }
}

/** 缩放级别的可读描述 */
export function zoomLabel(zoom: number): string {
  if (zoom >= 16) {
    return '街道'
  }
  if (zoom >= 13) {
    return '街区'
  }
  if (zoom >= 10) {
    return '城区'
  }
  return '全市'
}
