/**
 * 京行 - 路线规划历史
 *
 * 记录用户每一次路线规划的结果（终点 + 起终点标签 + 成败 + 结果摘要），供面板里一键重算。
 * 与 SearchHistoryService / FavoriteService 同一套 Preferences 模式：
 * 初始化失败不抛异常，返回空列表，绝不因为历史存不下来影响主流程。
 *
 * 【一条记录 = 一次规划，成功失败都记】历史的真正价值是"我上次想去哪、那次成不成"，
 * 不是"哪次算成功了"。难绕的区域往往正是用户反复要去的，只记成功会让列表在这些场景里
 * 永远是空的，也看不出"我为这个终点试过三次"。所以按终点合并、同坐标只留最新一条的做法
 * 已经废掉：点一次规划就多一行，成败由 ok + summary 如实标注。
 *
 * 【key 由 record() 生成，外部不要传】一次规划一个标识（终点指纹 + 时间戳 + 序号）。
 * 任何"按终点合并"的写法都会把多次尝试压成一条，别再引回来。
 */

import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0001
const TAG: string = 'RouteHistoryService'

/** 存储库名称（与搜索历史、收藏分开，互不影响） */
const STORE_NAME: string = 'jingxing_route_history'
const KEY_ITEMS: string = 'items'
/** 最多保留多少条：一次规划一行，迭代一次难绕的终点就要占好几行，所以给宽一点 */
const MAX_ITEMS: number = 50

/** attemptKey 的序号部分：同一毫秒内连记两条也不会撞 key */
let attemptSeq: number = 0

/**
 * 跨页"重算这条路线"请求的 AppStorage 槽位名。
 * 历史页/收藏页写入，地图页 @StorageProp + @Watch 消费（与 pendingFocusFavorite 同一套机制）。
 */
export const PENDING_ROUTE_REPLAN: string = 'pendingRouteReplan'

/** 跨页重算请求的载荷（只带终点，起点每次按当前规则重取） */
export interface RouteReplanRequest {
  destName: string
  destLat: number
  destLng: number
  destCoord: string
  /** 起点说明（展示用） */
  originLabel?: string
  /** 手改起点的坐标：有值就按它出发，没有就按当前定位 */
  originLat?: number
  originLng?: number
  /** 上次规划用的手动途经点：有值就原样恢复，让"找到的走法"能一次复现 */
  viaWaypoints?: Array<RouteWaypoint>
}

/**
 * 手动途经点（存储用）。
 * 与 mapCommon.LatLng 同形，但不引 MapKit——存储层只认这两个数。
 */
export interface RouteWaypoint {
  latitude: number
  longitude: number
}

/** 一条路线规划记录（= 一次规划，不论成败） */
export interface RouteHistoryItem {
  /**
   * 记录标识：一条 = 一次规划。
   * 由 record() 生成，调用方不用传；读盘时缺失或撞车会重新生成。
   */
  key?: string
  /** 终点名（展示用） */
  destName: string
  destLat: number
  destLng: number
  /** 终点坐标系（'WGS84' / 'GCJ02'）：重算时要按原样对齐，不能假定 */
  destCoord: string
  /** 起点说明（"当前位置" / "指定起点"） */
  originLabel: string
  /**
   * 手改起点的坐标（底图坐标系）。
   * 只有用户手动改过起点才有值；"当前位置"出发时留空，重算时按当时的定位重取
   * （存下来的旧"当前位置"下次打开就过期了，反而是错的）。
   */
  originLat?: number
  originLng?: number
  /** 结果摘要（"1小时4分 · 24.6公里 · 途经 3 处" / "规避失败（…）：仍有 2 处…"） */
  summary: string
  /**
   * 本次是否交付了干净路线。
   * 成败不能靠解析 summary 文案判断（文案会改），单独存一个布尔。
   */
  ok: boolean
  distanceMeters: number
  durationSeconds: number
  /** 交付路线剩余在拍点位数（失败时就是没避开的处数） */
  cameraCount: number
  /**
   * 上次规划用的手动途经点（用户长按添加）。
   *
   * 【为什么值得存】默认算路的目标函数里没有"避开执法点位"，所以能规避的那条路
   * 对它永远是劣解，它不会主动提；用户手动加的这几个点是把可行域改掉，
   * 一次就能算出那条路。这几个点就是**用户验证过的解**，存下来下次直接复现，
   * 不用再找一遍。没有途经点时留空。
   */
  viaWaypoints?: Array<RouteWaypoint>
  /** 规划时间戳（毫秒） */
  plannedAt: number
}

