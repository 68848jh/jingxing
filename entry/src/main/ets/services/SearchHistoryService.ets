/**
 * 京行 - 搜索历史服务
 *
 * 本地持久化最近搜索的关键字，供搜索框下拉面板展示。
 * 与 FavoriteService 同一套 Preferences 模式：初始化失败不抛异常，返回空列表。
 *
 * 去重规则：同一个词重复搜索只留一条，并把它提到最前面（时间刷新）。
 * 大小写和首尾空格不影响判重——"回龙观" 和 " 回龙观 " 是同一条。
 */

import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0001
const TAG: string = 'SearchHistoryService'

/** 存储库名称（与收藏分开，互不影响） */
const STORE_NAME: string = 'jingxing_search_history'
/** 数据键名 */
const KEY_ITEMS: string = 'items'
/** 最多保留多少条：太多下拉面板要滚很久，也没人会翻 */
const MAX_ITEMS: number = 20

/** 一条搜索历史 */
export interface SearchHistoryItem {
  /** 去重后的键（trim + 小写），判重用 */
  key: string
  /** 原样保留用户输入的文字，展示用 */
  text: string
  /** 最近一次搜索时间戳（毫秒） */
  searchedAt: number
}

export class SearchHistoryService {
  private store: preferences.Preferences | null = null
  private items: SearchHistoryItem[] = []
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
      const parsed: SearchHistoryItem[] = JSON.parse(raw) as SearchHistoryItem[]
      this.items = Array.isArray(parsed) ? this.sanitize(parsed) : []
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to init search history: %{public}s', JSON.stringify(err))
      this.items = []
      this.store = null
      throw new Error(String(err))
    }
  }

  /** 全部历史，按最近搜索时间倒序 */
  list(): SearchHistoryItem[] {
    return this.items.slice().sort(
      (a: SearchHistoryItem, b: SearchHistoryItem) => b.searchedAt - a.searchedAt)
  }

  /** 记录一次搜索。空词直接忽略（清空搜索框不算一次搜索）。 */
  async record(keyword: string): Promise<boolean> {
    const text: string = keyword.trim()
    if (text.length === 0) {
      return true
    }
    return await this.enqueue((): boolean => {
      const key: string = text.toLowerCase()
      const rest: SearchHistoryItem[] = this.items.filter(
        (item: SearchHistoryItem) => item.key !== key)
      const head: SearchHistoryItem = {
        key: key,
        text: text,
        searchedAt: Date.now()
      }
      const next: SearchHistoryItem[] = [head].concat(rest)
      this.items = next.length > MAX_ITEMS ? next.slice(0, MAX_ITEMS) : next
      return true
    })
  }

  /** 删除单条 */
  async remove(key: string): Promise<boolean> {
    return await this.enqueue((): boolean => {
      const next: SearchHistoryItem[] = this.items.filter(
        (item: SearchHistoryItem) => item.key !== key)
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
      const previous: SearchHistoryItem[] = this.items
      if (!mutate()) {
        return
      }
      saved = await this.persist()
      if (!saved) {
        // 队列内尚未执行后续写操作，失败可安全回滚，UI 不会把未落盘变更当成功。
        this.items = previous
      }
    })
    this.queue = task.catch((): void => {})
    await task
    return saved
  }

  /**
   * 按输入给出候选历史。
   *
   * 空输入 → 返回全部历史（按时间倒序）：点搜索框最常见的诉求就是"重复上次那个搜索"，
   * 此时不给历史等于让用户凭记忆重打一遍。
   * 有输入 → 只返回匹配项（前缀命中优先，其次包含）。
   *
   * 条数由调用方按面板可视高度截断（SearchBar.HISTORY_VISIBLE_MAX），
   * 这里不受限，否则"继续输入可筛选"的提示会算错总数。
   */
  suggest(keyword: string): SearchHistoryItem[] {
    const all: SearchHistoryItem[] = this.list()
    const kw: string = keyword.trim().toLowerCase()
    if (kw.length === 0) {
      return all
    }
    const prefix: SearchHistoryItem[] = []
    const contains: SearchHistoryItem[] = []
    for (let i = 0; i < all.length; i++) {
      if (all[i].key.indexOf(kw) === 0) {
        prefix.push(all[i])
      } else if (all[i].key.indexOf(kw) >= 0) {
        contains.push(all[i])
      }
    }
    return prefix.concat(contains)
  }

  /** 读盘数据可能被改坏（手工改文件、版本升级），逐条校验字段类型 */
  private sanitize(raw: SearchHistoryItem[]): SearchHistoryItem[] {
    const out: SearchHistoryItem[] = []
    for (let i = 0; i < raw.length; i++) {
      const it: SearchHistoryItem = raw[i]
      if (it === undefined || it === null) {
        continue
      }
      if (typeof it.text !== 'string' || it.text.trim().length === 0) {
        continue
      }
      out.push({
        key: typeof it.key === 'string' && it.key.length > 0
          ? it.key : it.text.trim().toLowerCase(),
        text: it.text.trim(),
        searchedAt: typeof it.searchedAt === 'number' && isFinite(it.searchedAt)
          ? it.searchedAt : 0
      })
    }
    return out.slice(0, MAX_ITEMS)
  }

  private async persist(): Promise<boolean> {
    if (this.store === null) {
      hilog.error(DOMAIN, TAG, '%{public}s', 'Store not initialized')
      return false
    }
    try {
      await this.store.put(KEY_ITEMS, JSON.stringify(this.items))
      await this.store.flush()
      return true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to persist search history: %{public}s', JSON.stringify(err))
      return false
    }
  }
}

/** 全局单例，供各页面共享同一份历史 */
export const searchHistoryService: SearchHistoryService = new SearchHistoryService()
