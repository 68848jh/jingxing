/**
 * 京行 - 路线规划历史
 *
 * 记录用户最近规划过的路线（终点 + 起终点标签 + 结果摘要），供面板里一键重算。
 * 与 SearchHistoryService / FavoriteService 同一套 Preferences 模式：
 * 初始化失败不抛异常，返回空列表，绝不因为历史存不下来影响主流程。
 *
 * 【只记规划成功的】失败/降级的结果没有复用价值，记下来只会让列表变成"错误日志"。
 * 用户想重试直接重新规划即可，不需要从历史里点。
 *
 * 【去重键用终点坐标（5 位小数 ≈ 1 米）】同一个终点反复规划很常见（换起终点、
 * 切模式重算），每次记一条会把列表刷满。同坐标只保留最新一条并提到最前。
 */

import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0001
const TAG: string = 'RouteHistoryService'

/** 存储库名称（与搜索历史、收藏分开，互不影响） */
const STORE_NAME: string = 'jingxing_route_history'
const KEY_ITEMS: string = 'items'
/** 最多保留多少条：面板里要一屏能扫完，再多就得滚，反而不好找 */
const MAX_ITEMS: number = 20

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
}

/** 一条路线规划记录 */
export interface RouteHistoryItem {
  /** 去重键：终点坐标（5 位小数） */
  key: string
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
  /** 结果摘要（"1小时4分 · 24.6公里 · 途经 3 处"） */
  summary: string
  distanceMeters: number
  durationSeconds: number
  /** 交付路线剩余在拍点位数 */
  cameraCount: number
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

  /** 记录一次成功规划。终点坐标非法时直接忽略。 */
  async record(item: RouteHistoryItem): Promise<boolean> {
    if (!Number.isFinite(item.destLat) || !Number.isFinite(item.destLng)) {
      return false
    }
    return await this.enqueue((): boolean => {
      const rest: RouteHistoryItem[] = this.items.filter(
        (it: RouteHistoryItem) => it.key !== item.key)
      const next: RouteHistoryItem[] = [item].concat(rest)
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
      out.push({
        key: typeof it.key === 'string' && it.key.length > 0
          ? it.key : RouteHistoryService.keyOf(it.destLat, it.destLng),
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
        distanceMeters: typeof it.distanceMeters === 'number' ? it.distanceMeters : 0,
        durationSeconds: typeof it.durationSeconds === 'number' ? it.durationSeconds : 0,
        cameraCount: typeof it.cameraCount === 'number' ? it.cameraCount : 0,
        plannedAt: typeof it.plannedAt === 'number' ? it.plannedAt : 0
      })
      if (out.length >= MAX_ITEMS) {
        break
      }
    }
    return out
  }

  /** 去重键：终点坐标保留 5 位小数（约 1 米），同一地点不重复记 */
  static keyOf(lat: number, lng: number): string {
    return lat.toFixed(5) + ',' + lng.toFixed(5)
  }
}

export const routeHistoryService: RouteHistoryService = new RouteHistoryService()
