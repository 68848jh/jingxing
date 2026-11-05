/**
 * 京行地图 - 摄像头坐标数据文件服务
 *
 * 加载 resources/rawfile/cameras.json（摄像头坐标数据文件），
 * 逐条校验后转成 CameraPoint 模型，并提供：
 *   - toMarkerData：转渲染模型 MapMarkerData（上图/搜索/路线比对用）；
 *   - mergedCameraProvider：内置数据集 + 数据文件点位的合并数据源。
 *
 * 【如实声明】
 * - 数据文件结构：顶层数组，元素可以是点位对象，也可以是"批次数组"
 *   （当前文件为 [[...点位...]]，兼容两种形态，逐条校验后展平）；
 * - 数据文件字段（id/roadName/lng/lat/iconType/captureDirection/time/edittime）原样读取：
 *   字段缺失或类型不符的条目跳过并记日志，不编数据。
 *   2026-11 格式调整：原 name 更名为 roadName，拍向独立为 captureDirection 字段，
 *   不再从名称里正则解析方向（旧的 normalizeDirection / isInsidePlaceName 等已删除）。
 * - captureDirection 异常项（空值 220 / 东西向 等 11 条）不在加载时补救，
 *   清单见 docs/captureDirection_异常清单.csv，由数据源后期修正。
 * - 坐标系（CAMERA_JSON_COORD）：已上机验证为 GCJ02（与底图一致，
 *   直接绘制，无需对齐）。
 * - iconType 取值含义已与数据源核实：
 *     '1' 橙色 早晚高峰期限行拍摄（顺义区点位显示"顺义区早晚高峰"）；
 *     '2' 红色 六环内进京证拍摄；
 *     '4' 灰色 位置待确认；
 *     '5' 灰色 被拍但不确定是否被罚；
 *     '6' 蓝色 六环外进京证拍摄；
 *     其余取值如实标注"图标类型未约定"，不猜测归类。
 * - verifyStatus 保持 PENDING：数据源是整理数据，逐点核实状态不由映射推导。
 * - 数据量级：六千余条点位，地图渲染走 Map Kit 原生聚合（ClusterOverlay），
 *   本服务只负责加载与模型转换，不感知渲染方式。
 */

import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { CameraPoint, VerifyStatus } from '../models/RoadModel'
import {
  CameraPointStatus,
  CoordSystem,
  EnforcementType,
  GeoBounds,
  GeoPoint,
  MapMarkerData,
  MapMarkerProvider,
  MarkerFetchResult,
  MarkerKind,
  PUBLIC_CAMERA_MARKERS
} from '../models/MapDataSource'

const DOMAIN: number = 0x0100
const TAG: string = 'CameraJsonService'
const RAWFILE_NAME: string = 'cameras.json'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

function loge(msg: string): void {
  hilog.error(DOMAIN, TAG, '%{public}s', msg)
}

/**
 * 数据文件条目的原始结构（与 JSON 字段一一对应）。
 * JSON.parse 结果先按此结构读取校验，再拷贝进 CameraPoint。
 *
 * 2026-11 数据格式调整：原 name 字段更名为 roadName，并新增独立的
 * captureDirection 字段（拍向不再需要从名称里正则解析）。
 */
interface CameraPointRaw {
  id: number
  roadName: string
  lng: number
  lat: number
  iconType: string
  captureDirection: string
  time: string
  edittime: string
}

/**
 * 数据文件坐标的坐标系声明。
 * 已上机验证：数据为 GCJ02（与底图一致，直接绘制，无需对齐）。
 */
const CAMERA_JSON_COORD: CoordSystem = CoordSystem.GCJ02

/** iconType 解析结果：执法标签 + 点位状态 + 拍摄内容说明 */
interface CameraIconSemantics {
  types: EnforcementType[]
  status: CameraPointStatus
  description: string
}

/** 摄像头坐标数据文件服务 */
export class CameraJsonService {
  private ctx: common.Context | null = null
  private cached: CameraPoint[] = []
  private loaded: boolean = false
  private loading: Promise<boolean> | null = null

  /** 注入应用上下文（读 rawfile 需要），页面 aboutToAppear 时调用 */
  setContext(ctx: common.Context): void {
    this.ctx = ctx
  }

  /** 数据文件是否已成功加载过 */
  isLoaded(): boolean {
    return this.loaded
  }

  /** 已加载的数据文件点位（未加载返回空数组，不抛异常） */
  getPoints(): CameraPoint[] {
    return this.loaded ? this.cached : []
  }

