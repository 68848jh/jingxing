/**
 * 京行 - 地图数据分层接口
 *
 * 【为什么要有这一层】
 * 地图渲染层只认识"要在地图上画哪些点"，不认识"点从哪来"。
 * 摄像头点位、收藏点、未来可能的道路/POI 数据，来源各不相同
 * （本地 cameras.json、远端接口、离线包……），字段结构与核实状态都不一样。
 * 渲染层如果直接 import 具体 Service，换数据源就要动渲染代码，
 * 这正是要避免的耦合。
 *
 * 【分层关系】
 *   数据源实现（CameraJsonService / FavoriteService / 未来的其他 Service ...）
 *          ↓ 实现
 *   MapMarkerProvider（本文件定义的接口）
 *          ↓ 被消费
 *   MapEngine（只依赖接口，不认识任何具体数据源）
 *
 * 【摄像头点位分类模型（标签式，不支持单 type）】
 * 顺义区等区域的点位存在多种执法属性（同时涉及高峰期限行与六环外进京证），
 * 单一 type 无法表达，因此采用标签式结构：
 *   - enforcementTypes：执法属性标签数组，可同时存在多个；
 *   - pointStatus：点位执法状态（正常 / 已停拍 / 个例待确认）；
 *   - cameraClassOf()：由标签 + 状态推导视觉分类 A/B/C/D（决定图标主色）；
 *   - verifyStatus：独立的可信度标识（已核实 / 待核实），与分类互不影响；
 *   - D类（六环外进京证区域提示）与摄像头点位存在本质区别：
 *     它是区域通行要求，不代表该位置一定存在实际摄像头执法，
 *     因此使用独立的 REGION_HINT 点位类型与 PermitArea 数据结构分开管理，
 *     不与执法点位共用同一套标签。
 *
 * 【当前状态】
 * 已接入内置公开监控点位数据集（PUBLIC_CAMERA_MARKERS），
 * 由 CameraMarkerProvider 提供给地图渲染。
 * 道路数据、实时事件等后续数据源仍待接入，接入时实现 MapMarkerProvider 即可。
 */

import { VerifyStatus } from './RoadModel'

/**
 * 坐标系。
 *
 * 这个字段必须显式声明，不能省。国内地图数据常见三套坐标系：
 *   - WGS84：GPS 原始坐标，系统定位接口给的就是这个
 *   - GCJ02：国测局加密坐标，国内地图展示用的是这个
 *   - BD09 ：百度坐标系
 * 三者之间差值可达数百米。如果数据源和底图坐标系不一致又不做转换，
 * 点位就会偏移到马路外面。所以每个点都必须自带坐标系标注。
 */
export enum CoordSystem {
  /** GPS 原始坐标 */
  WGS84 = 'wgs84',
  /** 国测局加密坐标（国内底图常用） */
  GCJ02 = 'gcj02'
}

/** 带坐标系标注的经纬度 */
export interface GeoPoint {
  latitude: number
  longitude: number
  coord: CoordSystem
}

/** 点位类别，用于选择图标与配色 */
export enum MarkerKind {
  /** 交通监控（圆形底色 + 白色摄像头图形） */
  CAMERA = 'camera',
  /** 道路事件（事故、管制） */
  ROAD_EVENT = 'road_event',
  /** 用户手动添加的自定义点位 */
  CUSTOM = 'custom',
  /**
   * 六环外进京证区域提示（D类，蓝色 + 白色定位图形）。
   * 它是"区域通行要求"，不代表该位置一定存在实际摄像头执法，
   * 因此与摄像头点位（CAMERA）分开管理，不用摄像头图形。
   */
  REGION_HINT = 'region_hint'
}

/** 点位类别的展示名 */
export function markerKindLabel(kind: MarkerKind): string {
  switch (kind) {
    case MarkerKind.CAMERA:
      return '交通监控'
    case MarkerKind.ROAD_EVENT:
      return '道路事件'
    case MarkerKind.CUSTOM:
      return '自定义点位'
    case MarkerKind.REGION_HINT:
      return '区域通行提示'
    default:
      return '点位'
  }
}

/**
 * 监控点位的执法属性标签（仅 kind=CAMERA 的点位有意义）。
 *
 * 一个点位可同时具备多个标签：例如顺义区部分点位同时涉及
 * 早晚高峰期限行（PEAK_HOURS）与六环外进京证（OUTER_PERMIT）；
 * A 类点位可同时带 INNER_PERMIT 与 PEAK_HOURS。
 * 标签是"要查的事实"，由数据源逐点标注，不满足任何标签的点位
 * 仍可通过"全部展示"查看。
 */
