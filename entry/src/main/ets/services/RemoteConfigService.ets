/**
 * 京行 - 远程配置服务
 *
 * 从云端静态托管的 app-config.json 拉取可热调的配置（应用信息、反馈与群入口、
 * 各在线能力开关/超时/缓存策略、临时运营公告），并结合本机 Preferences 缓存与
 * 编译期默认值兜底。
 *
 * 【为什么只管参数/开关/公告，不动代码逻辑】
 *   HarmonyOS 应用审核与运行机制不允许动态下发可执行代码；所有功能分支均已
 *   预埋在客户端内，服务端只通过配置文件决定"开不开、用哪组参数、展示什么文案"。
 *
 * 【失败与离线策略】
 *   全程静默、永不抛异常、不阻塞首屏：
 *   1. 首帧即刻可用编译期默认常量；
 *   2. init() 异步加载本机 Preferences 上一次校验通过的缓存；
 *   3. refresh() 仅在用户同意隐私政策后发起，校验通过才落盘并广播版本号；
 *   4. 任何字段缺失、类型错误或版本不匹配都自动回退到本地默认值，数值字段均做区间夹紧。
 *
 * 【区块级版本闸门 = 灰度放量窗口】
 *   每个配置区块（app / comment / shot / notice ...）可带 `minVersionCode` 与
 *   `maxVersionCode`，声明"这段配置对哪些客户端版本放量"，0 或缺省 = 该端不限。
 *
 *   区间不覆盖当前 versionCode 时，**该功能对本版本关闭**（入口不渲染、服务不发请求），
 *   而不是回退默认值继续开着。这是"灰度放量"的标准语义：
 *     - minVersionCode: N+1 —— 功能已随包发出，但还没对 N 放量，先藏着；
 *     - maxVersionCode: N —— 这段配置只给 N 及更早的版本用，
 *       N+1 起不再应用。适用前提是：**新版本里该功能确实不该再露出**
 *       （产品决定去掉入口，或已被新机制替代）。新版本还要用这个功能就别写 max。
 *
 *   【区间外 ≠ 可以删代码，也 ≠ 可以删配置区块】
 *   App 无法强制升级，永远有人停在老版本上。老版本的代码在旧包里、配置也还要继续读：
 *     - 代码必须长期保留，不能因为"新版本不用了"就删；
 *     - app-config.json 里这个区块也不能删，删了老版本就只剩编译期默认值可吃，
 *       那些默认值很可能已经和新逻辑对不上。
 *   真要彻底移除一个功能，前提是产品决策 + 长期观察确认该版本已无流量，
 *   而不是"下次出包顺手删掉"。灰度区间解决的是"露不露"，从来不是"删不删"。
 *
 *   【为什么按区块而不是按整份】功能是一个个上线、逐个停用入口的，整份闸门只能表达
 *   "这一版客户端统一吃哪套参数"，无法让旧版本藏功能 A、同时让新版本
 *   藏功能 B。拆到区块后，一份 app-config.json 就能同时服务多个版本区间，
 *   不必为每个版本维护一份文件。
 *
 *   【区间只管"露不露"，不管"有没有"】代码是否存在于包里由编译期决定，
 *   配置层只能决定露不露。所以区间外的效果一定是"隐藏"，不可能是"换一套参数"。
 *
 *   【纯参数区块没有关闭态】app / community / feedback 是文案与联系方式，
 *   没有入口可藏，区间外只能回退编译期默认——给它们写区间基本没有意义。
 *     update / comment / shot / trafficRule / routeLearning / permit / reward / notice 才有"关闭"这一态。
 *
 *   顶层的 `configVersion` 与版本闸门无关：它只是这份配置内容自身的版本号，
 *   用于日志与灰度追溯，客户端不比大小、不做降级保护（后拉到即覆盖）。
 */

import { bundleManager, common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { preferences } from '@kit.ArkData'
import { http } from '@kit.NetworkKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import {
  APP_DISPLAY_NAME,
  APP_TAGLINE,
  COPYRIGHT_YEAR,
  ICP_LICENSE,
  ICP_LICENSE_URL
} from '../config/AppInfoConfig'
import { COMMUNITY_NOTES, QQ_GROUP_NUMBER } from '../config/CommunityConfig'
import { FixedConfig } from '../config/FixedConfig'
import { makeLogger } from '../utils/AppLog'
import {
  FEEDBACK_DESC_MAX,
  FEEDBACK_EMAIL,
  FEEDBACK_SUBJECT_PREFIX,
  FEEDBACK_TYPES,
  FeedbackType
} from '../config/FeedbackConfig'
import {
  SHOT_CACHE_MAX_COUNT,
  SHOT_TIMEOUT_MS,
  SHOT_TTL_MS
} from '../config/ShotConfig'
import {
  ALLOW_CELLULAR_DOWNLOAD,
  CAMERA_DATA_BASE_URL,
  CHECK_TIMEOUT_MS,
  DOWNLOAD_TIMEOUT_MS
} from '../config/UpdateConfig'

const DOMAIN: number = 0x0710
const TAG: string = 'RemoteConfig'