export class RouteHistoryService {
  private store: preferences.Preferences | null = null
  private items: RouteHistoryItem[] = []
  /** init 的共享 Promise：写操作 await 它，避免初始化期间写入被旧快照覆盖 */
  private ready: Promise<void> | null = null
  /** 串行写队列：所有变更依次执行，快照按调用顺序生成落盘 */
  private queue: Promise<void> = Promise.resolve()

  /** 初始化并载入磁盘数据。必须在使用前调用一次；重复调用复用同一 Promise。 */
  init(context: common.Context): Promise<void> {
    if (this.ready !== null) {
      return this.ready
    }
    const task: Promise<void> = this.loadFromDisk(context)
    this.ready = task
    task.catch((): void => {
      if (this.ready === task) {
        this.ready = null
        this.store = null
      }
    })
    return task
  }

  private async loadFromDisk(context: common.Context): Promise<void> {
    try {
      this.store = await preferences.getPreferences(context, STORE_NAME)
      const raw: string = await this.store.get(KEY_ITEMS, '[]') as string
      const parsed: RouteHistoryItem[] = JSON.parse(raw) as RouteHistoryItem[]
      this.items = Array.isArray(parsed) ? this.sanitize(parsed) : []
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to init route history: %{public}s', JSON.stringify(err))
      this.items = []
      this.store = null
      throw new Error(String(err))
    }
  }

  /** 全部历史，按规划时间倒序 */
  list(): RouteHistoryItem[] {
    return this.items.slice().sort(
      (a: RouteHistoryItem, b: RouteHistoryItem) => b.plannedAt - a.plannedAt)
  }

  count(): number {
    return this.items.length
  }

  /**
   * 记一次规划（成功、失败都记）。
   *
   * 【一条 = 一次】不做按终点合并：同一个终点试了三次，列表就该有三行，
   * 用户要能看出"第几次换了个走法才成"。key 在这里生成，外部传什么都不认。
   * 终点坐标非法时直接忽略——这种记录重算时没法用。
   */
  async record(item: RouteHistoryItem): Promise<boolean> {
    if (!Number.isFinite(item.destLat) || !Number.isFinite(item.destLng)) {
      return false
    }
    return await this.enqueue((): boolean => {
      item.key = RouteHistoryService.attemptKey(item.destLat, item.destLng, item.plannedAt)
      const next: RouteHistoryItem[] = [item].concat(this.items)
      this.items = next.length > MAX_ITEMS ? next.slice(0, MAX_ITEMS) : next
      return true
    })
  }

  /** 删除单条 */
  async remove(key: string): Promise<boolean> {
    return await this.enqueue((): boolean => {
      const next: RouteHistoryItem[] = this.items.filter(
        (it: RouteHistoryItem) => it.key !== key)
      if (next.length === this.items.length) {
        return false
      }
      this.items = next
      return true
    })
  }

  /** 清空全部 */
  async clear(): Promise<boolean> {
    return await this.enqueue((): boolean => {
      if (this.items.length === 0) {
        return false
      }
      this.items = []
      return true
    })
  }

  /**
   * 串行执行一次"改内存 + 落盘"：先等 init 完成，再挂到上一次变更之后，
   * 任何时刻只有一个 persist 在跑，杜绝并发写互相覆盖。
   */
  private async enqueue(mutate: () => boolean): Promise<boolean> {
    if (this.ready !== null) {
      await this.ready
    }
    let saved: boolean = true
    const task: Promise<void> = this.queue.then(async (): Promise<void> => {
      const previous: RouteHistoryItem[] = this.items
      if (!mutate()) {
        return
      }
      saved = await this.persist()
      if (!saved) {
        // 队列内尚未执行后续写操作，失败可安全回滚，UI 不会把未落盘变更当成功
        this.items = previous
      }
    })
    this.queue = task.catch((): void => {})
    await task
    return saved
  }

  private async persist(): Promise<boolean> {
    if (this.store === null) {
      return false
    }
    try {
      await this.store.put(KEY_ITEMS, JSON.stringify(this.items))
      await this.store.flush()
      return true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to persist route history: %{public}s', JSON.stringify(err))
      return false
    }
  }

