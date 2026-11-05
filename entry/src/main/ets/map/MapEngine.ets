/**
 * 京行地图 - 地图内核封装（纯逻辑，不含 UI）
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
  COLOR_ACCENT_LIGHT,
  COLOR_CAMERA_INNER_PERMIT,
  COLOR_CAMERA_OUTER_PERMIT,
  COLOR_CAMERA_PEAK_HOURS,
  COLOR_CAMERA_STOPPED,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING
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
import { VerifyStatus } from '../models/RoadModel'
import { AvoidFailedCluster } from '../services/RouteService'
import {
  BASE_DPI,
  buildIconPixels,
  buildStackIconPixels,
  DEFAULT_DENSITY,
  IconGlyph,
  MAX_ICON_PX,
  markerIconColor,
  markerIconGlyph,
  MIN_ICON_PX,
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
 * 单次交给 SDK 的点位上限：超过则按网格抽稀（每格保留一个真实点位）。
 * 实测 SDK 出首点的延迟随点数增长（337→0.08s / 5185→4.9s / 6343→5-7s），
 * 中低缩放级别视口框内动辄数千点，不设上限则每次重建都要等数秒。
 * 街道级（z14+）视口内点数天然低于该值，抽稀不生效、仍是全量拆分显示。
 */
const MAX_RENDER_ITEMS: number = 1500

/**
 * 缩放裁剪阈值（按跨度倍数）：已加载范围虽然仍覆盖视口，但跨度超过视口
 * 这个倍数时按紧视口重建。取点范围 = 视口外扩一倍（跨度 3 倍），刚加载完
 * 比值恰为 3，留 0.5 余量避免浮点误差触发无谓重建；向下放大一级跨度减半、
 * 比值翻倍到 6 即触发收紧。平移不改变比值，不受影响。
 */
const TRIM_SPAN_FACTOR: number = 3.5

/**
 * 标记图标尺寸（vp，像素单位与 vp 一致）。
 * 统一"圆形底色 + 白色图形"样式：摄像头点位内嵌白色摄像头图形，
 * 区域提示内嵌白色定位图形（不用摄像头图形，避免误解为执法点），
 * 颜色按 A/B/C/D 分类着色。16vp 放不下可辨认的图形，放大到 20vp。
 */
const MARKER_DOT_SIZE: number = 20

/** 搜索结果高亮靶心图标尺寸（vp），大于普通圆点以示区分 */
const HIGHLIGHT_DOT_SIZE: number = 24
/** 圆点内芯与光晕的半径差（vp），即白边宽度 */
const MARKER_DOT_RING: number = 2

/** 路线折线颜色（ARGB）：主选为主题蓝，备选为半透明灰蓝 */
const ROUTE_LINE_MAIN_COLOR: number = 0xFF65B8FF
const ROUTE_LINE_ALT_COLOR: number = 0x6690A4B5
/** 路线折线宽度（vp）：主选粗、备选细，视觉区分主备方案 */
const ROUTE_LINE_MAIN_WIDTH: number = 9
const ROUTE_LINE_ALT_WIDTH: number = 5
/** 应用内导航中"已走过 / 尚未到达"整段路线的底色（ARGB）：淡蓝，压在亮蓝导航段下面 */
const ROUTE_LINE_NAV_BASE_COLOR: number = 0x9964B4F0
/** 应用内导航"剩余路径"段颜色（ARGB）：亮蓝，与整条路线底色形成对比 */
const ROUTE_LINE_NAV_HEAD_COLOR: number = 0xFF1F7FE8
const ROUTE_LINE_NAV_HEAD_WIDTH: number = 11

/** 弧长折算用的地球近似半径（米）与弧度换算（导航进度描线切片用） */
const NAV_EARTH_RADIUS_M: number = 6371000
const NAV_DEG_TO_RAD: number = Math.PI / 180

/** 规避失败红圈样式（ARGB）：红描边 + 低透明红填充，圈出无法避开的在拍点位簇 */
const AVOID_FAIL_CIRCLE_STROKE: number = 0xFFE64340
const AVOID_FAIL_CIRCLE_FILL: number = 0x26E64340
const AVOID_FAIL_CIRCLE_STROKE_WIDTH: number = 6

/** 标记碰撞优先级（Map Kit MarkerOptions.priority：值越小越优先，范围 0~65535）。 */
const MARKER_PRIORITY: number = 100
/** "我的位置"标记优先级，高于全部业务点位 */
const MY_LOCATION_PRIORITY: number = 0

/**
 * 聚合半径（vp）：数据源点位屏幕距离小于该值时才合并渲染（ClusterOverlay 参数）。
 * 拆分显示策略：取最小可见距离，点位全部独立成点、不画数量气泡
 * （小尺寸下数字不可读，实测效果差），只有近乎完全重叠的点位才合并成"双层圆点"提示。
 */
const CLUSTER_DISTANCE_VP: number = 1
/** 点击聚合气泡后按边界缩放的屏幕留白（vp） */
const CLUSTER_BOUNDS_PADDING_VP: number = 80
/** 重叠提示图标（双层圆点）后圆颜色：中性蓝灰，不与 A/B/C/D 分类色混淆 */
const STACK_BACK_COLOR: string = '#78909C'

/** 标记图标内嵌的白色图形样式 */
enum IconGlyph {
  /** 无图形（纯圆点，自定义点位等） */
  NONE,
  /** 摄像头图形（执法/停拍摄像头点位） */
  CAMERA,
  /** 定位图形（六环外区域提示，不用摄像头图形以免误解为执法点） */
  PIN
}


/**
 * 聚合图层条目：携带完整点位数据，点击点位/重叠提示时据此识别地点。
 * 数据源点位（数千条）全部走这个容器交给 ClusterOverlay 渲染——
 * 拆分显示：每个点位独立成点，不再逐条 addMarker
 * （逐条 await 6327 次需要数秒到数十秒，不可接受）。
 */
class DataClusterItem extends mapCommon.ClusterItem {
  /** 点击时回查的点位完整数据 */
  data: MapMarkerData