  /**
   * 加载数据文件（幂等：并发调用复用同一次加载，成功后不重复读）。
   * 文件缺失/解析失败/条目全部非法都如实返回 false，不编数据。
   */
  async load(): Promise<boolean> {
    if (this.loaded) {
      return true
    }
    const pending: Promise<boolean> | null = this.loading
    if (pending !== null) {
      return pending
    }
    const task: Promise<boolean> = this.doLoad()
    this.loading = task
    const ok: boolean = await task
    this.loading = null
    return ok
  }

  private async doLoad(): Promise<boolean> {
    const ctx: common.Context | null = this.ctx
    if (ctx === null) {
      logw('load called before setContext, skip')
      return false
    }
    try {
      const t0: number = Date.now()
      const bytes: Uint8Array = await ctx.resourceManager.getRawFileContent(RAWFILE_NAME)
      const tRead: number = Date.now()
      const text: string = util.TextDecoder.create('utf-8').decodeToString(bytes)
      const tDecode: number = Date.now()
      const parsed: object = JSON.parse(text)
      const tParse: number = Date.now()
      if (!Array.isArray(parsed)) {
        logw(RAWFILE_NAME + ' top-level is not an array, skip')
        return false
      }
      // 顶层数组元素可能是点位对象，也可能是"批次数组"（当前文件为 [[...]]），
      // 两种形态都遍历，逐条校验后展平进结果
      const top: Object[] = parsed as Object[]
      const points: CameraPoint[] = []
      let skipped: number = 0
      for (let i = 0; i < top.length; i++) {
        const element: Object = top[i]
        if (Array.isArray(element)) {
          const batch: Object[] = element as Object[]
          for (let j = 0; j < batch.length; j++) {
            if (!CameraJsonService.pushValidPoint(batch[j], points)) {
              skipped += 1
            }
          }
        } else if (!CameraJsonService.pushValidPoint(element, points)) {
          skipped += 1
        }
      }
      const tValidate: number = Date.now()
      this.cached = points
      this.loaded = true
      logi(RAWFILE_NAME + ' loaded: ' + points.length + ' points, skipped=' + skipped
        + ', coord=' + CAMERA_JSON_COORD + ', noDirection='
        + points.filter((p: CameraPoint): boolean =>
          CameraJsonService.resolveCaptureDirection(p.captureDirection) === undefined).length)
      logi('[perf] json load: read=' + (tRead - t0) + 'ms decode=' + (tDecode - tRead)
        + 'ms parse=' + (tParse - tDecode) + 'ms validate=' + (tValidate - tParse)
        + 'ms total=' + (tValidate - t0) + 'ms')
      return true
    } catch (err) {
      loge('load ' + RAWFILE_NAME + ' failed: ' + String(err))
      return false
    }
  }

  /**
   * 校验一条原始记录，合法则拷贝进严格模型并返回 true；
   * 非法（必填字段缺失/类型不符/经纬度越界）返回 false，由调用方计数跳过。
   *
   * captureDirection 允许空串（数据源未确认拍向的 220 条），不做必填校验——
   * 不能因为拍向待确认就把点位整条丢掉，那样地图上会凭空少 220 个设备。
   */
  private static pushValidPoint(rawObj: Object, out: CameraPoint[]): boolean {
    const p: CameraPointRaw = rawObj as CameraPointRaw
    if (!CameraJsonService.isValidRaw(p)) {
      logw('invalid camera record skipped')
      return false
    }
    out.push({
      id: p.id,
      roadName: p.roadName,
      lng: p.lng,
      lat: p.lat,
      iconType: typeof p.iconType === 'string' ? p.iconType : '',
      captureDirection: typeof p.captureDirection === 'string' ? p.captureDirection : '',
      time: typeof p.time === 'string' ? p.time : '',
      edittime: typeof p.edittime === 'string' ? p.edittime : ''
    })
    return true
  }

  /** 条目必填字段校验（缺失/类型不符即无效，不猜测补全） */
  private static isValidRaw(p: CameraPointRaw): boolean {
    return typeof p.id === 'number' && isFinite(p.id)
      && typeof p.roadName === 'string' && p.roadName.length > 0
      && typeof p.lng === 'number' && isFinite(p.lng) && Math.abs(p.lng) <= 180
      && typeof p.lat === 'number' && isFinite(p.lat) && Math.abs(p.lat) <= 90
  }