export enum EnforcementType {
  /** 六环内进京证执法（拍摄未办理六环内进京证的车辆） */
  INNER_PERMIT = 'inner_permit',
  /** 六环外进京证（区域通行要求，办理六环外进京证即可；作为区域提示处理，不代表正在拍摄） */
  OUTER_PERMIT = 'outer_permit',
  /** 早晚高峰期限行执法 */
  PEAK_HOURS = 'peak_hours'
}

/** 执法属性标签的展示名 */
export function enforcementTypeLabel(type: EnforcementType): string {
  switch (type) {
    case EnforcementType.INNER_PERMIT:
      return '六环内进京证'
    case EnforcementType.OUTER_PERMIT:
      return '六环外进京证'
    case EnforcementType.PEAK_HOURS:
      return '高峰期限行'
    default:
      return '未知执法属性'
  }
}

/**
 * 用户当前的进京证持证状态。
 *
 * 【为什么需要它】政策上：
 *   - 未办理：进六环内、六环外都会被拍 → 全量点位都要规避；
 *   - 六环外证：只允许在六环外行驶，进六环内仍会被拍 → 六环内的执法点位仍要规避；
 *   - 六环内证：六环内、六环外都合法 → 只剩"高峰期限行"这类与证无关的执法会拍。
 * 证类型决定"哪些执法类型还会抓拍本车"，进而决定参与规避计算的点位池范围。
 *
 * 【INNER 本期不开放】办了六环内证的用户大概率不会用这个应用（六环内已合法，
 * 没什么可规避的），所以 UI 上把该档位置灰不可点，但枚举值保留——
 * 逻辑层已经按它算好，将来要开放只需去掉置灰。
 */
export enum PermitStatus {
  /** 未办理（默认）：所有执法类型都会拍，全量点位参与计算 */
  NONE = 'none',
  /** 已办六环内进京证：仅"高峰期限行"仍会拍（本期 UI 未开放） */
  INNER = 'inner',
  /** 已办六环外进京证：六环内执法点位仍会拍 */
  OUTER = 'outer'
}

/**
 * 点位执法状态（仅 kind=CAMERA 的点位有意义）。
 *
 * 与执法属性标签正交：停拍/个例点位可以仍保留标签（保留查询能力），
 * 但不再作为重点执法点展示（灰色图标）。
 */
export enum CameraPointStatus {
  /** 正常确认（持续执法中） */
  ACTIVE = 'active',
  /** 已停拍（目前不再拍摄） */
  INACTIVE = 'inactive',
  /** 个例或待确认（只有个别案例，尚不能确认持续执法） */
  UNCERTAIN = 'uncertain'
}

/** 点位执法状态的展示名 */
export function cameraPointStatusLabel(status: CameraPointStatus): string {
  switch (status) {
    case CameraPointStatus.ACTIVE:
      return '正常执法'
    case CameraPointStatus.INACTIVE:
      return '已停拍'
    case CameraPointStatus.UNCERTAIN:
      return '个例待确认'
    default:
      return '状态未知'
  }
}

/**
 * 摄像头是否确认有效（严格 ACTIVE）。
 * UNCERTAIN（待确认）与 INACTIVE（停拍）都不算"确认有效"。
 * 用于 UI 执法筛选等需要"确认状态"的场景。
 */
export function isCameraActive(status: CameraPointStatus | undefined): boolean {
  return status === CameraPointStatus.ACTIVE
}

/**
 * 摄像头是否参与路线避让。
 * 保守策略（2026-11-09 定）：只有确认停用（INACTIVE）才不参与；
 * ACTIVE、UNCERTAIN、未知（undefined）都参与，宁可多绕不漏。
 * 算法侧（空间索引 / 评估 / 搜索 / 最终复检）统一用它，避免各模块自行判断。
 */
export function shouldAvoidCamera(status: CameraPointStatus | undefined): boolean {
  return status !== CameraPointStatus.INACTIVE
}

/**
 * 摄像头状态的 UI 展示分类：'active' / 'inactive' / 'uncertain' / 'unknown'。
 * 三个维度分开：确认有效、确认停用、待确认，UI 据此区分展示，
 * 不把 UNCERTAIN 等同 ACTIVE，也不与 INACTIVE 混同；状态缺失（undefined）单独归 unknown。
 */