const STORE_NAME: string = 'jingxing_remote_config'
const KEY_CONFIG_JSON: string = 'configJson'
const KEY_LAST_FETCH_MS: string = 'lastFetchMs'
/** 缓存配置所属的客户端 versionCode：升级后旧缓存不可信，丢弃并立即刷新 */
const KEY_CONFIG_VERSION_CODE: string = 'configVersionCode'
/**
 * 旧版本持久化"已关闭公告"用的键。现在关闭只对本次使用有效，不再写入；
 * 保留常量只为启动时把老包写下的数据清掉，免得升级后旧公告仍被永久挡住。
 */
const KEY_DISMISSED_NOTICE_ID: string = 'dismissedNoticeId'

const REMOTE_CONFIG_PATH: string = '/app-config.json'
const FETCH_TIMEOUT_MS: number = 5000
/** 配置体积上限（字符数）。正常配置只有几 KB，超限说明写错或被劫持，直接丢弃不落盘 */
const MAX_CONFIG_CHARS: number = 64 * 1024
/**
 * 强制刷新的最小间隔。冷启动时 onForeground 与首页会先后各刷一次，
 * 刚拉到过就不再重复请求。
 */
const MIN_FORCE_INTERVAL_MS: number = 10000
const DEFAULT_TTL_SECONDS: number = 300
const DEFAULT_TRAFFIC_RULE_URL: string = 'https://ssp.jtgl.beijing.gov.cn/system/open/api/getRuleWithWeek'
const DEFAULT_TRAFFIC_RULE_TIMEOUT_MS: number = 5000
const DEFAULT_ROUTE_LEARNING_TIMEOUT_MS: number = 4000

/** AppStorage 键：配置每次加载或更新时递增，页面用 @StorageProp 触发刷新 */
export const REMOTE_CONFIG_VERSION_KEY: string = 'remoteConfigVersion'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

const evtLog = makeLogger('RemoteConfig')

export interface RemoteAppConfig {
  icpLicense: string
  icpLicenseUrl: string
  displayName: string
  tagline: string
  copyrightYear: string
}

export interface RemoteCommunityConfig {
  qqGroupNumber: string
  notes: Array<string>
}

export interface RemoteFeedbackConfig {
  email: string
  subjectPrefix: string
  descMax: number
  types: Array<FeedbackType>
}

export interface RemoteUpdateConfig {
  baseUrl: string
  checkTimeoutMs: number
  downloadTimeoutMs: number
  allowCellular: boolean
}

export interface RemoteShotConfig {
  enabled: boolean
  baseUrl: string
  timeoutMs: number
  cacheMaxCount: number
  ttlMs: number
}

export interface RemotePermitConfig {
  enabled: boolean
  historyEnabled: boolean
  historyFilterEnabled: boolean
}

export interface RemoteRewardConfig {
  enabled: boolean
}

export interface RemoteNoticeConfig {
  enabled: boolean
  id: string
  title: string
  content: string
  /**
   * 生效开始时间，ISO 8601（如 2026-12-08T00:00:00+08:00）。
   * 空串 = 不限，配置一发布就生效。
   */
  beginTime: string
  /** 生效到期时间，同上格式。空串 = 不限，长期有效。 */
  endTime: string
}

export interface RemoteConfigData {
  analytics: RemoteAnalyticsConfig
  /** 这份配置内容自身的版本号，仅用于日志与追溯，不参与任何判定 */
  configVersion: number
  ttlSeconds: number
  // app / trafficRule / routeLearning 已挪到编译期常量（见 FixedConfig），
  // 不再从远程配置读取。RemoteAppConfig 这个接口保留，设置页仍拿它当数据结构用。
  community: RemoteCommunityConfig
  feedback: RemoteFeedbackConfig
  update: RemoteUpdateConfig
  shot: RemoteShotConfig
  permit: RemotePermitConfig
  reward: RemoteRewardConfig
  /**
   * 单条公告（旧协议）。
   *
   * 【为什么保留】老版本客户端只认这一个字段，删掉它，已发布的老包就再也
   * 收不到公告。新版本改读下面的 notices 数组，这里由运维填"最重要的一条"
   * 做降级，两个字段在配置文件里并存。
   */
  notice: RemoteNoticeConfig
  /** 多条公告（新协议）。按数组顺序轮播，条数不限但 UI 一次只显示一条 */
  notices: Array<RemoteNoticeConfig>
}

function cloneFeedbackTypes(src: Array<FeedbackType>): Array<FeedbackType> {
  const out: Array<FeedbackType> = []
  for (let i = 0; i < src.length; i++) {
    out.push({ key: src[i].key, label: src[i].label })
  }
  return out
}

export interface RemoteAnalyticsConfig {
  enabled: boolean
}