  /** 读盘数据可能被改坏（手工改文件、版本升级），逐条校验字段类型 */
  private sanitize(raw: RouteHistoryItem[]): RouteHistoryItem[] {
    const out: RouteHistoryItem[] = []
    const seen: Set<string> = new Set<string>()
    for (let i = 0; i < raw.length; i++) {
      const it: RouteHistoryItem = raw[i]
      if (it === undefined || it === null) {
        continue
      }
      if (typeof it.destLat !== 'number' || typeof it.destLng !== 'number'
        || !Number.isFinite(it.destLat) || !Number.isFinite(it.destLng)) {
        continue
      }
      const name: string = typeof it.destName === 'string' && it.destName.length > 0
        ? it.destName : '未命名地点'
      const plannedAt: number = typeof it.plannedAt === 'number' ? it.plannedAt : 0
      // key 缺失或撞车都重新生成：一条记录代表一次规划，不能因为 key 相同被后来的删掉
      let key: string = typeof it.key === 'string' ? it.key : ''
      if (key.length === 0 || seen.has(key)) {
        key = RouteHistoryService.attemptKey(it.destLat, it.destLng, plannedAt)
      }
      seen.add(key)
      out.push({
        key: key,
        destName: name,
        destLat: it.destLat,
        destLng: it.destLng,
        destCoord: typeof it.destCoord === 'string' && it.destCoord.length > 0
          ? it.destCoord : 'GCJ02',
        originLabel: typeof it.originLabel === 'string' ? it.originLabel : '',
        originLat: typeof it.originLat === 'number' && Number.isFinite(it.originLat)
          ? it.originLat : undefined,
        originLng: typeof it.originLng === 'number' && Number.isFinite(it.originLng)
          ? it.originLng : undefined,
        summary: typeof it.summary === 'string' ? it.summary : '',
        // 老数据没有 ok 字段（那一版成败只写在摘要文案里），只能按文案判一次
        ok: typeof it.ok === 'boolean' ? it.ok : RouteHistoryService.inferOk(
          typeof it.summary === 'string' ? it.summary : ''),
        distanceMeters: typeof it.distanceMeters === 'number' ? it.distanceMeters : 0,
        durationSeconds: typeof it.durationSeconds === 'number' ? it.durationSeconds : 0,
        cameraCount: typeof it.cameraCount === 'number' ? it.cameraCount : 0,
        viaWaypoints: RouteHistoryService.sanitizeWaypoints(it.viaWaypoints),
        plannedAt: plannedAt
      })
      if (out.length >= MAX_ITEMS) {
        break
      }
    }
    return out
  }

  /**
   * 老记录（没有 ok 字段）的成败推断：**只给兼容用，新数据一律显式存 ok**。
   * 三句失败文案都出自 MapPage 的失败分支，命中任一即视为没交付干净路线。
   */
  private static inferOk(summary: string): boolean {
    return summary.indexOf('规避失败') < 0
      && summary.indexOf('未能确认可交付') < 0
      && summary.indexOf('未经过所选途经点') < 0
  }

  /**
   * 途经点逐个校验（读盘数据不可信）。
   * 少一个点都会让"已知走法"复现成另一条路，所以宁可整组丢掉也不留半组。
   */
  private static sanitizeWaypoints(
    raw: Array<RouteWaypoint> | undefined): Array<RouteWaypoint> | undefined {
    if (raw === undefined || raw === null || !Array.isArray(raw) || raw.length === 0) {
      return undefined
    }
    const out: Array<RouteWaypoint> = []
    for (let i = 0; i < raw.length; i++) {
      const p: RouteWaypoint = raw[i]
      if (p === undefined || p === null) {
        return undefined
      }
      if (typeof p.latitude !== 'number' || typeof p.longitude !== 'number'
        || !Number.isFinite(p.latitude) || !Number.isFinite(p.longitude)) {
        return undefined
      }
      out.push({ latitude: p.latitude, longitude: p.longitude })
    }
    return out
  }

  /**
   * 一条记录的标识：终点指纹 + 时间戳 + 序号。
   * 前段保留终点是为了排查时能看出"这几行是同一个终点"，后两段保证每次都不同。
   */
  static attemptKey(lat: number, lng: number, plannedAt: number): string {
    attemptSeq = (attemptSeq + 1) % 100000
    return RouteHistoryService.keyOf(lat, lng) + '#' + plannedAt.toString(36)
      + '.' + attemptSeq.toString(36)
  }

  /** 终点指纹：坐标保留 5 位小数（约 1 米）。收藏 id 与历史记录标识都拿它当前缀 */
  static keyOf(lat: number, lng: number): string {
    return lat.toFixed(5) + ',' + lng.toFixed(5)
  }
}

export const routeHistoryService: RouteHistoryService = new RouteHistoryService()