export function getCameraDisplayCategory(status: CameraPointStatus | undefined): string {
  if (status === CameraPointStatus.ACTIVE) {
    return 'active'
  }
  if (status === CameraPointStatus.INACTIVE) {
    return 'inactive'
  }
  if (status === CameraPointStatus.UNCERTAIN) {
    return 'uncertain'
  }
  return 'unknown'
}

/**
 * 点位视觉分类（A/B/C/D），决定地图图标主色。
 *
 *   - A类 红色：六环内进京证执法点。可能同时拍摄早晚高峰期限行——
 *     主图标仍用红色，多个执法标签在详情卡片展示，不做红橙混色
 *     （避免地图图标难以识别）；
 *   - B类 橙色：高峰期限行执法点，不涉及六环内进京证。
 *     顺义区部分点位可能同时涉及六环外进京证（多标签）；
 *   - C类 灰色：停拍或个例点位。默认不作为重点执法点展示，但保留查询能力；
 *   - D类 蓝色：六环外进京证提示点。区域通行要求——该区域办理
 *     六环外进京证即可，不代表该位置一定存在实际摄像头执法，
 *     因此以独立的 REGION_HINT 点位类型（PermitArea 语义）与执法点位分开管理。
 */
export enum CameraClass {
  /** A类：六环内进京证执法点（红） */
  A_INNER_PERMIT = 'a_inner_permit',
  /** B类：高峰期限行执法点（橙） */
  B_PEAK_HOURS = 'b_peak_hours',
  /** C类：停拍或个例点位（灰） */
  C_STOPPED_OR_CASE = 'c_stopped_or_case',
  /** D类：六环外进京证区域点位（蓝，区域通行提示） */
  D_OUTER_PERMIT_REGION = 'd_outer_permit_region',
  /** 非监控点位或无分类信息，沿用核实状态配色 */
  NONE = 'none'
}

/** 点位是否带有某个执法属性标签 */
export function hasEnforcement(data: MapMarkerData, type: EnforcementType): boolean {
  const types: EnforcementType[] | undefined = data.enforcementTypes
  if (types === undefined) {
    return false
  }
  return types.indexOf(type) >= 0
}

/**
 * 推导点位的视觉分类（A/B/C/D），决定图标主色。
 *
 * 优先级：C（停拍/个例）> A（六环内进京证）> B（高峰期限行）> D（六环外区域提示）。
 *   - 停拍/个例优先归 C：不能因为历史上出现过案例就一直标记为正常执法；
 *   - A 同时拍进京证与高峰期仍是 A（红色主图标 + 卡片多标签）；
 *   - 顺义类"高峰期 + 六环外进京证"点位归 B（橙色主图标 + 卡片多标签）；
 *   - 区域提示点位（REGION_HINT）归 D（蓝色定位图形）；
 *   - 摄像头点位只带 OUTER_PERMIT 标签时同样归 D（蓝色摄像头图形）；
 *   - 无任何执法标签且状态正常的监控点：无法归入 A/B/D，按个例待确认（C）处理。
 */
export function cameraClassOf(data: MapMarkerData): CameraClass {
  if (data.kind === MarkerKind.REGION_HINT) {
    return CameraClass.D_OUTER_PERMIT_REGION
  }
  if (data.kind !== MarkerKind.CAMERA) {
    return CameraClass.NONE
  }
  const category: string = getCameraDisplayCategory(data.pointStatus)
  if (category === 'inactive' || category === 'uncertain') {
    return CameraClass.C_STOPPED_OR_CASE
  }
  if (hasEnforcement(data, EnforcementType.INNER_PERMIT)) {
    return CameraClass.A_INNER_PERMIT
  }
  if (hasEnforcement(data, EnforcementType.PEAK_HOURS)) {
    return CameraClass.B_PEAK_HOURS
  }
  if (hasEnforcement(data, EnforcementType.OUTER_PERMIT)) {
    return CameraClass.D_OUTER_PERMIT_REGION
  }
  return CameraClass.C_STOPPED_OR_CASE
}

/**
 * 点位是否为"区域通行提示"（D类语义）：
 * 蓝色定位图形点位用于提示区域通行要求（该区域办理六环外进京证即可），
 * 不代表该位置一定存在实际摄像头执法，
 * 界面上不得把它当作执法点位表述，筛选时也不计入执法点位集合。
 */
