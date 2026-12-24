/**
 * 京行 - 收藏服务
 *
 * 使用 Preferences 做本地持久化，应用重启后收藏不丢失。
 * 所有方法都保证失败时不抛异常打断界面，返回空数据或 false。
 *
 * 【并发约束】
 * - init 未完成时所有写操作先等 ready：否则初始化后到的磁盘快照会覆盖
 *   刚写入的内存状态，重启后新收藏"丢了"。
 * - 所有变更进同一条串行队列：两个 add/remove 并发时，后到的 persist
 *   可能把先到的覆盖（旧快照最后落盘）；串行后快照按序生成，无交错。
 */

import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { FavoriteItem, FavoriteType, RouteFavoritePayload, buildFavoriteId } from '../models/FavoriteModel'
import { GeoPoint } from '../models/MapDataSource'
import { usageAnalytics, UsageAction } from './UsageAnalytics'

const DOMAIN: number = 0x0001
const TAG: string = 'FavoriteService'

/** 存储库名称 */
const STORE_NAME: string = 'jingxing_favorites'
/** 数据键名 */
const KEY_FAVORITES: string = 'items'

export class FavoriteService {
  private store: preferences.Preferences | null = null
  private items: FavoriteItem[] = []
  /** init 的共享 Promise：写操作 await 它，避免初始化期间写入被旧快照覆盖 */
  private ready: Promise<void> | null = null
  /** 串行写队列：所有变更依次执行，保证快照生成顺序与调用顺序一致 */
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
      const raw: string = await this.store.get(KEY_FAVORITES, '[]') as string
      const parsed: FavoriteItem[] = JSON.parse(raw) as FavoriteItem[]
      this.items = Array.isArray(parsed) ? parsed : []
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to init favorites: %{public}s', JSON.stringify(err))
      this.items = []
      this.store = null
      throw new Error(String(err))
    }
  }

  /** 当前全部收藏，按收藏时间倒序 */
  list(): FavoriteItem[] {
    return this.items.slice().sort((a: FavoriteItem, b: FavoriteItem) => b.createdAt - a.createdAt)
  }

  /** 是否已收藏 */
  isFavorite(type: FavoriteType, bizId: string): boolean {
    const id: string = buildFavoriteId(type, bizId)
    return this.items.some((item: FavoriteItem) => item.id === id)
  }

  /**
   * 加入收藏。返回是否成功。
   *
   * 【position 可选】v1.0.0(5) 起新增。地图页加收藏时应尽量带上点位位置，
   * 否则该收藏项在收藏页将没有「定位/路线/导航」入口（详见 FavoriteItem.position 注释）。
   */
  async add(type: FavoriteType, bizId: string, title: string, subtitle: string,
    position?: GeoPoint, route?: RouteFavoritePayload): Promise<boolean> {
    let inserted: boolean = false
    const saved = await this.enqueue((): boolean => {
      const id: string = buildFavoriteId(type, bizId)
      if (this.items.some((item: FavoriteItem) => item.id === id)) {
        return true
      }
      const item: FavoriteItem = {
        id: id,
        type: type,
        title: title,
        subtitle: subtitle,
        createdAt: Date.now()
      }
      if (position !== undefined) {
        item.position = position
      }
      if (route !== undefined) {
        item.route = route
      }
      this.items = this.items.concat([item])
      inserted = true
      return true
    })
    if (saved && inserted) {
      usageAnalytics.record(UsageAction.FAVORITE)
    }
    return saved
  }

  /** 取消收藏。返回是否成功。 */
  async remove(id: string): Promise<boolean> {
    return this.enqueue((): boolean => {
      const next: FavoriteItem[] = this.items.filter((item: FavoriteItem) => item.id !== id)
      if (next.length === this.items.length) {
        return true
      }
      this.items = next
      return true
    })
  }

  /**
   * 串行执行一次"改内存 + 落盘"。
   * 先等 init 完成，再把变更挂到上一次的后面——任何时刻只有一个
   * persist 在跑，快照按调用顺序生成，杜绝并发写互相覆盖。
   * 返回落盘结果：失败时调用方能如实提示"没存上"，而不是以为已保存。
   */
  private async enqueue(mutate: () => boolean): Promise<boolean> {
    if (this.ready !== null) {
      await this.ready
    }
    let changed: boolean = false
    let saved: boolean = true
    const task: Promise<void> = this.queue.then(async (): Promise<void> => {
      changed = mutate()
      if (changed) {
        saved = await this.persist()
      }
    })
    this.queue = task.catch((): void => {})
    await task
    return changed && saved
  }

  private async persist(): Promise<boolean> {
    if (this.store === null) {
      hilog.error(DOMAIN, TAG, '%{public}s', 'Store not initialized')
      return false
    }
    try {
      await this.store.put(KEY_FAVORITES, JSON.stringify(this.items))
      await this.store.flush()
      return true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to persist favorites: %{public}s', JSON.stringify(err))
      return false
    }
  }
}

/** 全局单例，供各页面共享同一份收藏状态 */
export const favoriteService: FavoriteService = new FavoriteService()