  /**
   * 数据文件点位 → 渲染模型。
   * iconType 语义已与数据源核实（见文件头声明），据此映射执法标签与状态，
   * 决定图标主色（1 橙 / 2 红 / 4、5 灰 / 6 蓝）；未约定的取值如实标注，不猜测归类。
   * verifyStatus 保持 PENDING：数据源是整理数据，核实状态不由映射推导。
   */
  static toMarkerData(p: CameraPoint): MapMarkerData {
    const parts: string[] = CameraJsonService.splitRoadName(p.roadName)
    const sem: CameraIconSemantics = CameraJsonService.resolveIconSemantics(p)
    const editTs: number = CameraJsonService.parseTimestamp(p.edittime)
    const dataTs: number = CameraJsonService.parseTimestamp(p.time)
    const dir: string | undefined = CameraJsonService.resolveCaptureDirection(p.captureDirection)
    return {
      id: 'json-cam-' + p.id,
      title: parts[0],
      subtitle: parts[1],
      position: { latitude: p.lat, longitude: p.lng, coord: CAMERA_JSON_COORD },
      kind: MarkerKind.CAMERA,
      verifyStatus: VerifyStatus.PENDING,
      description: sem.description,
      enforcementTypes: sem.types,
      pointStatus: sem.status,
      captureDirection: dir,
      sourceLabel: '摄像头坐标数据文件',
      updatedAt: editTs > 0 ? editTs : dataTs
    }
  }

  /**
   * 抓拍方向字段归一：把数据源里的原始写法收成算法与界面都能用的少数几种。
   *
   * 数据源实测分布（6327 条）：
   *   - 单字方向 5469 条：东向西 / 南向北 / 西向东 / 北向南；
   *   - 复合方位 21 条：东南向西北 等，原样保留；
   *   - 双向 605 条，写法四种：南北双向 277、东西双向 244、双向 83、西北双向 1。
   *     **原样返回不归一**（2026-11-05 用户确认保留原值），由消费方按"含双向"判定；
   *   - 空串 220 条：数据源未确认拍向，返回 undefined，调用方按"相关"保守处理；
   *   - 异常 11 条：东西向 / 南北向 / 北向北，返回 undefined。
   *
   * 异常项清单见 docs/captureDirection_异常清单.csv，待数据源后期修正。
   * 这里不做"猜一个方向"的补救——宁可少算一个相关点位，也不伪造数据。
   */
  static resolveCaptureDirection(raw: string): string | undefined {
    if (raw === undefined || raw === null || raw.length === 0) {
      return undefined
    }
    if (!CameraJsonService.isValidDirection(raw)) {
      return undefined
    }
    return raw
  }

  /**
   * 该方向是否"双向"（任意写法）：南北双向 / 东西双向 / 双向 / 西北双向 都算。
   * 双向点位不看行进方向，只要距离够近就算相关。
   */
  static isBidirectional(direction: string | undefined): boolean {
    return direction !== undefined && direction.indexOf('双向') >= 0
  }

  /** 合法方向表达：X向Y 或 XY向ZW，四个方位字在东西南北内且首尾不同；"双向"类写法不在此列 */
  private static isValidDirection(dir: string): boolean {
    if (dir.indexOf('双向') >= 0 || dir.indexOf('均能拍到') >= 0) {
      return true
    }
    const seg: Array<string> = dir.split('向')
    if (seg.length !== 2) {
      return false
    }
    const compass: string = '东西南北'
    const from: string = seg[0]
    const to: string = seg[1]
    if (from.length < 1 || from.length > 2 || to.length < 1 || to.length > 2) {
      return false
    }
    for (let i = 0; i < from.length; i++) {
      if (compass.indexOf(from.charAt(i)) < 0) {
        return false
      }
    }
    for (let i = 0; i < to.length; i++) {
      if (compass.indexOf(to.charAt(i)) < 0) {
        return false
      }
    }
    return from !== to
  }

  /**
   * iconType → 执法标签/状态/拍摄内容说明。
   * 取值含义已与数据源核实：
   *   '1' 橙色：早晚高峰期限行拍摄；顺义区点位按数据源口径显示"顺义区早晚高峰"，
   *        其余显示"早晚高峰"；
   *   '2' 红色：六环内进京证拍摄；
   *   '4' 灰色：位置待确认；
   *   '5' 灰色：被拍但不确定是否被罚；
   *   '6' 蓝色：六环外进京证拍摄；
   *   其余：如实标注"图标类型未约定"，不猜测归类。
   */
  private static resolveIconSemantics(p: CameraPoint): CameraIconSemantics {
    const inShunyi: boolean = p.roadName.indexOf('顺义') >= 0
    switch (p.iconType) {
      case '1':
        return {
          types: [EnforcementType.PEAK_HOURS],
          status: CameraPointStatus.ACTIVE,
          description: inShunyi ? '顺义区早晚高峰' : '早晚高峰'
        }
      case '2':
        return {
          types: [EnforcementType.INNER_PERMIT],
          status: CameraPointStatus.ACTIVE,
          description: '六环内进京证'
        }
      case '4':
        return {
          types: [],
          status: CameraPointStatus.UNCERTAIN,
          description: '位置待确认'
        }
      case '5':
        return {
          types: [],
          status: CameraPointStatus.UNCERTAIN,
          description: '被拍但不确定是否被罚'
        }
      case '6':
        return {
          types: [EnforcementType.OUTER_PERMIT],
          status: CameraPointStatus.ACTIVE,
          description: '六环外进京证'
        }
      default:
        return {
          types: [],
          status: CameraPointStatus.UNCERTAIN,
          description: '图标类型未约定（iconType=' + p.iconType + '），待核实'
        }
    }
  }