export function isRegionHint(data: MapMarkerData): boolean {
  return data.kind === MarkerKind.REGION_HINT
}

/** 区域通行证的类型 */
export enum PermitType {
  /** 六环外进京证 */
  OUTER_PERMIT = 'outer_permit'
}

/**
 * 六环外进京证区域提示（D类）的独立数据结构。
 *
 * D类与摄像头点位存在本质区别：它是区域通行要求，不一定是实际摄像头点位，
 * 因此数据层面与摄像头点位（MapMarkerData + 执法标签 + 点位状态）分开管理，
 * 避免把一个区域提示错误地当成真实摄像头。
 *   - 当前版本：区域提示以 REGION_HINT 点位（蓝色定位图形）形式上图；
 *   - 后续版本：boundary（[经度, 纬度] 序列）边界数据接入后，
 *     可升级为在地图上绘制区域面，届时本接口作为区域面数据源。
 */
export interface PermitArea {
  id: string
  name: string
  /** 区域边界（[经度, 纬度] 序列），数据待接入 */
  boundary: number[][]
  /** 通行证类型 */
  permitType: PermitType
}

/** 摄像头类别筛选：决定地图上只展示哪一类监控点位 */
export enum CameraFilterKind {
  /** 全部展示（A、B、C、D 全部） */
  ALL = 'all',
  /** 仅进京证（涉及六环内或六环外进京证的点位） */
  ENTRY_PERMIT = 'entry_permit',
  /** 仅高峰期（涉及早晚高峰期限行的点位） */
  PEAK_HOUR = 'peak_hour',
  /** 仅六环内（明确涉及六环内进京证执法的点位） */
  WITHIN_SIX_RING = 'within_six_ring'
}

/** 筛选类别的可选顺序（界面按此渲染筛选条） */
export const CAMERA_FILTERS: CameraFilterKind[] = [
  CameraFilterKind.ALL,
  CameraFilterKind.ENTRY_PERMIT,
  CameraFilterKind.PEAK_HOUR,
  CameraFilterKind.WITHIN_SIX_RING
]

/** 筛选类别的展示名 */
export function cameraFilterLabel(filter: CameraFilterKind): string {
  switch (filter) {
    case CameraFilterKind.ALL:
      return '全部展示'
    case CameraFilterKind.ENTRY_PERMIT:
      return '仅进京证'
    case CameraFilterKind.PEAK_HOUR:
      return '仅高峰期'
    case CameraFilterKind.WITHIN_SIX_RING:
      return '仅六环内'
    default:
      return '全部展示'
  }
}

/**
 * 判断点位是否属于所选摄像头类别。
 *
 * 规则（如实、不猜测）：
 *   - "全部展示"：A、B、C、D 全部展示；
 *   - "仅进京证"：涉及六环内或六环外进京证执法的点位；
 *     它是进京证执法点位的集合，不包含单纯的区域通行提示，
 *     除非该提示对应真实的六环外进京证执法点位；
 *   - "仅高峰期"：有早晚高峰期限行执法属性的点位，
 *     包含同时涉及六环内进京证和高峰期的点位；
 *   - "仅六环内"：明确拍摄未办理六环内进京证的点位，
 *     排除仅拍高峰期的点位、仅涉及六环外进京证的点位和区域提示；
 *   - 停拍或个例点位（C类）默认不参与执法筛选，
 *     除非数据源重新核实其执法属性并将状态更新为正常执法；
 *   - 区域提示（D类）不是执法点位，不参与执法筛选；
 *   - 自定义点位（用户手动添加）不受摄像头类别筛选影响——
 *     那是用户自己的标注，不是摄像头类别数据。
 */
export function matchesCameraFilter(data: MapMarkerData, filter: CameraFilterKind): boolean {
  if (filter === CameraFilterKind.ALL) {
    return true
  }
  if (data.kind === MarkerKind.CUSTOM) {
    return true
  }
  if (data.kind === MarkerKind.REGION_HINT) {
    return false
  }
  if (!isCameraActive(data.pointStatus)) {
    return false
  }
  switch (filter) {
    case CameraFilterKind.ENTRY_PERMIT:
      return hasEnforcement(data, EnforcementType.INNER_PERMIT)
        || hasEnforcement(data, EnforcementType.OUTER_PERMIT)
    case CameraFilterKind.PEAK_HOUR:
      return hasEnforcement(data, EnforcementType.PEAK_HOURS)
    case CameraFilterKind.WITHIN_SIX_RING:
      return hasEnforcement(data, EnforcementType.INNER_PERMIT)
    default:
      return false
  }
}