function buildDefaultConfig(): RemoteConfigData {
  return {
    analytics: { enabled: false },
    configVersion: 0,
    ttlSeconds: DEFAULT_TTL_SECONDS,
    community: {
      qqGroupNumber: QQ_GROUP_NUMBER,
      notes: COMMUNITY_NOTES.slice()
    },
    feedback: {
      email: FEEDBACK_EMAIL,
      subjectPrefix: FEEDBACK_SUBJECT_PREFIX,
      descMax: FEEDBACK_DESC_MAX,
      types: cloneFeedbackTypes(FEEDBACK_TYPES)
    },
    update: {
      baseUrl: CAMERA_DATA_BASE_URL,
      checkTimeoutMs: CHECK_TIMEOUT_MS,
      downloadTimeoutMs: DOWNLOAD_TIMEOUT_MS,
      allowCellular: ALLOW_CELLULAR_DOWNLOAD
    },
    shot: {
      enabled: CAMERA_DATA_BASE_URL !== '',
      baseUrl: CAMERA_DATA_BASE_URL,
      timeoutMs: SHOT_TIMEOUT_MS,
      cacheMaxCount: SHOT_CACHE_MAX_COUNT,
      ttlMs: SHOT_TTL_MS
    },
    permit: {
      // 【默认关闭】进京证是版本闸门控制的功能：没拉到远程配置前一律不展示，
      // 拉到后由 permit 区块（enabled + minVersionCode）决定是否开放。
      // 默认 true 会让 1.0.1（闸门 min=1.1.0）在拉取完成前先闪出入口。
      enabled: false,
      historyEnabled: true,
      historyFilterEnabled: false
    },
    reward: {
      enabled: false
    },
    notice: {
      enabled: false,
      id: '',
      title: '',
      content: '',
      beginTime: '',
      endTime: ''
    },
    notices: []
  }
}

function isObjectRecord(value: Object | undefined): boolean {
  return value !== undefined && value !== null && typeof value === 'object' && !Array.isArray(value)
}

function clampInt(raw: Object | undefined, fallback: number, minVal: number, maxVal: number): number {
  if (typeof raw !== 'number' || !Number.isFinite(raw as number)) {
    return fallback
  }
  const n: number = Math.round(raw as number)
  if (n < minVal) {
    return minVal
  }
  if (n > maxVal) {
    return maxVal
  }
  return n
}

function readBool(raw: Object | undefined, fallback: boolean): boolean {
  return typeof raw === 'boolean' ? raw as boolean : fallback
}

/**
 * 构造"该功能关闭"的合成区块：只带一个开关字段。
 *
 * 解析逻辑读不到其余字段时会逐字段回退编译期默认，所以合区块的最终效果是
 * "功能关掉、参数仍是默认值"——正是灰度区间外该有的样子。
 * 每次新建对象，避免多个区块共享同一份可写 Record。
 */
function offBlock(field: string, value: Object): Record<string, Object> {
  const bag: Record<string, Object> = {}
  bag[field] = value
  return bag
}

function readString(raw: Object | undefined, fallback: string, maxLen: number = 500): string {
  if (typeof raw !== 'string') {
    return fallback
  }
  const s: string = (raw as string).trim()
  return s.length > maxLen ? s.substring(0, maxLen) : s
}

function readNonEmptyString(raw: Object | undefined, fallback: string, maxLen: number = 200): string {
  const s: string = readString(raw, fallback, maxLen)
  return s !== '' ? s : fallback
}

/** 仅允许空串（表示关闭）或 https:// 开头的根地址，并去掉末尾斜杠 */
function readBaseUrl(raw: Object | undefined, fallback: string): string {
  if (typeof raw !== 'string') {
    return fallback
  }
  let url: string = (raw as string).trim()
  while (url.endsWith('/')) {
    url = url.substring(0, url.length - 1)
  }
  if (url === '') {
    return ''
  }
  if (url.indexOf('https://') !== 0) {
    return fallback
  }
  return url
}

/** 完整接口 URL 校验：只接受 https:// */
function readHttpsUrl(raw: Object | undefined, fallback: string): string {
  if (typeof raw !== 'string') {
    return fallback
  }
  const url: string = (raw as string).trim()
  if (url.indexOf('https://') !== 0) {
    return fallback
  }
  return url
}

/**
 * 把配置里取出的值规整成确定类型的数组；不是数组返回 null。
 *
 * 【别直接用 Array.isArray】Record 的索引值以 Object 类型传进来时，
 * Array.isArray 在 ArkTS 运行时会返回 false，整块数组被当"没提供"丢掉
 * （公告条曾因此一直不显示）。统一走 JSON 往返拿到真正的数组，
 * 所有数组字段（notes / types / notices）都必须经过这里。
 */
function normalizeArray(raw: Object | undefined): Array<Object> | null {
  if (raw === undefined || raw === null || typeof raw !== 'object') {
    return null
  }
  let arr: Array<Object>
  try {
    arr = JSON.parse(JSON.stringify(raw)) as Array<Object>
  } catch (err) {
    logw('normalize array failed: ' + String(err))
    return null
  }
  // 普通对象往返后没有数值型 length，在这里挡掉
  if (arr === null || arr === undefined || typeof arr.length !== 'number') {
    return null
  }
  return arr
}

function readStringArray(raw: Object | undefined, fallback: Array<string>, maxItems: number,
  maxItemLen: number): Array<string> {
  const arr: Array<Object> | null = normalizeArray(raw)
  if (arr === null) {
    return fallback
  }
  const out: Array<string> = []
  for (let i = 0; i < arr.length && out.length < maxItems; i++) {
    if (typeof arr[i] === 'string') {
      const text: string = (arr[i] as string).trim()
      if (text !== '') {
        out.push(text.length > maxItemLen ? text.substring(0, maxItemLen) : text)
      }
    }
  }
  return out.length > 0 ? out : fallback
}

