/**
 * 京行地图 - 收藏服务
 *
 * 使用 Preferences 做本地持久化，应用重启后收藏不丢失。
 * 所有方法都保证失败时不抛异常打断界面，返回空数据或 false。
 */

import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { FavoriteItem, FavoriteType, buildFavoriteId } from '../models/FavoriteModel'

const DOMAIN: number = 0x0001
const TAG: string = 'FavoriteService'

/** 存储库名称 */
const STORE_NAME: string = 'jingxing_favorites'
/** 数据键名 */
const KEY_FAVORITES: string = 'items'

export class FavoriteService {
  private store: preferences.Preferences | null = null
  private items: FavoriteItem[] = []

  /** 初始化并载入磁盘数据。必须在使用前调用一次。 */
  async init(context: common.Context): Promise<void> {
    try {
      this.store = await preferences.getPreferences(context, STORE_NAME)
      const raw: string = await this.store.get(KEY_FAVORITES, '[]') as string
      const parsed: FavoriteItem[] = JSON.parse(raw) as FavoriteItem[]
      this.items = Array.isArray(parsed) ? parsed : []
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to init favorites: %{public}s', JSON.stringify(err))
      this.items = []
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

  /** 加入收藏。返回是否成功。 */
  async add(type: FavoriteType, bizId: string, title: string, subtitle: string): Promise<boolean> {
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
    this.items = this.items.concat([item])
    return this.persist()
  }

  /** 取消收藏。返回是否成功。 */
  async remove(id: string): Promise<boolean> {
    const next: FavoriteItem[] = this.items.filter((item: FavoriteItem) => item.id !== id)
    if (next.length === this.items.length) {
      return true
    }
    this.items = next
    return this.persist()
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