/**
 * 「最近新增」的判定窗口（天）。
 *
 * 【为什么是 1 天】抓取脚本按天跑（每天一次），一天一批。
 * 窗口取 1 天就是"今天抓到的才是新增"，语义最直接：
 * 昨天以前抓到的点位对用户来说已经不是新东西了，一直挂着标识反而失信。
 *
 * 边界按自然日算（见 isRecentlyAdded），不是滚动 24 小时——
 * 用户凌晨和深夜看到的标识应当一致，不能用"距现在不足 24h"这种漂移判定。
 */
const RECENT_ADDED_DAYS: number = 1

/** 把毫秒时间戳截到当天 0 点，用于按自然日比较 */
function startOfDay(ts: number): number {
  const d: Date = new Date(ts)
  d.setHours(0, 0, 0, 0)
  return d.getTime()
}

/**
 * 判断点位是否是「最近新增」，用于信息卡的视觉标识。
 *
 * 依据是 firstSeenAt（抓取脚本第一次见到该坐标的时间），不是 updatedAt：
 * 老点位被源站重新编辑也会让 updatedAt 变新，那样会把"改过"误标成"新增"。
 *
 * 按自然日比较：firstSeenAt 落在"今天"或"最近 N 天"就标。
 * 用自然日而不是滚动毫秒差，是为了让同一天的判定结果稳定——否则
 * 昨天 23:50 抓的点位，今天 00:10 还算"24 小时内"，10 分钟后就突然不算了。
 *
 * @param firstSeenAt 首次抓取时间（毫秒）；0 表示无此信息（老数据），不标
 * @param now 当前时间（毫秒），显式传入便于测试
 */
export function isRecentlyAdded(firstSeenAt: number | undefined, now: number): boolean {
  if (firstSeenAt === undefined || firstSeenAt <= 0) {
    return false
  }
  // 未来时间说明数据有问题，不当作新增（也不编造，直接不显示）
  if (firstSeenAt > now) {
    return false
  }
  const dayMs: number = 24 * 60 * 60 * 1000
  const diffDays: number = Math.round((startOfDay(now) - startOfDay(firstSeenAt)) / dayMs)
  return diffDays < RECENT_ADDED_DAYS
}

/**
 * 待渲染的一个标记点。
 *
 * 注意这里刻意不包含"数据从哪个接口来"这类信息——
 * 渲染层不需要知道，只需要知道该画在哪、画成什么样、点了显示什么。
 */
/**
 * 坐标 → 点位稳定键。
 *
 * 【格式必须与后台一字不差】服务端 tools/admin_server.py 的 stable_key() 是
 * `'%.6f,%.6f' % (lng, lat)`：经度在前、6 位小数。这里少一位或多一位，
 * 实景图和评论就查不到，而且表现为"服务端明明有数据，App 就是没有"。
 */
export function pointKeyOf(lat: number, lng: number): string {
  return lng.toFixed(6) + ',' + lat.toFixed(6)
}