function readFeedbackTypes(raw: Object | undefined, fallback: Array<FeedbackType>): Array<FeedbackType> {
  const arr: Array<Object> | null = normalizeArray(raw)
  if (arr === null) {
    return fallback
  }
  const out: Array<FeedbackType> = []
  const seen: Set<string> = new Set<string>()
  for (let i = 0; i < arr.length && out.length < 12; i++) {
    const item: Object = arr[i]
    if (!isObjectRecord(item)) {
      continue
    }
    const bag: Record<string, Object> = item as Record<string, Object>
    const key: string = readString(bag.key, '', 32)
    const label: string = readString(bag.label, '', 32)
    if (key !== '' && label !== '' && !seen.has(key)) {
      seen.add(key)
      out.push({ key: key, label: label })
    }
  }
  return out.length > 0 ? out : fallback
}

function readNotices(raw: Object | undefined,
  fallback: Array<RemoteNoticeConfig>): Array<RemoteNoticeConfig> {
  const arr: Array<Object> | null = normalizeArray(raw)
  if (arr === null || arr.length === 0) {
    return fallback
  }
  const out: Array<RemoteNoticeConfig> = []
  const seen: Set<string> = new Set<string>()
  // 20 条上限：公告是运营位，不是消息流，超过这个数说明配置写错了
  for (let i = 0; i < arr.length && out.length < 20; i++) {
    const item: Object = arr[i]
    if (!isObjectRecord(item)) {
      continue
    }
    const bag: Record<string, Object> = item as Record<string, Object>
    const id: string = readString(bag.id, '', 64)
    if (id === '' || seen.has(id)) {
      continue
    }
    const title: string = readString(bag.title, '', 80)
    const content: string = readString(bag.content, '', 500)
    if (title === '' && content === '') {
      continue
    }
    seen.add(id)
    out.push({
      // 条目级开关：留个临时下线的口子，免得要下线就删掉整条配置
      enabled: readBool(bag.enabled, true),
      id: id,
      title: title,
      content: content,
      // 生效期由时间控制，不走版本闸门——公告是内容，不是功能开关
      beginTime: readString(bag.beginTime, '', 40),
      endTime: readString(bag.endTime, '', 40)
    })
  }
  return out
}

export class RemoteConfigService {
  private ctx: common.Context | null = null
  private store: preferences.Preferences | null = null
  private initTask: Promise<void> | null = null
  private inflight: Promise<boolean> | null = null
  private current: RemoteConfigData = buildDefaultConfig()
  private lastFetchMs: number = 0
  /**
   * 本次使用中已关闭的公告 id，只存内存。
   *
   * 【为什么不持久化】产品要求"关闭 = 本次不再显示"，重新打开 App 要再提醒一次。
   * 服务是模块级单例，生命周期即进程生命周期：切后台再回来仍保持关闭，
   * 进程被杀或冷启动后自然清空。要下线公告请在配置里关 enabled 或设到期时间。
   */
  private dismissedNoticeIds: Array<string> = []
  private appVersionCode: number = 0
  private revision: number = 0

  /**
   * 初始化：从 Preferences 读取本地缓存配置，不发任何网络请求。
   * 多次调用幂等。
   */
  init(ctx: common.Context): Promise<void> {
    this.ctx = ctx
    if (this.initTask !== null) {
      return this.initTask
    }
    const task: Promise<void> = this.loadLocal(ctx)
    this.initTask = task
    task.catch((err: Object): void => {
      logw('init failed: ' + String(err))
      if (this.initTask === task) {
        this.initTask = null
      }
    })
    return task
  }

  /** 当前生效配置快照 */
  get(): RemoteConfigData {
    return this.current
  }

  isAnalyticsEnabled(): boolean {
    return this.current.analytics.enabled
  }

  /** 读取并合并反馈类型文案 */
  feedbackTypeLabel(key: string): string {
    const types: Array<FeedbackType> = this.current.feedback.types
    for (let i = 0; i < types.length; i++) {
      if (types[i].key === key) {
        return types[i].label
      }
    }
    return '其他'
  }

  /** 实景图是否启用（总开关为 true 且服务根地址非空） */
  isShotEnabled(): boolean {
    return this.current.shot.enabled && this.current.shot.baseUrl !== ''
  }

  /** 「我的」页进京证菜单及自动续办是否启用 */
  isPermitEnabled(): boolean {
    return this.current.permit.enabled
  }

  isPermitHistoryEnabled(): boolean {
    return this.isPermitEnabled() && this.current.permit.historyEnabled
  }

  isPermitHistoryFilterEnabled(): boolean {
    return this.isPermitHistoryEnabled() && this.current.permit.historyFilterEnabled
  }

  /** 设置页「打赏」入口是否启用 */
  isRewardEnabled(): boolean {
    return this.current.reward.enabled
  }

  /** 公共路线学习远端同步是否启用 */
  isRouteLearningRemoteEnabled(): boolean {
    // 路线学习已挪到编译期常量（见 FixedConfig），这里保留方法名给调用方用
    return FixedConfig.ROUTE_LEARNING_REMOTE_ENABLED
      && FixedConfig.ROUTE_LEARNING_BASE_URL !== ''
  }