  /**
   * 拆分道路名称：名称以空格分隔，首段为区/县名时作为副标题
   * （如"通州区 梨园路与梨园北街交口北 北向南" → 标题"梨园路与梨园北街交口北 北向南"、
   * 副标题"通州区"）；否则全名做标题，副标题用通用描述。
   *
   * 先剥掉【六环外】【试用期】这类方括号标记再取首段：数据里存在
   * "【六环外】平谷区 马坊镇政府西口西" 这种标记在区名之前的情况，
   * 不剥的话首段变成"【六环外】平谷区"，区名判断落空、副标题丢信息。
   */
  private static splitRoadName(roadName: string): string[] {
    const clean: string = roadName.replace(/【[^】]*】/g, '').trim()
    const idx: number = clean.indexOf(' ')
    if (idx > 0) {
      const head: string = clean.substring(0, idx)
      if (head.length <= 8 && (head.endsWith('区') || head.endsWith('县'))) {
        return [clean.substring(idx + 1).trim(), head]
      }
    }
    return [clean, '摄像头点位']
  }

  /** 日期字符串 → 毫秒时间戳；空串或无法解析返回 0（界面不显示时间，不编一个） */
  private static parseTimestamp(dateStr: string): number {
    if (dateStr.length === 0) {
      return 0
    }
    const ts: number = Date.parse(dateStr)
    return isNaN(ts) ? 0 : ts
  }
}

/** 当前全局服务实例 */
export const cameraJsonService: CameraJsonService = new CameraJsonService()

/**
 * 内置数据集 + 数据文件点位的合并数据源。
 *
 * 数据文件未加载/加载失败时只返回内置数据集（不阻塞、不报假错）；
 * 加载成功后两份数据合并返回。上图、搜索、路线途经比对共用这一份。
 */
export class MergedCameraProvider implements MapMarkerProvider {
  readonly providerId: string = 'builtin_and_json_cameras'
  /** 合并结果缓存：点位在加载成功后不再变化，只构建一次（六千余条映射不重复做） */
  private mergedCache: MapMarkerData[] | null = null

  isAvailable(): boolean {
    return true
  }

  async fetchMarkers(bounds: GeoBounds | null, zoom: number): Promise<MarkerFetchResult> {
    if (!cameraJsonService.isLoaded()) {
      return { markers: MergedCameraProvider.filterByBounds(PUBLIC_CAMERA_MARKERS, bounds), available: true }
    }
    const cached: MapMarkerData[] | null = this.mergedCache
    if (cached === null) {
      const points: CameraPoint[] = cameraJsonService.getPoints()
      const t0: number = Date.now()
      const jsonMarkers: MapMarkerData[] = points.map((p: CameraPoint): MapMarkerData => {
        return CameraJsonService.toMarkerData(p)
      })
      const merged: MapMarkerData[] = PUBLIC_CAMERA_MARKERS.concat(jsonMarkers)
      this.mergedCache = merged
      logi('[perf] merged provider build: ' + points.length + ' points, map=' + (Date.now() - t0) + 'ms')
      return { markers: MergedCameraProvider.filterByBounds(merged, bounds), available: true }
    }
    return { markers: MergedCameraProvider.filterByBounds(cached, bounds), available: true }
  }

  /**
   * 按地理矩形过滤点位。bounds 为 null 时返回全量——搜索、路线途经比对
   * 都依赖全量数据，绝不能被视口过滤截断。
   * 不区分输入坐标系：调用方传入的范围已含外扩余量，GCJ02 与 WGS84 的
   * 数百米差值被余量覆盖，不做二次换算（换算过的坐标反而引入网络依赖）。
   */
  private static filterByBounds(src: MapMarkerData[], bounds: GeoBounds | null): MapMarkerData[] {
    if (bounds === null) {
      return src
    }
    const out: MapMarkerData[] = []
    for (let i = 0; i < src.length; i++) {
      const p: GeoPoint = src[i].position
      if (p.latitude >= bounds.southwest.latitude && p.latitude <= bounds.northeast.latitude &&
        p.longitude >= bounds.southwest.longitude && p.longitude <= bounds.northeast.longitude) {
        out.push(src[i])
      }
    }
    return out
  }
}

/** 合并数据源单例 */
export const mergedCameraProvider: MergedCameraProvider = new MergedCameraProvider()