export interface MapMarkerData {
  /** 全局唯一 id，用于收藏、去重、增量更新 */
  id: string
  /**
   * 点位稳定键：坐标 6 位小数，形如「116.397128,39.916527」（经度在前）。
   *
   * 【为什么不能用 id】id 是抓取脚本每次重抓重新编号的（json-cam-4747 这种），
   * 数据一更新就全变。实景图缓存、用户评论、后台订正三处必须落在同一个键上，
   * 否则「传了新图但 App 查不到」「订正对不上点位」这类问题无解。
   *
   * 只有摄像头点位有；底图 POI、长按选点这些没有稳定身份，保持 undefined。
   */
  pointKey?: string
  /** 显示名称 */
  title: string
  /** 副标题，通常是所属道路或区域 */
  subtitle: string
  /** 位置（自带坐标系） */
  position: GeoPoint
  /** 点位类别 */
  kind: MarkerKind
  /** 信息核实状态（独立的可信度标识），决定详情卡核实徽标 */
  verifyStatus: VerifyStatus
  /** 点位描述：设备类型、拍摄违法类别等基本信息 */
  description: string
  /** 执法属性标签（仅 kind=CAMERA 有意义），可同时存在多个 */
  enforcementTypes?: EnforcementType[]
  /** 点位执法状态（仅 kind=CAMERA 有意义） */
  pointStatus?: CameraPointStatus
  /**
   * 抓拍方向整理值（如"西向东"/"双向"），**只放能参与方向计算的规范值**。
   *
   * 用途分两路，不能混：
   *   - captureDirection（本字段）：给算法用（isDirectionRelevant / 路线命中判断），
   *     必须是"东西南北 + 向"能解析的形式，否则会算出错误结论；
   *   - captureDirectionText（下一字段）：给用户看，可以放原文。
   * 来源未提供或无法规范化时为 undefined，算法按"相关"保守处理。
   */
  captureDirection?: string
  /**
   * 抓拍方向展示文案：**没有明确拍向时按源站原文显示**。
   *
   * 【为什么要有这个字段】源站有 238 条点位名称里没有规范方向表达，例如
   * 「（方向待确认）」「南北双向（下图为南向北）」「北向北」。把这些原文塞进
   * captureDirection 会让方向计算把它当合法方向解析，算出来的"是否会被拍"
   * 就是错的。所以算法字段留空、文案字段放原文，展示与计算彻底分开。
   *
   * 为空表示源站确实什么都没写，界面如实省略方向行。
   */
  captureDirectionText?: string
  /**
   * 数据来源说明，例如"市公安局交管局公开信息"。
   * 这属于展示字段（要告诉用户信息可信度），不属于实现细节。
   */
  sourceLabel: string
  /**
   * 数据更新时间（毫秒时间戳）。
   * 0 表示来源未提供更新时间，界面上不显示时间，不能编一个。
   */
  updatedAt: number
  /**
   * 首次抓取到该点位的时间（毫秒时间戳），用于「最近新增」标识。
   *
   * 【为什么独立于 updatedAt】updatedAt 是源站记录的更新/核实时间，
   * 老点位被源站重新编辑过也会变新；而 firstSeenAt 只在抓取脚本第一次
   * 见到该坐标时写入，之后一直保留（见 tools/fetch-cameras.py）。
   * 只有后者才能回答"这个点位是不是最近才出现的"。
   *
   * 0 表示无此信息（老数据还没跑过带 firstSeenAt 的抓取脚本），此时不显示标识。
   */
  firstSeenAt?: number
}

/** 一次取点的结果 */
export interface MarkerFetchResult {
  markers: MapMarkerData[]
  /**
   * 数据源当前是否可用。
   * false 时地图上不画点，并如实提示"数据源尚未接入"，
   * 而不是显示"附近没有监控"——前者是能力缺失，后者是查询结果，两者不能混。
   */
  available: boolean
}

/**
 * 标记点数据提供者。
 *
 * 任何数据源要实现地图上的点位渲染，实现这个接口即可，
 * MapEngine 不需要为它改一行代码。
 */
export interface MapMarkerProvider {
  /** 数据源标识，用于日志和状态显示 */
  readonly providerId: string

  /** 该数据源当前是否已接入真实数据 */
  isAvailable(): boolean

  /**
   * 按当前视野范围与缩放级别取点。
   * @param bounds 当前地图可视范围，null 表示尚未拿到（此时可返回全量或空）
   * @param zoom 当前缩放级别，数据源可据此做聚合或简化
   */
  fetchMarkers(bounds: GeoBounds | null, zoom: number): Promise<MarkerFetchResult>
}

/** 地理矩形范围 */
export interface GeoBounds {
  southwest: GeoPoint
  northeast: GeoPoint
}

/**
 * 空实现：恒返回空结果，且明确标记为未接入。
 *
 * 在所有真实数据源到位之前，地图就用这个。
 * 它保证了一件事：界面上永远不会出现"看起来像真的"的假点位。
 */
export class EmptyMarkerProvider implements MapMarkerProvider {
  readonly providerId: string = 'empty'

  isAvailable(): boolean {
    return false
  }

  async fetchMarkers(bounds: GeoBounds | null, zoom: number): Promise<MarkerFetchResult> {
    return { markers: [], available: false }
  }
}

/**
 * 内置公开监控点位数据集。
 *
 * 数据说明（如实标注，不夸大）：
 *   - 位置：北京进京证执法、高峰期限行、进京检查站等公开监控点位整理；
 *   - 坐标系：WGS84（MapEngine 渲染前会经 rectifyCoordinate 对齐底图）；
 *   - 可信度：verifyStatus 为独立的可信度标识（已核实 / 待核实），
 *     界面上如实区分，不把整理数据说成官方实时数据；
 *   - 分类标注：标签式结构（enforcementTypes + pointStatus），
 *     支撑 A/B/C/D 视觉分类与"摄像头类别"筛选，
 *     顺义等多属性点位带多个标签；
 *   - 停拍/个例点位（C类）保留标签与查询能力，但不作为重点执法点展示。
 */