  /**
   * 公告是否处在生效期内。
   * 时间解析失败时按"不限"处理：宁可多显示一条，也不要因为配置写错日期就把
   * 公告误杀掉。空串 = 该端不限。
   */
  private static noticeActive(n: RemoteNoticeConfig, nowMs: number): boolean {
    if (!n.enabled) {
      return false
    }
    if (n.beginTime !== '') {
      const begin: number = Date.parse(n.beginTime)
      if (Number.isFinite(begin) && nowMs < begin) {
        return false
      }
    }
    if (n.endTime !== '') {
      const end: number = Date.parse(n.endTime)
      if (Number.isFinite(end) && nowMs > end) {
        return false
      }
    }
    return true
  }

  /**
   * 返回当前需要展示的公告列表：未关闭、在生效期内、有正文。
   * 空数组表示没有要展示的。UI 一次只显示一条，多条由调用方轮播。
   *
   * 【为什么不再提供单条接口】旧的 getPendingNotice 只认一条，多条公告时
   * 后面几条永远进不来。调用方拿到数组后自己决定轮播/堆叠。
   */
  getPendingNotices(): Array<RemoteNoticeConfig> {
    const nowMs: number = Date.now()
    const out: Array<RemoteNoticeConfig> = []
    const list: Array<RemoteNoticeConfig> = this.current.notices
    for (let i = 0; i < list.length; i++) {
      const n: RemoteNoticeConfig = list[i]
      if (!RemoteConfigService.noticeActive(n, nowMs)) {
        continue
      }
      if (n.title === '' && n.content === '') {
        continue
      }
      if (this.dismissedNoticeIds.indexOf(n.id) >= 0) {
        continue
      }
      out.push(n)
    }
    return out
  }

  /** 记下某条公告已关闭：本次使用不再显示，下次启动 App 会重新显示 */
  async markNoticeDismissed(id: string): Promise<void> {
    if (id === '' || this.dismissedNoticeIds.indexOf(id) >= 0) {
      return
    }
    this.dismissedNoticeIds.push(id)
  }

  /**
   * 从云端刷新 app-config.json。
   * 仅在用户同意隐私政策后调用；受 ttlSeconds 冷却保护。
   * force=true 跳过 ttl 冷却，但距上次成功拉取不足 MIN_FORCE_INTERVAL_MS 时仍不重复请求。
   * 永不抛异常，返回 true 表示拉取并校验成功。
   */
  async refresh(force: boolean = false): Promise<boolean> {
    if (CAMERA_DATA_BASE_URL === '') {
      return false
    }
    if (this.ctx === null) {
      return false
    }
    await this.init(this.ctx)
    const sinceLast: number = Date.now() - this.lastFetchMs
    if (this.lastFetchMs > 0 && sinceLast >= 0) {
      const cooldownMs: number = force ? MIN_FORCE_INTERVAL_MS : this.current.ttlSeconds * 1000
      if (sinceLast < cooldownMs) {
        return false
      }
    }
    if (this.inflight !== null) {
      return this.inflight
    }
    const task: Promise<boolean> = this.doRefresh()
    this.inflight = task
    try {
      return await task
    } finally {
      if (this.inflight === task) {
        this.inflight = null
      }
    }
  }

  private async loadLocal(ctx: common.Context): Promise<void> {
    if (this.appVersionCode <= 0) {
      this.appVersionCode = await this.readAppVersionCode()
    }
    const store: preferences.Preferences | null = await this.ensureStore()
    if (store === null) {
      this.bumpRevision()
      return
    }
    try {
      const savedJson: string = store.getSync(KEY_CONFIG_JSON, '') as string
      const savedFetch: number = store.getSync(KEY_LAST_FETCH_MS, 0) as number
      this.lastFetchMs = typeof savedFetch === 'number' && Number.isFinite(savedFetch) ? savedFetch : 0
      // 清掉旧版本永久记录的"已关闭公告"，升级后按新规则每次启动重新显示
      if (store.hasSync(KEY_DISMISSED_NOTICE_ID)) {
        store.deleteSync(KEY_DISMISSED_NOTICE_ID)
        await store.flush()
      }
      if (typeof savedJson === 'string' && savedJson !== '') {
        const savedCode: number = store.getSync(KEY_CONFIG_VERSION_CODE, 0) as number
        if (savedCode !== this.appVersionCode) {
          // 应用升级后旧版本时期拉的配置不再可信（可能缺新版本区块/闸门），
          // 丢弃缓存并清 lastFetchMs，让本次启动立即刷新；刷新前用默认值（permit 默认关）
          logi('drop cached remote config from other app version: cached=' + String(savedCode)
            + ' current=' + String(this.appVersionCode))
          store.deleteSync(KEY_CONFIG_JSON)
          store.deleteSync(KEY_LAST_FETCH_MS)
          store.deleteSync(KEY_CONFIG_VERSION_CODE)
          await store.flush()
          this.lastFetchMs = 0
        } else {
          const parsed: RemoteConfigData | null = this.parseConfig(savedJson)
          if (parsed !== null) {
            this.current = parsed
            logi('loaded cached remote config v' + parsed.configVersion)
          } else {
          // 缓存已损坏：清掉，免得每次启动重复解析；同时清空拉取时间，让下次刷新不受冷却限制
            logw('cached remote config corrupted, cleared')
            this.lastFetchMs = 0
            store.deleteSync(KEY_CONFIG_JSON)
            store.deleteSync(KEY_LAST_FETCH_MS)
            await store.flush()
          }
        }
      }
    } catch (err) {
      logw('read cached remote config failed: ' + String(err))
    }
    evtLog.evt('remote_config_loaded', 'appVer=' + String(this.appVersionCode)
      + ' permit=' + String(this.isPermitEnabled()))
    this.bumpRevision()
  }