  constructor(position: mapCommon.LatLng, data: MapMarkerData) {
    super()
    this.position = position
    this.data = data
  }
}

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
  private ready: MapReadyState = MapReadyState.INITIALIZING
  private detail: string = ''
  /** 路线模式当前画在图上的折线（备选 + 主选），退出/重画时整体移除 */
  private routePolylines: Array<map.MapPolyline> = []
  /** 规避失败时圈出的在拍点位簇红圈，切换方案/退出路线模式时移除 */
  private avoidCircles: Array<map.MapCircle> = []
  private watchdogTimer: number = -1
  private healthTimer: number = -1
  private healthAttempt: number = 0
  private lastCommandSeq: number = 0
  private markersEnabled: boolean = true
  private trafficEnabled: boolean = false
  /** 摄像头类别筛选：渲染前按它过滤数据源点位（自定义点位不受影响） */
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
  private appliedMarkers: Map<string, map.Marker> = new Map<string, map.Marker>()
  private sdkIdToDataId: Map<string, string> = new Map<string, string>()
  /** dataId → 点位完整数据，点击标记时据此识别对应地点 */
  private dataById: Map<string, MapMarkerData> = new Map<string, MapMarkerData>()
  /**
   * 用户主动添加的点位（"加标记"、违法短信解析结果）。
   * 刷新、类别筛选只同步数据源点位；用户点位在每次同步后补画，
   * 不会因刷新凭空消失。
   */
  private userMarkers: Map<string, MapMarkerData> = new Map<string, MapMarkerData>()
  /** 圆点图标缓存（颜色 → PixelMap），密集点位复用同一份图标，不逐点重画 */
  private dotIconCache: Map<string, image.PixelMap> = new Map<string, image.PixelMap>()
  /** 数据源点位的聚合图层（ClusterOverlay，拆分显示：距离阈值 1vp，仅近完全重叠点合并成双层圆点提示） */
  private clusterOverlay: map.ClusterOverlay | null = null
  /** 聚合图层内的数据源点位数（计数时与 appliedMarkers 相加） */
  private clusterItemCount: number = 0
  /** 聚合同步序号：防止多次 syncMarkers 并发交错导致旧结果覆盖新结果 */
  private clusterSyncSeq: number = 0
  /** getCustomIcon 回调累计次数（性能打点：观察 SDK 图标请求的总量与节奏） */
  private clusterIconCallCount: number = 0
  /** getCustomIcon 首次回调时间戳（配合次数算速率） */
  private clusterIconCallFirstTs: number = 0
  /**
   * 当前聚合图层已加载点位的地理范围（GCJ02，含外扩余量）。
   * 视口增量加载的判据：视口仍在该范围内且范围没有比视口大太多时不重建；
   * 移出范围、或向下放大后范围明显大于视口（缩放裁剪）时按新视口重新取点。
   */
  private loadedBounds: GeoBounds | null = null
  /** 首次渲染挂起中：等 cameraIdle（定位把相机带到目标位置）触发首刷，避免先按默认城市视野慢加载 */
  private initialRenderPending: boolean = false
  /** 首次渲染兜底定时器 id */
  private initialRenderTimer: number = -1
  /** 搜索结果高亮标记（临时 UI 提示，不属于数据点位/用户点位，不参与计数） */
  private highlightMarker: map.Marker | undefined
  /** 搜索结果高亮图标（靶心样式，单例缓存） */
  private highlightIcon: image.PixelMap | undefined

  /** 当前是否已就绪。页面用它决定按钮是否可点。 */
  isReady(): boolean {
    return this.ready === MapReadyState.READY
  }

  getReadyState(): MapReadyState {
    return this.ready
  }

  /** 当前已画上的数据源标记数量（"我的位置"标记不计入）。聚合图层与普通标记合计。 */
  markerCount(): number {
    return this.clusterItemCount + this.appliedMarkers.size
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
    this.ctrl = ctrl
    logi('attach uid=' + this.uid)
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
    // mapLoad 可能已在控制器回调前派发完（缓存命中的快路径），健康检查兜底
    try {
      this.scheduleHealthCheck()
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
    this.clearTimers()
    this.applyEmpty()
    this.clearSearchHighlight()
    this.removeMyLocationMarker()
    this.releaseDotIcons()
    this.releaseHighlightIcon()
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
  }

  /**
   * 健康检查调度与执行。
   *
   * 为什么不能只等 mapLoad：快路径下事件可能在监听绑定前就派发完。
   * 为什么不能只靠 getCameraPosition：鉴权失败时它照样返回正常值（PROBE-2 实测）。
   * 所以这里组合两个信号：内核活着（camera 可读）+ 云端可达且鉴权通过（rectify 成功）。
   */
  private scheduleHealthCheck(): void {
    if (this.healthTimer !== -1) {
      clearTimeout(this.healthTimer)
      this.healthTimer = -1
    }
    this.healthTimer = setTimeout(() => {
      this.healthTimer = -1
      this.runHealthCheck().catch((err: Object) => {
        loge('runHealthCheck threw: ' + sv(err))
      })
    }, HEALTH_DELAY_MS)
  }

  private async runHealthCheck(): Promise<void> {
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
        this.scheduleHealthCheck()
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
        this.scheduleHealthCheck()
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
        if (out !== undefined && out.length > 0 && out[0].location !== undefined) {
          logi('health catch-up: kernel alive + cloud auth ok, mapLoad missed (race)')
          this.markReady(ctrl, 'health catch-up')
          return
        }
        logw('health check: rectify returned empty, keep waiting')
      } catch (err) {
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
    this.healthAttempt += 1
    if (this.healthAttempt >= HEALTH_MAX_ATTEMPTS) {
      this.fail('地图加载超时，请检查网络后重试')
    } else {
      this.scheduleHealthCheck()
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
    // 不立即按初始相机（城市视野）全量加载——那会把六千点位全交给 ClusterOverlay，
    // SDK 出首点要等数秒。挂起首刷，等定位把相机带到目标位置后由 cameraIdle 按视口加载。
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
      logi('event mapLoad')
      this.markReady(ctrl, 'mapLoad event')
    })

    events.on('cameraIdle', () => {
      this.pushViewState(ctrl)
      this.onCameraIdle(ctrl)
    })

    logi('bindEvents: mapLoad + cameraIdle registered')

    events.on('markerClick', (marker: map.Marker) => {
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
      const dataId: string | undefined = this.sdkIdToDataId.get(marker.getId())
      if (dataId !== undefined) {
        const data: MapMarkerData | undefined = this.dataById.get(dataId)
        if (data !== undefined) {
          this.onMarkerClick(data)
        }
      }
    })

    logi('bindEvents: markerClick registered')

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
          return { latitude: fixed.latitude, longitude: fixed.longitude }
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
      return { latitude: local.latitude, longitude: local.longitude }
    } catch (err) {
      const e = err as BusinessError
      loge('convertCoordinateSync failed: ' + sv(e.code) + ' ' + sv(e.message))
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
    for (let i = 0; i < points.length; i++) {
      if (points[i].coord === CoordSystem.WGS84) {
        wgsIndexes.push(i)
      } else {
        out[i] = { latitude: points[i].latitude, longitude: points[i].longitude }
      }
    }
    if (wgsIndexes.length === 0) {
      return out
    }

    // 批量权威换算（一次网络调用）
    if (this.context !== undefined && wgsIndexes.length > 0) {
      try {
        const ask: Array<mapCommon.CoordinateLatLng> = wgsIndexes.map((idx: number): mapCommon.CoordinateLatLng => {
          return {
            coordinateType: mapCommon.CoordinateType.WGS84,
            location: { latitude: points[idx].latitude, longitude: points[idx].longitude }
          }
        })
        const fixed: Array<mapCommon.CoordinateLatLng> = await map.rectifyCoordinate(this.context, ask)
        if (fixed !== undefined && fixed.length === ask.length) {
          for (let i = 0; i < wgsIndexes.length; i++) {
            if (fixed[i].location !== undefined) {
              out[wgsIndexes[i]] = { latitude: fixed[i].location.latitude, longitude: fixed[i].location.longitude }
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
   * 画路线：备选灰细线先画、主选蓝粗线后画（后画的覆盖在上层）。
   * 重复调用自动清掉旧线再画。折线坐标必须是底图坐标系
   * （navi 路径规划返回的 overviewPolyline 本身就是，直接可用）。
   */
  async showRouteLines(primary: mapCommon.LatLng[],
    alternatives: Array<mapCommon.LatLng[]>): Promise<boolean> {
    this.clearRouteLines()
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
        const alt: map.MapPolyline = await ctrl.addPolyline({
          points: pts,
          clickable: false,
          color: ROUTE_LINE_ALT_COLOR,
          width: ROUTE_LINE_ALT_WIDTH
        })
        this.routePolylines.push(alt)
      }
      if (primary.length >= 2) {
        const main: map.MapPolyline = await ctrl.addPolyline({
          points: primary,
          clickable: false,
          color: ROUTE_LINE_MAIN_COLOR,
          width: ROUTE_LINE_MAIN_WIDTH
        })
        this.routePolylines.push(main)
      }
      logi('route lines drawn: alt=' + (this.routePolylines.length - 1) + ' primary=1')
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('addPolyline failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /** 清除路线折线（进入/退出路线模式、切换方案时调用） */
  clearRouteLines(): void {
    for (let i = 0; i < this.routePolylines.length; i++) {
      try {
        this.routePolylines[i].remove()
      } catch (err) {
        logw('route line remove failed: ' + sv(err))
      }
    }
    this.routePolylines = []
  }

  /**
   * 应用内导航描线：整条路线铺一层淡蓝底，再把"起点 → 当前投影点"已行驶段叠亮蓝，
   * 走到哪、还剩多远一眼可见。Map Kit 单条 polyline 只有一种颜色，所以进度段按
   * 折线点切片单独画一条（两段共用同一批点位，接缝处严丝合缝）。
   * 传空数组即清除；与 showRouteLines 共用 routePolylines 句柄，切换方案/退出
   * 路线时由 clearRouteLines 统一清掉，不会残留。
   */
  async showNavProgressLine(points: mapCommon.LatLng[], traveledM: number): Promise<boolean> {
    this.clearRouteLines()
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      logw('showNavProgressLine dropped: not ready')
      return false
    }
    if (points.length < 2) {
      return true
    }
    try {
      const base: map.MapPolyline = await ctrl.addPolyline({
        points: points,
        clickable: false,
        color: ROUTE_LINE_NAV_BASE_COLOR,
        width: ROUTE_LINE_MAIN_WIDTH
      })
      this.routePolylines.push(base)
      const head: mapCommon.LatLng[] = MapEngine.sliceByArclen(points, traveledM)
      if (head.length >= 2) {
        const done: map.MapPolyline = await ctrl.addPolyline({
          points: head,
          clickable: false,
          color: ROUTE_LINE_NAV_HEAD_COLOR,
          width: ROUTE_LINE_NAV_HEAD_WIDTH
        })
        this.routePolylines.push(done)
      }
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('showNavProgressLine failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /**
   * 取折线"起点 → 弧长 targetM 处"的点序列（末尾接一个插值点，接缝平滑）。
   * 米制近似与 RouteService 一致：纬度中值处做经度 cos 校正。
   */
  private static sliceByArclen(points: mapCommon.LatLng[], targetM: number): mapCommon.LatLng[] {
    const out: mapCommon.LatLng[] = []
    if (points.length === 0) {
      return out
    }
    out.push(points[0])
    if (targetM <= 0) {
      return out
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
        return out
      }
      acc += segM
      out.push(b)
    }
    return out
  }

  /**
   * 规避失败时用红圈圈出仍无法避开的在拍点位簇（"哪里失败"可视化）。
   * 重复调用先清旧圈再画。簇中心/半径由 RouteService 比对得出（底图坐标系）。
   */
  async showAvoidFailureCircles(clusters: Array<AvoidFailedCluster>): Promise<boolean> {
    this.clearAvoidFailureCircles()
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      logw('showAvoidFailureCircles dropped: not ready')
      return false
    }
    try {
      for (let i = 0; i < clusters.length; i++) {
        const circle: map.MapCircle = await ctrl.addCircle({
          center: clusters[i].center,
          radius: clusters[i].radiusM,
          clickable: false,
          fillColor: AVOID_FAIL_CIRCLE_FILL,
          strokeColor: AVOID_FAIL_CIRCLE_STROKE,
          strokeWidth: AVOID_FAIL_CIRCLE_STROKE_WIDTH
        })
        this.avoidCircles.push(circle)
      }
      logi('avoid failure circles drawn: ' + this.avoidCircles.length)
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('addCircle failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /** 清除规避失败红圈（切换到无失败标记的方案、退出路线模式时调用） */
  clearAvoidFailureCircles(): void {
    for (let i = 0; i < this.avoidCircles.length; i++) {
      try {
        this.avoidCircles[i].remove()
      } catch (err) {
        logw('avoid circle remove failed: ' + sv(err))
      }
    }
    this.avoidCircles = []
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
   * Map Kit 自带"我的位置"图层开关（定位图标，连续定位）。
   * 必须在定位权限已授予后开启，否则图层不生效。
   * 图标展示模式为 TRACK_ROTATE：带方向箭头，跟随设备移动与旋转，
   * 相机不强制居中（用户手动拖动地图后不会被拽回）。
   */
  setMyLocationLayerEnabled(enabled: boolean): void {
    this.myLocationLayerOn = enabled
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    try {
      ctrl.setMyLocationEnabled(enabled)
      if (enabled) {
        const style: mapCommon.MyLocationStyle = {
          anchorU: 0.5,
          anchorV: 0.5,
          displayType: mapCommon.MyLocationDisplayType.TRACK_ROTATE
        }
        ctrl.setMyLocationStyle(style).catch((err: BusinessError) => {
          logw('setMyLocationStyle failed: ' + sv(err))
        })
      }
      logi('my location layer ' + (enabled ? 'on' : 'off'))
    } catch (err) {
      logw('setMyLocationEnabled failed: ' + sv(err))
    }
  }

  /** 绑定标记点数据源。传 null 表示不画点。 */
  setMarkerProvider(provider: MapMarkerProvider | null): void {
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
   * 挂起首次渲染：等 cameraIdle 触发（定位把相机带到目标位置后按当时视口增量加载，
   * 首点毫秒级出来）。相机迟迟不动（权限弹窗、定位失败）由兜底定时器按时加载。
   */
  private scheduleInitialRender(): void {
    this.initialRenderPending = true
    this.clearInitialRenderTimer()
    this.initialRenderTimer = setTimeout(() => {
      this.initialRenderTimer = -1
      if (!this.initialRenderPending || this.ready !== MapReadyState.READY) {
        return
      }
      logi('initial render fallback fired')
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
    }, INITIAL_RENDER_FALLBACK_MS)
  }

  private clearInitialRenderTimer(): void {
    if (this.initialRenderTimer !== -1) {
      clearTimeout(this.initialRenderTimer)
      this.initialRenderTimer = -1
    }
  }

  /** 相机是否仍停在 MapOptions 初始位置（北京中心 z10.5）——判断定位是否已把相机带走 */
  private isAtInitialCamera(ctrl: map.MapComponentController): boolean {
    try {
      const pos: mapCommon.CameraPosition = ctrl.getCameraPosition()
      return Math.abs(pos.target.latitude - BEIJING_CENTER.latitude) < 1e-6 &&
        Math.abs(pos.target.longitude - BEIJING_CENTER.longitude) < 1e-6 &&
        Math.abs(pos.zoom - BEIJING_ZOOM) < 1e-4
    } catch (err) {
      return false
    }
  }

  /**
   * cameraIdle：视口增量加载的触发点。
   * - 首刷挂起中：相机已离开初始默认位置（定位就位）就按当时视口加载；
   *   还停在默认位置则继续等（现在加载就是按城市视野全量走慢路径）。
   * - 已有加载范围：视口仍在范围内且范围未显著大于视口时不重建（省一次重建）；
   *   移出范围按新视口重取；仍在范围内但范围比视口大太多（向下放大后）也重取——
   *   缩放裁剪，让 SDK 拿到的点数随放大迅速下降（配合网格抽稀见 MAX_RENDER_ITEMS）。
   * - 尚无加载范围且不在首刷流程：说明一次同步正在进行中（范围在完成后回填），
   *   不抢跑，避免级联重建。
   */
  private onCameraIdle(ctrl: map.MapComponentController): void {
    if (this.ready !== MapReadyState.READY || !this.markersEnabled || this.provider === null) {
      return
    }
    if (this.initialRenderPending) {
      if (this.isAtInitialCamera(ctrl)) {
        return
      }
      logi('cameraIdle: initial render (camera in place)')
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
      return
    }
    if (this.loadedBounds === null) {
      return
    }
    const visible: GeoBounds | null = this.readBounds(ctrl)
    if (visible === null) {
      return
    }
    if (MapEngine.boundsContains(this.loadedBounds, visible)) {
      // 视口仍在已加载范围内。但若范围比视口大太多（向下放大后），按紧视口重建，
      // 让 SDK 拿到的点数随放大迅速下降，避免每次缩放都对大点集重新聚类。
      const latRatio: number = (this.loadedBounds.northeast.latitude - this.loadedBounds.southwest.latitude) /
        Math.max(visible.northeast.latitude - visible.southwest.latitude, 1e-9)
      const lngRatio: number = (this.loadedBounds.northeast.longitude - this.loadedBounds.southwest.longitude) /
        Math.max(visible.northeast.longitude - visible.southwest.longitude, 1e-9)
      if (latRatio <= TRIM_SPAN_FACTOR && lngRatio <= TRIM_SPAN_FACTOR) {
        return
      }
      logi('cameraIdle: loaded bounds much larger than viewport, trim re-render (latRatio=' +
        Math.round(latRatio * 10) / 10 + ')')
      this.renderMarkers().catch((err: Object) => {
        loge('renderMarkers threw: ' + sv(err))
      })
      return
    }
    logi('cameraIdle: viewport out of loaded bounds, re-render')
    this.renderMarkers().catch((err: Object) => {
      loge('renderMarkers threw: ' + sv(err))
    })
  }

  /**
   * 取点范围 = 当前可视范围（GCJ02）向四周外扩一倍：
   * 平移不超过半个视野时视口仍在已加载范围内，不触发重建；
   * 缩放/平移超出后按新范围重取。坐标系差值（WGS84 数据集 ≈ 数百米）
   * 被外扩余量覆盖，不做二次换算。
   */
  private paddedBounds(ctrl: map.MapComponentController): GeoBounds | null {
    const visible: GeoBounds | null = this.readBounds(ctrl)
    if (visible === null) {
      return null
    }
    const latSpan: number = visible.northeast.latitude - visible.southwest.latitude
    const lngSpan: number = visible.northeast.longitude - visible.southwest.longitude
    return {
      southwest: {
        latitude: visible.southwest.latitude - latSpan,
        longitude: visible.southwest.longitude - lngSpan,
        coord: CoordSystem.GCJ02
      },
      northeast: {
        latitude: visible.northeast.latitude + latSpan,
        longitude: visible.northeast.longitude + lngSpan,
        coord: CoordSystem.GCJ02
      }
    }
  }

  /** inner 是否完整落在 outer 内（经纬度均为普通数值比较，不处理跨经度换日线的回绕） */
  private static boundsContains(outer: GeoBounds, inner: GeoBounds): boolean {
    return inner.southwest.latitude >= outer.southwest.latitude &&
      inner.northeast.latitude <= outer.northeast.latitude &&
      inner.southwest.longitude >= outer.southwest.longitude &&
      inner.northeast.longitude <= outer.northeast.longitude
  }

  /**
   * 网格抽稀：把 bounds 划成约 limit 个网格，每个格子只保留第一个落进来的点位。
   * 保留的是原始数据点（不是合成点），id/分类/点击行为全部不变，放大后视口点数
   * 降回阈值以下即恢复全量。格子按经纬度等分，中低缩放级别下足够均匀；
   * 点位与范围的坐标系差值（WGS84 vs GCJ02 ≈ 数百米）远小于格子尺寸（公里级），
   * 不影响"每格一点"的语义。
   */
  private static thinByGrid(src: MapMarkerData[], bounds: GeoBounds, limit: number): MapMarkerData[] {
    const latSpan: number = Math.max(bounds.northeast.latitude - bounds.southwest.latitude, 1e-9)
    const lngSpan: number = Math.max(bounds.northeast.longitude - bounds.southwest.longitude, 1e-9)
    const cell: number = Math.sqrt((latSpan * lngSpan) / limit)
    if (!(cell > 0)) {
      return src
    }
    const picked: Map<string, MapMarkerData> = new Map<string, MapMarkerData>()
    for (let i = 0; i < src.length; i++) {
      const p: GeoPoint = src[i].position
      const key: string = Math.floor((p.latitude - bounds.southwest.latitude) / cell) + '|' +
        Math.floor((p.longitude - bounds.southwest.longitude) / cell)
      if (!picked.has(key)) {
        picked.set(key, src[i])
      }
    }
    const out: MapMarkerData[] = []
    picked.forEach((v: MapMarkerData) => {
      out.push(v)
    })
    return out
  }

  private async renderMarkers(): Promise<void> {
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    // 本次渲染即首刷的落地：清掉挂起态，兜底定时器不再需要（早退分支也必须清，否则之后每次 cameraIdle 空转重试）
    this.clearInitialRenderTimer()
    this.initialRenderPending = false
    const provider = this.provider
    if (!this.markersEnabled || provider === null) {
      this.applyEmpty()
      this.emitMarkerCount()
      return
    }
    const bounds: GeoBounds | null = this.paddedBounds(ctrl)
    const t0: number = Date.now()
    let result: MarkerFetchResult
    try {
      result = await provider.fetchMarkers(bounds, ctrl.getCameraPosition().zoom)
    } catch (err) {
      loge('fetchMarkers failed: ' + sv(err))
      this.applyEmpty()
      this.emitMarkerCount()
      return
    }
    const tFetch: number = Date.now()

    // 数据源未接入：保持空地图。这是真实状态，不是"附近没有点位"。
    if (!result.available) {
      this.applyEmpty()
      this.emitMarkerCount()
      return
    }

    // 摄像头类别筛选：按当前类别过滤后再上图。
    // 点位被筛掉是筛选结果，不是"数据没有了"，筛选本身不改变数据源。
    let visible: MapMarkerData[] = result.markers.filter((item: MapMarkerData): boolean => {
      return matchesCameraFilter(item, this.cameraFilter)
    })
    // 网格抽稀：点数超过单次渲染上限时每格保留一个真实点位，控制交给 SDK 的规模。
    // 抽稀只发生在中低缩放级别；放大到街道级后视口点数低于阈值，自动恢复全量。
    let thinnedCount: number = 0
    if (bounds !== null && visible.length > MAX_RENDER_ITEMS) {
      thinnedCount = visible.length
      visible = MapEngine.thinByGrid(visible, bounds, MAX_RENDER_ITEMS)
      logi('[perf] grid thin: ' + thinnedCount + ' -> ' + visible.length)
    }
    const tFilter: number = Date.now()

    // 只有本次同步真正落地（没被更新的同步淘汰）才回填加载范围，
    // 否则旧同步会把新同步的范围判据写错，导致该重建时不重建。
    const applied: boolean = await this.syncMarkers(ctrl, { markers: visible, available: true })
    if (applied) {
      this.loadedBounds = bounds
    }
    logi('[perf] renderMarkers: fetch=' + (tFetch - t0) + 'ms filter=' + (tFilter - tFetch)
      + 'ms total=' + (Date.now() - t0) + 'ms visible=' + visible.length + '/' + result.markers.length
      + (thinnedCount > 0 ? ' thinned=' + thinnedCount : ''))
    this.emitMarkerCount()
  }

  private applyEmpty(): void {
    const overlay: map.ClusterOverlay | null = this.clusterOverlay
    if (overlay !== null) {
      this.clusterOverlay = null
      overlay.remove().catch((err: BusinessError) => {
        logw('cluster overlay remove failed: ' + sv(err.code))
      })
    }
    this.clusterItemCount = 0
    this.loadedBounds = null
    this.appliedMarkers.forEach((marker: map.Marker) => {
      try {
        marker.remove()
      } catch (err) {
        logw('marker.remove failed: ' + sv(err))
      }
    })
    this.appliedMarkers.clear()
    this.sdkIdToDataId.clear()
    this.dataById.clear()
  }

  private emitMarkerCount(): void {
    this.onMarkerCountChange(this.markerCount())
  }

  /**
   * 把数据源返回的点位同步到地图上。
   *
   * 坐标处理：数据可能带 WGS84 或 GCJ02 坐标系标注——
   * WGS84 点位先经 rectifyCoordinate 批量对齐到底图（一次网络调用，
   * 避免逐点请求），对齐失败的点如实跳过，绝不把未对齐的坐标画上去。
   *
   * 渲染方式（拆分显示）：数据源点位全部交给 ClusterOverlay 独立成点——
   * 每个点位显示与普通标记同款的分类色圆点，不画数量气泡；
   * 只有近完全重叠的点位合并成"双层圆点"提示。
   * 点击单点回调 onMarkerClick；点击重叠提示，边界可分则缩放展开，
   * 完全重叠则打开首个点位的信息卡。
   * 用户添加的点位（加标记/短信解析）仍走普通 Marker，在同步后补画。
   * 并发防护：clusterSyncSeq 保证只有最新一次同步的结果会留在地图上。
   * 返回本次同步是否真正落地（被更新的同步淘汰、overlay 创建失败返回 false，
   * 调用方据此决定是否回填视口加载范围）。
   */
  private async syncMarkers(ctrl: map.MapComponentController, result: MarkerFetchResult): Promise<boolean> {
    const t0: number = Date.now()
    this.applyEmpty()
    const runSeq: number = ++this.clusterSyncSeq
    this.clusterIconCallCount = 0
    this.clusterIconCallFirstTs = 0

    // 批量对齐 WGS84 点位
    const wgsItems: MapMarkerData[] = []
    for (let i = 0; i < result.markers.length; i++) {
      if (result.markers[i].position.coord === CoordSystem.WGS84) {
        wgsItems.push(result.markers[i])
      }
    }
    const alignedById: Map<string, mapCommon.LatLng> = new Map<string, mapCommon.LatLng>()
    if (wgsItems.length > 0 && this.context !== undefined) {
      try {
        const ask: Array<mapCommon.CoordinateLatLng> = wgsItems.map((item: MapMarkerData): mapCommon.CoordinateLatLng => {
          return {
            coordinateType: mapCommon.CoordinateType.WGS84,
            location: { latitude: item.position.latitude, longitude: item.position.longitude }
          }
        })
        const out: Array<mapCommon.CoordinateLatLng> = await map.rectifyCoordinate(this.context, ask)
        if (out !== undefined) {
          // 接口按请求顺序返回；数量不一致时放弃批量结果，逐点走 toMapCoord 兜底
          if (out.length === wgsItems.length) {
            for (let i = 0; i < wgsItems.length; i++) {
              if (out[i].location !== undefined) {
                alignedById.set(wgsItems[i].id, out[i].location)
              }
            }
            logi('batch rectify ok: ' + wgsItems.length + ' points')
          } else {
            logw('batch rectify size mismatch: ' + wgsItems.length + ' -> ' + out.length)
          }
        }
      } catch (err) {
        logw('batch rectify failed: ' + sv(err))
      }
    }

    // 构建聚合条目：WGS84 用批量对齐结果（缺失时逐点兜底），GCJ02 原样直接用
    const tRectify: number = Date.now()
    const items: Array<mapCommon.ClusterItem> = new Array<mapCommon.ClusterItem>()
    let alignFailed: number = 0
    for (let i = 0; i < result.markers.length; i++) {
      const item: MapMarkerData = result.markers[i]
      let position: mapCommon.LatLng | null = null
      if (item.position.coord === CoordSystem.WGS84) {
        const aligned: mapCommon.LatLng | undefined = alignedById.get(item.id)
        position = aligned !== undefined
          ? { latitude: aligned.latitude, longitude: aligned.longitude }
          : await this.toMapCoord(item.position)
        if (position === null) {
          alignFailed += 1
          continue
        }
      } else {
        position = { latitude: item.position.latitude, longitude: item.position.longitude }
      }
      items.push(new DataClusterItem(position, item))
    }
    const tBuild: number = Date.now()
    if (alignFailed > 0) {
      loge('syncMarkers: ' + alignFailed + ' points skipped, 坐标无法对齐到底图')
    }

    if (items.length > 0) {
      try {
        const tOverlayStart: number = Date.now()
        const overlay: map.ClusterOverlay = await ctrl.addClusterOverlay({
          clusterItems: items,
          distance: CLUSTER_DISTANCE_VP,
          getCustomIcon: (clusterItems: Array<mapCommon.ClusterItem>): Promise<image.PixelMap> => {
            return this.clusterIconFor(clusterItems)
          }
        })
        logi('[perf] addClusterOverlay await=' + (Date.now() - tOverlayStart) + 'ms items=' + items.length)
        if (runSeq !== this.clusterSyncSeq) {
          // 等待期间已有更新的一次同步接管（筛选/刷新），本次结果作废
          overlay.remove().catch((err: BusinessError) => {
            logw('stale cluster overlay remove failed: ' + sv(err.code))
          })
          return false
        }
        this.clusterOverlay = overlay
        this.clusterItemCount = items.length
        this.bindClusterEvents(overlay)
      } catch (err) {
        const e = err as BusinessError
        loge('addClusterOverlay failed: ' + sv(e.code) + ' ' + sv(e.message))
        await this.syncUserMarkers(ctrl)
        return false
      }
    } else {
      // 视口内没有数据点也是一次有效加载：回填范围，平移出去才会重新取点
      this.clusterItemCount = 0
    }
    logi('syncMarkers done: want=' + result.markers.length + ' clustered=' + this.clusterItemCount
      + ' user=' + this.appliedMarkers.size)
    logi('[perf] syncMarkers: rectify=' + (tRectify - t0) + 'ms buildItems=' + (tBuild - tRectify)
      + 'ms total=' + (Date.now() - t0) + 'ms')

    // 同步只处理数据源点位；用户添加的点位（加标记/短信解析）在这之后补画
    await this.syncUserMarkers(ctrl)
    return true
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
   *     尺寸固定 20vp，开销可忽略。
   * 返回 undefined 时调用方退回默认图钉样式，不影响点位上图。
   */
  private getMarkerIcon(color: string, glyph: IconGlyph): image.PixelMap | undefined {
    const glyphKey: string = glyph === IconGlyph.CAMERA
      ? 'cam' : (glyph === IconGlyph.PIN ? 'pin' : 'dot')
    const cacheKey: string = color + '#' + glyphKey
    const cached: image.PixelMap | undefined = this.dotIconCache.get(cacheKey)
    if (cached !== undefined) {
      return cached
    }
    try {
      // 物理像素尺寸：vp × 屏幕密度，保证在不同密度设备上视觉大小一致
      const density: number = this.displayDensity > 0 ? this.displayDensity : DEFAULT_DENSITY
      const sizePx: number = Math.min(MAX_ICON_PX, Math.max(MIN_ICON_PX, Math.round(MARKER_DOT_SIZE * density)))
      const buf: ArrayBuffer = buildIconPixels(sizePx, parseHexColor(color), glyph)
      // 【关键】srcPixelFormat 必须显式声明为 RGBA_8888：
      // SDK 的默认值是 BGRA_8888，不声明会把像素缓冲的红蓝通道互换，
      // 表现为 A类红点变蓝、D类蓝点变橙（模拟器/真机均已实测复现）。
      const pm: image.PixelMap = image.createPixelMapFromPixelsSync(buf, {
        size: { width: sizePx, height: sizePx },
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
  // 聚合图层交互
  // ==============================

  /**
   * 绑定聚合图层事件：
   *   - click（单个点位的点击）：回调 onMarkerClick 打开信息卡，与普通标记一致；
   *   - clusterClick（重叠点位提示的点击）：边界可分则缩放展开，
   *     完全重叠（缩放拆不开）则打开首个点位的信息卡。
   */
  private bindClusterEvents(overlay: map.ClusterOverlay): void {
    overlay.on('click', (items: Array<mapCommon.ClusterItem>) => {
      if (items.length === 1) {
        const only: mapCommon.ClusterItem = items[0]
        if (only instanceof DataClusterItem) {
          this.onMarkerClick(only.data)
        }
      }
    })
    overlay.on('clusterClick', (items: Array<mapCommon.ClusterItem>) => {
      this.zoomToClusterItems(items)
    })
  }

  /**
   * 展开重叠点位：计算外接矩形并移动相机。
   * 全部点位近完全重叠（外接矩形退化、缩放拆不开）时，
   * 直接打开首个点位的信息卡，不做无效缩放。
   */
  private zoomToClusterItems(items: Array<mapCommon.ClusterItem>): void {
    if (items.length === 0) {
      return
    }
    let minLat: number = 90
    let maxLat: number = -90
    let minLng: number = 180
    let maxLng: number = -180
    for (let i = 0; i < items.length; i++) {
      const p: mapCommon.LatLng = items[i].position
      if (p.latitude < minLat) {
        minLat = p.latitude
      }
      if (p.latitude > maxLat) {
        maxLat = p.latitude
      }
      if (p.longitude < minLng) {
        minLng = p.longitude
      }
      if (p.longitude > maxLng) {
        maxLng = p.longitude
      }
    }
    if (maxLat === minLat && maxLng === minLng) {
      // 全部点位坐标相同：缩放永远拆不开，打开首个点位的信息卡
      const first: mapCommon.ClusterItem = items[0]
      if (first instanceof DataClusterItem) {
        this.onMarkerClick(first.data)
      }
      return
    }
    const ctrl = this.ctrl
    if (ctrl === undefined) {
      return
    }
    try {
      const bounds: mapCommon.LatLngBounds = {
        northeast: { latitude: maxLat, longitude: maxLng },
        southwest: { latitude: minLat, longitude: minLng }
      }
      ctrl.animateCamera(map.newLatLngBounds(bounds, CLUSTER_BOUNDS_PADDING_VP), 300)
    } catch (err) {
      logw('zoomToClusterItems failed: ' + sv(err))
    }
  }

  /**
   * 聚合图层的 getCustomIcon 回调（拆分显示策略）：
   *   - 单个点位（绝大多数）：与普通标记同款的分类色圆点（复用 getMarkerIcon 缓存）；
   *   - 多个近完全重叠的点位：不画数量气泡（小尺寸下数字不可读，实测效果差），
   *     用"后圆中性灰 + 前圆首点分类色"的双层圆点提示重叠。
   * 图标构建失败时 reject，由 SDK 回退默认样式，不让单个图标失败拖垮整层。
   */
  private clusterIconFor(clusterItems: Array<mapCommon.ClusterItem>): Promise<image.PixelMap> {
    this.clusterIconCallCount += 1
    if (this.clusterIconCallFirstTs === 0) {
      this.clusterIconCallFirstTs = Date.now()
    } else if (this.clusterIconCallCount % 1000 === 0) {
      logi('[perf] clusterIconFor calls=' + this.clusterIconCallCount
        + ' elapsed=' + (Date.now() - this.clusterIconCallFirstTs) + 'ms')
    }
    if (clusterItems.length === 1) {
      const only: mapCommon.ClusterItem = clusterItems[0]
      if (only instanceof DataClusterItem) {
        const icon: image.PixelMap | undefined =
          this.getMarkerIcon(markerIconColor(only.data), markerIconGlyph(only.data))
        if (icon !== undefined) {
          return Promise.resolve(icon)
        }
      }
    }
    let frontColor: string = COLOR_ACCENT_LIGHT
    const first: mapCommon.ClusterItem = clusterItems[0]
    if (first instanceof DataClusterItem) {
      frontColor = markerIconColor(first.data)
    }
    const stack: image.PixelMap | undefined = this.getStackIcon(frontColor)
    if (stack !== undefined) {
      return Promise.resolve(stack)
    }
    return Promise.reject(new Error('cluster icon build failed'))
  }

  /**
   * 生成（并缓存）"双层圆点"重叠提示图标：
   * 前圆用首个点位的分类色，后圆用中性蓝灰；缓存挂在 dotIconCache（随 releaseDotIcons 释放）。
   */
  private getStackIcon(frontColor: string): image.PixelMap | undefined {
    const cacheKey: string = 'stack#' + frontColor
    const cached: image.PixelMap | undefined = this.dotIconCache.get(cacheKey)
    if (cached !== undefined) {
      return cached
    }
    try {
      const density: number = this.displayDensity > 0 ? this.displayDensity : DEFAULT_DENSITY
      const sizePx: number = Math.min(MAX_ICON_PX, Math.max(MIN_ICON_PX, Math.round(MARKER_DOT_SIZE * density)))
      const buf: ArrayBuffer =
        buildStackIconPixels(sizePx, parseHexColor(STACK_BACK_COLOR), parseHexColor(frontColor))
      // srcPixelFormat 必须显式声明 RGBA_8888（SDK 默认 BGRA_8888 会红蓝互换，见 getMarkerIcon 注释）
      const pm: image.PixelMap = image.createPixelMapFromPixelsSync(buf, {
        size: { width: sizePx, height: sizePx },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        alphaType: image.AlphaType.PREMUL,
        editable: false
      })
      this.dotIconCache.set(cacheKey, pm)
      return pm
    } catch (err) {
      logw('create stack icon failed: ' + sv(err))
      return undefined
    }
  }

  // ==============================
  // 标记动态管理（添加 / 清除 / 刷新）
  // ==============================

  /**
   * 对齐坐标并把一个点位画上地图（登记三张映射表）。
   * 不含用户点位登记与计数回调，供动态添加与同步补画共用。
   */
  private async placeMarkerData(ctrl: map.MapComponentController, data: MapMarkerData): Promise<boolean> {
    let position: mapCommon.LatLng | null = null
    if (data.position.coord === CoordSystem.WGS84) {
      position = await this.toMapCoord(data.position)
    } else {
      position = { latitude: data.position.latitude, longitude: data.position.longitude }
    }
    if (position === null) {
      loge('placeMarkerData ' + data.id + ': 坐标无法对齐到底图')
      return false
    }
    try {
      const marker: map.Marker = await ctrl.addMarker({
        position: position,
        title: data.title,
        snippet: data.subtitle,
        clickable: true,
        anchorU: 0.5,
        anchorV: 0.5,
        icon: this.getMarkerIcon(markerIconColor(data), markerIconGlyph(data)),
        priority: MARKER_PRIORITY,
        forceVisible: true
      })
      this.appliedMarkers.set(data.id, marker)
      this.sdkIdToDataId.set(marker.getId(), data.id)
      this.dataById.set(data.id, data)
      return true
    } catch (err) {
      const e = err as BusinessError
      loge('addMarker ' + data.id + ' failed: ' + sv(e.code) + ' ' + sv(e.message))
      return false
    }
  }

  /**
   * 动态添加一个标记点（"加标记"、违法短信解析结果等用户主动操作）。
   * id 已存在时先移除旧标记再画新的（等效更新）。
   * 点位渲染被关闭时拒绝添加（正常路径下恒为开启）。
   * 用户点位会被引擎记住：刷新/筛选后自动补画，不凭空消失。
   */
  async addMarkerData(data: MapMarkerData): Promise<boolean> {
    const ctrl = this.ctrl
    if (ctrl === undefined || this.ready !== MapReadyState.READY) {
      return false
    }
    if (!this.markersEnabled) {
      logw('addMarkerData rejected: marker layer off')
      return false
    }
    const old = this.appliedMarkers.get(data.id)
    if (old !== undefined) {
      try {
        old.remove()
      } catch (err) {
        logw('remove old marker failed: ' + sv(err))
      }
      this.appliedMarkers.delete(data.id)
      this.dataById.delete(data.id)
    }

    if (!(await this.placeMarkerData(ctrl, data))) {
      return false
    }
    this.userMarkers.set(data.id, data)
    this.emitMarkerCount()
    logi('marker added: ' + data.id)
    return true
  }

  /**
   * 删除一个用户添加的标记点（管理员操作）：从地图移除并清除引擎记录，
   * 刷新/筛选后不再补画。只对用户点位（加标记/短信解析）有效；
   * 数据源点位由数据源同步统一管理，不在此删除。
   */
  removeMarkerData(id: string): boolean {
    const marker: map.Marker | undefined = this.appliedMarkers.get(id)
    if (marker === undefined) {
      return false
    }
    let sdkId: string = ''
    try {
      sdkId = marker.getId()
    } catch (err) {
      logw('get marker id failed: ' + sv(err))
    }
    try {
      marker.remove()
    } catch (err) {
      logw('remove marker failed: ' + sv(err))
    }
    this.appliedMarkers.delete(id)
    if (sdkId !== '') {
      this.sdkIdToDataId.delete(sdkId)
    }
    this.userMarkers.delete(id)
    this.dataById.delete(id)
    this.emitMarkerCount()
    logi('marker removed: ' + id)
    return true
  }

  /**
   * 同步后补画用户添加的点位。
   * 刷新、类别筛选会重建数据源点位（applyEmpty 清空全部），
   * 用户的"加标记"/短信解析点位在这之后按记录补回。
   */
  private async syncUserMarkers(ctrl: map.MapComponentController): Promise<void> {
    if (this.userMarkers.size === 0) {
      return
    }
    const pending: MapMarkerData[] = []
    this.userMarkers.forEach((data: MapMarkerData) => {
      if (!this.appliedMarkers.has(data.id)) {
        pending.push(data)
      }
    })
    if (pending.length === 0) {
      return
    }
    logi('re-add user markers: ' + pending.length)
    for (let i = 0; i < pending.length; i++) {
      await this.placeMarkerData(ctrl, pending[i])
    }
  }

  /** 清除全部标记（数据源点位与用户添加的点位一并清除），同时清掉搜索高亮 */
  clearMarkers(): void {
    this.applyEmpty()
    this.userMarkers.clear()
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
      ctx.fillStyle = COLOR_ACCENT_LIGHT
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