export const PUBLIC_CAMERA_MARKERS: MapMarkerData[] = [
  // ---- A类 红色：六环内进京证执法点（可能同时拍摄高峰期限行，主图标仍为红色）----
  {
    id: 'cam-wuyuanqiao',
    title: '五元桥',
    subtitle: '朝阳区 · 机场高速',
    position: { latitude: 39.9970, longitude: 116.4850, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '拍摄未办理六环内进京证的车辆（点位整理值）',
    enforcementTypes: [EnforcementType.INNER_PERMIT],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 1790000000000
  },
  {
    id: 'cam-laiguangying',
    title: '来广营桥',
    subtitle: '朝阳区 · 京承高速',
    position: { latitude: 40.0150, longitude: 116.4750, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '已确认同时拍摄六环内进京证与早晚高峰期限行（点位整理值）',
    enforcementTypes: [EnforcementType.INNER_PERMIT, EnforcementType.PEAK_HOURS],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 1790000000000
  },
  {
    id: 'cam-xisanqi',
    title: '西三旗桥',
    subtitle: '海淀区 · 京藏高速',
    position: { latitude: 40.0450, longitude: 116.3560, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.PENDING,
    description: '拍摄未办理六环内进京证的车辆（点位待核实）',
    enforcementTypes: [EnforcementType.INNER_PERMIT],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 0
  },
  {
    id: 'cam-gaomidian',
    title: '高米店',
    subtitle: '大兴区 · 京开高速',
    position: { latitude: 39.7900, longitude: 116.3300, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.PENDING,
    description: '拍摄未办理六环内进京证的车辆（点位待核实）',
    enforcementTypes: [EnforcementType.INNER_PERMIT],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 0
  },
  // ---- B类 橙色：高峰期限行执法点（不涉及六环内进京证）----
  {
    id: 'cam-jianguomen',
    title: '建国门桥',
    subtitle: '朝阳区 · 东二环',
    position: { latitude: 39.9069, longitude: 116.4355, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '拍摄早晚高峰期限行（早晚高峰重点执法）',
    enforcementTypes: [EnforcementType.PEAK_HOURS],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 1790000000000
  },
  {
    id: 'cam-fuxingmen',
    title: '复兴门桥',
    subtitle: '西城区 · 西二环',
    position: { latitude: 39.9066, longitude: 116.3563, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '拍摄早晚高峰期限行（早晚高峰重点执法）',
    enforcementTypes: [EnforcementType.PEAK_HOURS],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 1790000000000
  },
  {
    id: 'cam-guomao',
    title: '国贸桥',
    subtitle: '朝阳区 · 东三环',
    position: { latitude: 39.9087, longitude: 116.4600, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.VERIFIED,
    description: '拍摄早晚高峰期限行（违法变道、占用应急车道同期拍摄）',
    enforcementTypes: [EnforcementType.PEAK_HOURS],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 1790000000000
  },
  // 顺义区多标签示例：同时涉及高峰期限行与六环外进京证（橙色主图标 + 卡片双标签），
  // 不归入六环内进京证点位。
  {
    id: 'cam-shunyi-shunping',
    title: '顺平路顺义城区段',
    subtitle: '顺义区 · 顺平路',
    position: { latitude: 40.1280, longitude: 116.6550, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.PENDING,
    description: '拍摄早晚高峰期限行；该区域涉及六环外进京证要求（点位待核实）',
    enforcementTypes: [EnforcementType.PEAK_HOURS, EnforcementType.OUTER_PERMIT],
    pointStatus: CameraPointStatus.ACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 0
  },
  // ---- C类 灰色：停拍或个例点位（保留查询能力，不作为重点执法点展示）----
  {
    id: 'cam-sanyuan',
    title: '三元桥',
    subtitle: '朝阳区 · 东三环',
    position: { latitude: 39.9600, longitude: 116.4570, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.PENDING,
    description: '历史上有个别高峰期限行案例，尚不能确认持续执法（个例待确认）',
    enforcementTypes: [EnforcementType.PEAK_HOURS],
    pointStatus: CameraPointStatus.UNCERTAIN,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 0
  },
  {
    id: 'cam-xizhimen',
    title: '西直门桥',
    subtitle: '西城区 · 北二环',
    position: { latitude: 39.9404, longitude: 116.3480, coord: CoordSystem.WGS84 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.PENDING,
    description: '目前已停拍，不再作为执法点位展示（保留查询能力）',
    enforcementTypes: [],
    pointStatus: CameraPointStatus.INACTIVE,
    sourceLabel: '交管局公开电子眼点位整理',
    updatedAt: 0
  },
  // ---- D类 蓝色：六环外进京证区域提示（REGION_HINT，定位图形而非摄像头图形，
  //      与摄像头点位分开管理，不代表该位置一定存在实际摄像头执法）----
  {
    id: 'region-kangzhuang',
    title: '康庄检查站',
    subtitle: '延庆区 · 京藏高速 · 六环外',
    position: { latitude: 40.3570, longitude: 115.9520, coord: CoordSystem.WGS84 },
    kind: MarkerKind.REGION_HINT,
    verifyStatus: VerifyStatus.PENDING,
    description: '该区域办理六环外进京证即可通行（区域整理值）',
    sourceLabel: '公开区域通行信息整理',
    updatedAt: 0
  },
  {
    id: 'region-doudian',
    title: '窦店检查站',
    subtitle: '房山区 · 京港澳高速 · 六环外',
    position: { latitude: 39.6350, longitude: 116.1480, coord: CoordSystem.WGS84 },
    kind: MarkerKind.REGION_HINT,
    verifyStatus: VerifyStatus.PENDING,
    description: '该区域办理六环外进京证即可通行（区域整理值）',
    sourceLabel: '公开区域通行信息整理',
    updatedAt: 0
  },
  {
    id: 'region-yufa',
    title: '榆垡检查站',
    subtitle: '大兴区 · 大广高速 · 六环外',
    position: { latitude: 39.4730, longitude: 116.3530, coord: CoordSystem.WGS84 },
    kind: MarkerKind.REGION_HINT,
    verifyStatus: VerifyStatus.PENDING,
    description: '该区域办理六环外进京证即可通行（区域整理值）',
    sourceLabel: '公开区域通行信息整理',
    updatedAt: 0
  },
  {
    id: 'region-yongle',
    title: '永乐检查站',
    subtitle: '通州区 · 京津高速 · 六环外',
    position: { latitude: 39.6770, longitude: 116.8130, coord: CoordSystem.WGS84 },
    kind: MarkerKind.REGION_HINT,
    verifyStatus: VerifyStatus.PENDING,
    description: '该区域办理六环外进京证即可通行（区域整理值）',
    sourceLabel: '公开区域通行信息整理',
    updatedAt: 0
  },
  {
    id: 'region-baimiao',
    title: '白庙检查站',
    subtitle: '通州区 · 通燕高速 · 六环外',
    position: { latitude: 39.9550, longitude: 116.8280, coord: CoordSystem.WGS84 },
    kind: MarkerKind.REGION_HINT,
    verifyStatus: VerifyStatus.PENDING,
    description: '该区域办理六环外进京证即可通行（区域整理值）',
    sourceLabel: '公开区域通行信息整理',
    updatedAt: 0
  },
  {
    id: 'region-simatai',
    title: '司马台检查站',
    subtitle: '密云区 · 京承高速 · 六环外',
    position: { latitude: 40.6520, longitude: 117.2780, coord: CoordSystem.WGS84 },
    kind: MarkerKind.REGION_HINT,
    verifyStatus: VerifyStatus.PENDING,
    description: '该区域办理六环外进京证即可通行（区域整理值）',
    sourceLabel: '公开区域通行信息整理',
    updatedAt: 0
  }
]

/**
 * 内置公开点位数据源。
 *
 * 数据量小（十余个点位），不做视野裁剪，全量返回，由地图自行裁剪显示。
 * 将来接入后端接口时，实现一个新的 MapMarkerProvider 替换即可，
 * MapEngine 与页面无需改动。
 */
export class CameraMarkerProvider implements MapMarkerProvider {
  readonly providerId: string = 'public_cameras'

  isAvailable(): boolean {
    return true
  }

  async fetchMarkers(bounds: GeoBounds | null, zoom: number): Promise<MarkerFetchResult> {
    return { markers: PUBLIC_CAMERA_MARKERS, available: true }
  }
}

/** 当前默认使用的数据提供者 */
export const defaultMarkerProvider: MapMarkerProvider = new CameraMarkerProvider()