  private async doRefresh(): Promise<boolean> {
    if (this.appVersionCode <= 0) {
      this.appVersionCode = await this.readAppVersionCode()
    }
    const body: string = await this.fetchRemoteJson()
    if (body === '') {
      return false
    }
    const parsed: RemoteConfigData | null = this.parseConfig(body)
    if (parsed === null) {
      return false
    }
    this.current = parsed
    this.lastFetchMs = Date.now()
    const store: preferences.Preferences | null = await this.ensureStore()
    if (store !== null) {
      try {
        await store.put(KEY_CONFIG_JSON, body)
        await store.put(KEY_LAST_FETCH_MS, this.lastFetchMs)
        await store.put(KEY_CONFIG_VERSION_CODE, this.appVersionCode)
        await store.flush()
      } catch (err) {
        logw('persist remote config failed: ' + String(err))
      }
    }
    this.bumpRevision()
    evtLog.evt('remote_config_updated', 'appVer=' + String(this.appVersionCode)
      + ' cfgVer=' + String(parsed.configVersion) + ' permit=' + String(this.isPermitEnabled()))
    logi('remote config updated: v' + parsed.configVersion
      + ' shot=' + String(this.isShotEnabled())
      + ' permit=' + String(this.isPermitEnabled())
      + ' reward=' + String(this.isRewardEnabled())
      + ' learning=' + String(this.isRouteLearningRemoteEnabled())
      + ' notice=' + (parsed.notice.enabled ? parsed.notice.id : 'off')
      + ' notices=' + parsed.notices.length)
    return true
  }

  private bumpRevision(): void {
    this.revision += 1
    AppStorage.setOrCreate<number>(REMOTE_CONFIG_VERSION_KEY, this.revision)
  }

  private async ensureStore(): Promise<preferences.Preferences | null> {
    if (this.store !== null) {
      return this.store
    }
    if (this.ctx === null) {
      return null
    }
    try {
      this.store = await preferences.getPreferences(this.ctx, STORE_NAME)
      return this.store
    } catch (err) {
      const e: BusinessError = err as BusinessError
      logw('getPreferences failed: ' + String(e.code) + ' ' + String(e.message))
      return null
    }
  }

  private async readAppVersionCode(): Promise<number> {
    try {
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      const code: number = typeof info.versionCode === 'number' ? info.versionCode : 0
      evtLog.evt('remote_version_code', 'code=' + String(code) + ' name=' + String(info.versionName))
      return code
    } catch (err) {
      logw('read versionCode failed: ' + String(err))
      return 0
    }
  }

  private async fetchRemoteJson(): Promise<string> {
    const base: string = CAMERA_DATA_BASE_URL.endsWith('/')
      ? CAMERA_DATA_BASE_URL.substring(0, CAMERA_DATA_BASE_URL.length - 1)
      : CAMERA_DATA_BASE_URL
    const url: string = base + REMOTE_CONFIG_PATH
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: FETCH_TIMEOUT_MS,
        readTimeout: FETCH_TIMEOUT_MS,
        usingCache: false
      })
      if (resp.responseCode !== http.ResponseCode.OK) {
        logw('remote config http ' + resp.responseCode)
        return ''
      }
      const body: string = typeof resp.result === 'string' ? resp.result : ''
      if (body.length > MAX_CONFIG_CHARS) {
        logw('remote config too large, dropped: ' + body.length + ' chars')
        return ''
      }
      return body
    } catch (err) {
      const e: BusinessError = err as BusinessError
      logw('fetch remote config failed: ' + String(e.code) + ' ' + String(e.message))
      return ''
    } finally {
      request.destroy()
    }
  }

  /**
   * 取出一个配置区块，并施加区块级版本闸门（灰度放量窗口）。
   *
   * 三种结果：
   *   1. 云端没给这个区块 → null：视为"没配"，回退编译期默认，功能照常；
   *   2. 给了且区间覆盖当前版本 → 原样返回，按远程值生效；
   *   3. 给了但区间不覆盖 → 返回 offBlock（若调用方提供）：该功能对本版本关闭。
   *
   * 第 3 种会记进 skipped，解析完统一打一行日志，便于排查"功能为什么没露出来"。
   * 没提供 offBlock 的纯参数区块（app / community / feedback）只能回退默认——
   * 它们没有入口可藏，写区间没有意义。
   */
  private sectionOf(raw: Object | undefined, name: string, skipped: Array<string>,
    off?: Record<string, Object>): Record<string, Object> | null {
    if (!isObjectRecord(raw)) {
      return null
    }
    const bag: Record<string, Object> = raw as Record<string, Object>
    if (this.sectionApplies(bag)) {
      return bag
    }
    skipped.push(name)
    return off !== undefined ? off : null
  }

  /**
   * 区块的生效版本区间判定：闭区间 [minVersionCode, maxVersionCode]，0 或缺省 = 该端不限。
   *
   * 两端都没写 = 对所有版本生效（绝大多数区块应该这样，区间只在功能上下线时用）。
   */
  private sectionApplies(bag: Record<string, Object>): boolean {
    const rawMin: Object | undefined = bag['minVersionCode']
    const rawMax: Object | undefined = bag['maxVersionCode']
    // null 视同没写（不限）
    const hasMin: boolean = rawMin !== undefined && rawMin !== null
    const hasMax: boolean = rawMax !== undefined && rawMax !== null
    if (!hasMin && !hasMax) {
      return true
    }
    // 写了但不是合法非负数（如字符串 "1000023"）：按"不覆盖"处理。
    // 否则会被当成 0 = 不限，对所有版本放量，和下面读不到版本号时的保守策略相反。
    if ((hasMin && !RemoteConfigService.isValidVersionCode(rawMin))
      || (hasMax && !RemoteConfigService.isValidVersionCode(rawMax))) {
      logw('invalid min/maxVersionCode, section treated as out of range: min='
        + String(rawMin) + ' max=' + String(rawMax))
      return false
    }
    if (this.appVersionCode <= 0) {
      // 读不到版本号就无从判断是否在放量范围内，保守按"不覆盖"处理：
      // 宁可先藏着，也不要对认不出的版本放量。纯参数区块则退回默认值，无副作用。
      return false
    }
    const min: number = hasMin ? clampInt(rawMin, 0, 0, 999999999) : 0
    const max: number = hasMax ? clampInt(rawMax, 0, 0, 999999999) : 0
    if (min > 0 && this.appVersionCode < min) {
      return false
    }
    if (max > 0 && this.appVersionCode > max) {
      return false
    }
    return true
  }

  private static isValidVersionCode(raw: Object | undefined): boolean {
    return typeof raw === 'number' && Number.isFinite(raw as number) && (raw as number) >= 0
  }

  /**
   * 把 JSON 字符串解析并与默认值合并；格式非法返回 null。
   *
   * 注意：区块级版本闸门在这里只影响单个区块，不会让整份配置作废——
   * 配置里有一个区块版本不匹配，其余区块照常生效。
   */
  private parseConfig(text: string): RemoteConfigData | null {
    let rawObj: Object
    try {
      rawObj = JSON.parse(text) as Object
    } catch (err) {
      logw('parse remote config JSON failed: ' + String(err))
      return null
    }
    if (!isObjectRecord(rawObj)) {
      logw('remote config root is not an object')
      return null
    }
    const root: Record<string, Object> = rawObj as Record<string, Object>
    const def: RemoteConfigData = buildDefaultConfig()

    const configVersion: number = clampInt(root['configVersion'], def.configVersion, 0, 999999999)
    const ttlSeconds: number = clampInt(root['ttlSeconds'], def.ttlSeconds, 30, 86400)

    // 区块级版本闸门（见文件头）：区间外 = 该功能对本版本关闭，实现灰度放量 / 下线隐藏。
    // 纯参数区块（app / community / feedback）没有入口可藏，区间外只能回退编译期默认。
    // 两个数组分开记，日志里才能一眼分清"功能被关"和"参数没用上"。
    const off: Array<string> = []
    const ignored: Array<string> = []
    const communitySec: Record<string, Object> | null =
      this.sectionOf(root['community'], 'community', ignored)
    const feedbackSec: Record<string, Object> | null =
      this.sectionOf(root['feedback'], 'feedback', ignored)
    const updateSec: Record<string, Object> | null =
      this.sectionOf(root['update'], 'update', off, offBlock('baseUrl', ''))
    const shotSec: Record<string, Object> | null =
      this.sectionOf(root['shot'], 'shot', off, offBlock('enabled', false))
    const analyticsSec: Record<string, Object> | null =
      this.sectionOf(root['analytics'], 'analytics', off)
    const permitSec: Record<string, Object> | null =
      this.sectionOf(root['permit'], 'permit', off, offBlock('enabled', false))
    const rewardSec: Record<string, Object> | null =
      this.sectionOf(root['reward'], 'reward', off, offBlock('enabled', false))
    const noticeSec: Record<string, Object> | null =
      this.sectionOf(root['notice'], 'notice', off, offBlock('enabled', false))
    if (off.length > 0) {
      logi('sections off for version ' + this.appVersionCode + ': ' + off.join(','))
    }
    if (ignored.length > 0) {
      logi('sections ignored (params only) for version ' + this.appVersionCode + ': '
        + ignored.join(','))
    }

    const updateBaseUrl: string = updateSec !== null
      ? readBaseUrl(updateSec.baseUrl, def.update.baseUrl)
      : def.update.baseUrl

    // 实景图默认复用数据服务的域名，除非在区块里显式覆盖。
    //
    // 继承源刻意不用 updateBaseUrl：update 因版本区间不覆盖而被关闭时会置成空串，
    // 那是"停掉点位数据更新"，不该连带把域名抹掉、把实景图一起关掉。
    // 空串一律回退编译期常量，要关就在各自区块写 enabled。
    const inheritBaseUrl: string = updateBaseUrl !== '' ? updateBaseUrl : def.update.baseUrl
    const shotBaseUrl: string = shotSec !== null
      ? readBaseUrl(shotSec.baseUrl, inheritBaseUrl)
      : inheritBaseUrl

    const legacyNotice: RemoteNoticeConfig = {
      enabled: noticeSec !== null ? readBool(noticeSec.enabled, false) : false,
      id: noticeSec !== null ? readString(noticeSec.id, '', 64) : '',
      title: noticeSec !== null ? readString(noticeSec.title, '', 80) : '',
      content: noticeSec !== null ? readString(noticeSec.content, '', 500) : '',
      beginTime: noticeSec !== null ? readString(noticeSec.beginTime, '', 40) : '',
      endTime: noticeSec !== null ? readString(noticeSec.endTime, '', 40) : ''
    }
    // 【必须用索引访问】Record 的点访问在 ArkTS 里对该键曾实测返回 undefined
    // （root.permit === undefined 导致整个 permit 区块被当成缺失、版本闸门从未生效；
    //  root.configVersion 也读到 0。所有配置区块与顶层字段统一走索引访问）
    // （root.notices === undefined，而 root['notices'] 能拿到数组），数组字段统一走索引。
    let notices: Array<RemoteNoticeConfig> = readNotices(root['notices'], def.notices)
    // 【旧协议降级】notices 缺失或解析为空时退回单条 notice：
    // 运维只填了旧字段、或 notices 写错时，新版也能和老版一样看到公告。
    // notice 受版本闸门约束，区间外时 enabled 已被置为 false，不会误显。
    if (notices.length === 0 && legacyNotice.enabled && legacyNotice.id !== ''
      && (legacyNotice.title !== '' || legacyNotice.content !== '')) {
      notices = [legacyNotice]
    }

    return {
      configVersion: configVersion,
      analytics: { enabled: analyticsSec !== null && analyticsSec['enabled'] === true },
      ttlSeconds: ttlSeconds,
      community: {
        qqGroupNumber: communitySec !== null
          ? readString(communitySec.qqGroupNumber, def.community.qqGroupNumber, 32)
          : def.community.qqGroupNumber,
        notes: communitySec !== null
          ? readStringArray(communitySec['notes'], def.community.notes, 8, 200)
          : def.community.notes
      },
      feedback: {
        email: feedbackSec !== null
          ? readNonEmptyString(feedbackSec.email, def.feedback.email, 100)
          : def.feedback.email,
        subjectPrefix: feedbackSec !== null
          ? readNonEmptyString(feedbackSec.subjectPrefix, def.feedback.subjectPrefix, 24)
          : def.feedback.subjectPrefix,
        descMax: feedbackSec !== null
          ? clampInt(feedbackSec.descMax, def.feedback.descMax, 50, 2000)
          : def.feedback.descMax,
        types: feedbackSec !== null
          ? readFeedbackTypes(feedbackSec['types'], def.feedback.types)
          : def.feedback.types
      },
      update: {
        baseUrl: updateBaseUrl,
        checkTimeoutMs: updateSec !== null
          ? clampInt(updateSec.checkTimeoutMs, def.update.checkTimeoutMs, 1000, 30000)
          : def.update.checkTimeoutMs,
        downloadTimeoutMs: updateSec !== null
          ? clampInt(updateSec.downloadTimeoutMs, def.update.downloadTimeoutMs, 5000, 120000)
          : def.update.downloadTimeoutMs,
        allowCellular: updateSec !== null
          ? readBool(updateSec.allowCellular, def.update.allowCellular)
          : def.update.allowCellular
      },
      shot: {
        enabled: shotSec !== null
          ? readBool(shotSec.enabled, shotBaseUrl !== '')
          : (shotBaseUrl !== ''),
        baseUrl: shotBaseUrl,
        timeoutMs: shotSec !== null
          ? clampInt(shotSec.timeoutMs, def.shot.timeoutMs, 1000, 60000)
          : def.shot.timeoutMs,
        cacheMaxCount: shotSec !== null
          ? clampInt(shotSec.cacheMaxCount, def.shot.cacheMaxCount, 20, 1000)
          : def.shot.cacheMaxCount,
        ttlMs: shotSec !== null
          ? clampInt(shotSec.ttlMs, def.shot.ttlMs, 60000, 30 * 24 * 60 * 60 * 1000)
          : def.shot.ttlMs
      },
      permit: {
        enabled: permitSec !== null
          ? readBool(permitSec['enabled'], def.permit.enabled)
          : def.permit.enabled,
        historyEnabled: permitSec !== null ? readBool(permitSec['historyEnabled'], true) : true,
        historyFilterEnabled: permitSec !== null ? readBool(permitSec['historyFilterEnabled'], false) : false
      },
      reward: {
        enabled: rewardSec !== null
          ? readBool(rewardSec.enabled, def.reward.enabled)
          : def.reward.enabled
      },
      notice: legacyNotice,
      notices: notices
    }
  }
}

export const remoteConfigService: RemoteConfigService = new RemoteConfigService()
