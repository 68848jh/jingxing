/**
 * 京行 - 点位数据更新
 *
 * 每次冷启动查一次：比对服务端 latest.json 的版本号，比本地新才下载全量数据，
 * 校验通过后替换沙箱文件，由调用方触发地图重画。
 *
 * 【为什么不做定时/回前台触发】点位订正不是实时业务，一天最多改几次；
 * 每次打开 App 拿一次已经够用，想立刻看效果就走设置页的手动检查。
 * 常驻定时器要后台权限还费电，回前台触发则会让每次切应用都问一次服务器。
 *
 * 【失败策略】全程静默：任何一步失败都保留旧数据继续用，不弹窗、不阻断首屏。
 * 只有"确实换成了新数据"才返回 updated=true。
 */

import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { fileIo } from '@kit.CoreFileKit'
import { http, connection } from '@kit.NetworkKit'
import { preferences } from '@kit.ArkData'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { makeLogger } from '../utils/AppLog'
import { remoteConfigService } from './RemoteConfigService'

const log = makeLogger('CameraDataUpdater')

const STORE_NAME: string = 'camera_data_update'
const KEY_VERSION: string = 'version'
const KEY_COUNT: string = 'count'
const KEY_SHA256: string = 'sha256'

/** 与 CameraJsonService 保持一致的落盘位置 */
const DATA_DIR: string = 'camera_data'
const DATA_NAME: string = 'cameras.json'
const TMP_NAME: string = 'cameras.json.tmp'
const PREV_NAME: string = 'cameras.prev.json'

/** 增量名单最多收集多少条：够用户翻完整名单，又不至于把 AppStorage 撑大 */
const ADDED_NAMES_MAX: number = 200

/** 服务端 latest.json 结构 */
interface LatestMeta {
  version: number
  count: number
  size: number
  sha256: string
  url: string
}

/** 算增量时只需要经纬度和路名，其余字段不读 */
interface RawPointLite {
  lat?: number
  lng?: number
  roadName?: string
}

/** 更新名单项：坐标稳定键负责定位，路名仅用于展示。 */
export interface CameraAddedPoint {
  pointKey: string
  name: string
}

/** 一次更新的增量结果。 */
interface PointDiff {
  points: CameraAddedPoint[]
  /** 新增点位数 */
  added: number
  /** 消失点位数 */
  removed: number
  /** 新增点位路名（最多 ADDED_NAMES_MAX 条） */
  names: string[]
}

/** 一次检查的结果 */
export class CameraUpdateResult {
  /** 今天是否真的发了检查（false = 已检查过 / 未配置 / 并发合并） */
  checked: boolean = false
  /** 是否下载并替换了数据（true 时调用方需要重画地图） */
  updated: boolean = false
  /** 当前生效的版本号 */
  version: number = 0
  /** 当前生效的点位数 */
  count: number = 0
  /** 未更新/未检查的原因，只用于日志排查 */
  reason: string = ''
  /** 本次更新新增的点位数（按坐标稳定键比对上一版） */
  addedCount: number = 0
  /** 本次更新消失的点位数 */
  removedCount: number = 0
  /** 新增点位的路名，供界面列完整名单（上限 ADDED_NAMES_MAX 条） */
  addedNames: string[] = []
  addedPoints: CameraAddedPoint[] = []
  /**
   * 首次安装后的第一次同步。
   * 用户从未见过"旧数据"，此时与内置基线的差异不是"更新"，不弹"已更新"提示。
   */
  firstSync: boolean = false

  static skipped(reason: string): CameraUpdateResult {
    const r: CameraUpdateResult = new CameraUpdateResult()
    r.reason = reason
    return r
  }
}

/**
 * 启动提示卡要展示的更新内容。
 * Index 检查完写进 AppStorage，地图页的提示卡读出来渲染——
 * 两页之间没有直接引用，走和 cameraDataVersion 同一套跨页通信。
 */
export interface CameraUpdateNotice {
  points?: CameraAddedPoint[]
  added: number
  removed: number
  names: string[]
}

/** AppStorage 键：更新结果 JSON（空串 = 本次没有新增，不需要提示） */
export const NOTICE_KEY: string = 'cameraUpdateNotice'
/** AppStorage 键：检查是否还在进行（true 时提示卡先等一会儿，避免先弹半张卡） */
export const NOTICE_PENDING_KEY: string = 'cameraUpdatePending'

/**
 * 把"新增了哪些点位"翻成一句人话，如「新增 3 个点位（望京北路…、…） 等」。
 * 没有新增返回空串，调用方据此决定要不要提这句。
 * 放这里而不是各页面各写一份：设置页手动检查和启动自动检查必须说同一句话。
 */
export function describeAddedPoints(result: CameraUpdateResult): string {
  if (result.addedCount <= 0) {
    return ''
  }
  if (result.addedNames.length === 0) {
    return '新增 ' + result.addedCount + ' 个点位'
  }
  // 一句话里只点名前 3 个，剩下的用"等"带过——名单全量在 addedNames 里，给列表用
  const head: string[] = result.addedNames.length > 3
    ? result.addedNames.slice(0, 3)
    : result.addedNames
  const tail: string = result.addedCount > head.length ? ' 等' : ''
  return '新增 ' + result.addedCount + ' 个点位（' + head.join('、') + tail + '）'
}

export class CameraDataUpdater {
  private ctx: common.Context | null = null
  private store: preferences.Preferences | null = null
  /** 并发合并：首屏和前台回调同时触发时只跑一次 */
  private running: Promise<CameraUpdateResult> | null = null

  init(ctx: common.Context): void {
    this.ctx = ctx
  }

  /**
   * 检查一次。冷启动与设置页手动检查都调这个。
   * 永不抛异常。
   */
  async check(): Promise<CameraUpdateResult> {
    const pending: Promise<CameraUpdateResult> | null = this.running
    if (pending !== null) {
      return pending
    }
    const task: Promise<CameraUpdateResult> = this.doCheck()
    this.running = task
    try {
      return await task
    } catch (err) {
      // 兜底：Preferences 读写等调用可能抛异常，绝不能让它冒到启动流程里
      log.e('data check unexpected: ' + String(err))
      return CameraUpdateResult.skipped('未预期错误')
    } finally {
      if (this.running === task) {
        this.running = null
      }
    }
  }

  /** 当前生效版本号（未更新过返回 0，表示用的内置基线） */
  getVersion(): number {
    const store: preferences.Preferences | null = this.store
    if (store === null) {
      return 0
    }
    return store.getSync(KEY_VERSION, 0) as number
  }

  private async doCheck(): Promise<CameraUpdateResult> {
    const updateCfg = remoteConfigService.get().update
    if (updateCfg.baseUrl === '') {
      return CameraUpdateResult.skipped('数据服务地址未配置')
    }
    const ctx: common.Context | null = this.ctx
    if (ctx === null) {
      return CameraUpdateResult.skipped('未初始化')
    }
    const store: preferences.Preferences | null = await this.getStore(ctx)
    if (store === null) {
      return CameraUpdateResult.skipped('Preferences 不可用')
    }

    // 1) 拉版本清单
    const meta: LatestMeta | null = await this.fetchLatest()
    if (meta === null) {
      return CameraUpdateResult.skipped('拉取版本清单失败')
    }

    const localVersion: number = store.getSync(KEY_VERSION, 0) as number
    const result: CameraUpdateResult = new CameraUpdateResult()
    result.checked = true
    result.version = localVersion
    result.count = store.getSync(KEY_COUNT, 0) as number
    // 从未记录过版本 = 首次安装后的第一次同步：差异只是"基线 vs 服务端"，
    // 不是用户感知的"更新"，调用方据此不弹"点位数据已更新"
    result.firstSync = localVersion === 0

    if (meta.version <= localVersion) {
      result.reason = '已是最新版本'
      return result
    }

    // 2) 网络类型检查（默认不限制，仅配置关闭移动网络下载时生效）
    if (!updateCfg.allowCellular && await CameraDataUpdater.isCellular()) {
      result.reason = '当前为移动网络，按配置跳过下载'
      return result
    }

    // 3) 下载全量
    const data: ArrayBuffer | null = await this.download(this.resolveUrl(meta.url))
    if (data === null) {
      result.reason = '下载数据失败'
      return result
    }

    // 4) 三重校验：大小 → 摘要 → 条数。
    //    任何一项不符都当作下载损坏，绝不让坏数据落地——
    //    落地后下次启动会读它，等于全量用户地图空白。
    if (meta.size > 0 && data.byteLength !== meta.size) {
      log.e('size mismatch: got ' + data.byteLength + ', expect ' + meta.size)
      result.reason = '大小校验失败'
      return result
    }
    const digest: string | null = await CameraDataUpdater.sha256(data)
    if (digest === null) {
      // 部分设备没有加密能力（createMd 在低端机上不可用）。
      // 算不出摘要不等于数据坏了，降级为"跳过摘要校验"，
      // 仍靠大小 + 条数把关，否则这些设备永远收不到更新。
      log.w('sha256 unavailable on this device, fallback to size+count check')
    } else if (digest !== meta.sha256.toLowerCase()) {
      log.e('sha256 mismatch: got ' + digest + ', expect ' + meta.sha256)
      result.reason = '摘要校验失败'
      return result
    }
    const count: number = CameraDataUpdater.countPoints(data)
    if (count < 0) {
      result.reason = '数据解析失败'
      return result
    }
    if (meta.count > 0 && count !== meta.count) {
      log.e('count mismatch: got ' + count + ', expect ' + meta.count)
      result.reason = '条数校验失败'
      return result
    }

    // 5) 落盘（临时文件 + rename，写坏也不会毁掉旧数据）
    // 首次同步且与内置基线字节一致：包内就是这份数据，不必重复写盘、不必重画，
    // 只登记版本号，下次启动直接走"已是最新版本"分支。
    if (result.firstSync && digest !== null) {
      const baseSha: string | null = await CameraDataUpdater.baselineSha256(ctx)
      if (baseSha !== null && baseSha === digest) {
        try {
          await store.put(KEY_VERSION, meta.version)
          await store.put(KEY_COUNT, count)
          await store.put(KEY_SHA256, meta.sha256)
          await store.flush()
        } catch (err) {
          log.w('persist baseline version failed: ' + String(err))
        }
        result.version = meta.version
        result.count = count
        result.reason = '与内置基线一致，仅登记版本'
        log.evt('data_baseline_match', 'version=' + meta.version + ' count=' + count)
        return result
      }
    }
    if (!this.writeAtomic(ctx, data)) {
      result.reason = '写入失败'
      return result
    }

    try {
      await store.put(KEY_VERSION, meta.version)
      await store.put(KEY_COUNT, count)
      await store.put(KEY_SHA256, meta.sha256)
      await store.flush()
    } catch (err) {
      // 数据已经落盘，只是版本号没记住：下次启动会重复下载一次，不影响正确性。
      // 不能因为写状态失败就丢掉已经校验通过的更新。
      log.w('persist update state failed: ' + String(err))
    }

    result.updated = true
    result.version = meta.version
    result.count = count
    result.reason = '已更新'

    // 6) 算增量：让用户知道"这次多了哪些点位"，而不是只说一句"已更新"。
    //    writeAtomic 已把旧数据留成 cameras.prev.json，直接拿它比对即可。
    const diff: PointDiff | null = CameraDataUpdater.diffAgainstPrev(ctx, data)
    if (diff !== null) {
      result.addedCount = diff.added
      result.removedCount = diff.removed
      result.addedNames = diff.names
      result.addedPoints = diff.points
    }

    // 关键事件：用户反馈"数据没更新"时，先看这条有没有出现
    log.evt('data_updated', 'version=' + meta.version + ' count=' + count
      + ' added=' + result.addedCount + ' removed=' + result.removedCount)
    return result
  }

  /**
   * 比对上一版，算出新增/消失的点位。
   *
   * 【身份用坐标不用 id】id 是抓取脚本每次重抓重新编的，一更新就全变；
   * 坐标 6 位小数才是稳定键（与服务端 stable_key、实景图、评论同一口径）。
   * 这里只为了"告诉用户多了哪几个"，宁可漏判也不要误报，所以任一侧解析失败
   * 就整体返回 null，界面回退成原来的"已更新"文案。
   */
  private static diffAgainstPrev(ctx: common.Context, data: ArrayBuffer): PointDiff | null {
    try {
      const prevText: string | null = CameraDataUpdater.readPrevText(ctx)
      if (prevText === null) {
        return null
      }
      const prevKeys: Map<string, boolean> | null = CameraDataUpdater.keysOf(prevText)
      const nextText: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(data))
      const nextPoints: Map<string, string> | null = CameraDataUpdater.pointsOf(nextText)
      if (prevKeys === null || nextPoints === null) {
        return null
      }
      const names: string[] = []
      const points: CameraAddedPoint[] = []
      let added: number = 0
      nextPoints.forEach((name: string, key: string) => {
        if (!prevKeys.has(key)) {
          added += 1
          // 存"全部"给用户翻，不再是前 3 条：卡片里能展开看完整名单。
          // 封顶 200 条——单次更新到这个量级已经远超正常，再多只会把 AppStorage 撑大。
          if (names.length < ADDED_NAMES_MAX) {
            const label: string = name.length > 0 ? name : '未命名摄像头'
            names.push(label)
            points.push({ pointKey: key, name: label })
          }
        }
      })
      let removed: number = 0
      prevKeys.forEach((_v: boolean, key: string) => {
        if (!nextPoints.has(key)) {
          removed += 1
        }
      })
      const out: PointDiff = { added: added, removed: removed, names: names, points: points }
      return out
    } catch (err) {
      log.w('diff against prev failed: ' + String(err))
      return null
    }
  }

  /**
   * 读"上一版"数据：优先沙箱里的 cameras.prev.json，没有就回退包内基线。
   *
   * 【为什么要回退基线】装机后第一次收到更新时沙箱里还没有 cameras.prev.json，
   * 若直接放弃，用户看到的仍是"已更新"三个字，而这一次恰恰是新增最多的一次。
   * 基线就是安装包里那份 rawfile，拿它当"上一版"语义是对的。
   */
  private static readPrevText(ctx: common.Context): string | null {
    const prevPath: string = ctx.filesDir + '/' + DATA_DIR + '/' + PREV_NAME
    try {
      if (fileIo.accessSync(prevPath)) {
        const stat: fileIo.Stat = fileIo.statSync(prevPath)
        if (stat.size > 0) {
          const file: fileIo.File = fileIo.openSync(prevPath, fileIo.OpenMode.READ_ONLY)
          try {
            const buf: ArrayBuffer = new ArrayBuffer(stat.size)
            const readLen: number = fileIo.readSync(file.fd, buf)
            return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf, 0, readLen))
          } finally {
            fileIo.closeSync(file)
          }
        }
      }
    } catch (err) {
      log.w('read prev failed: ' + String(err))
    }
    try {
      const raw: Uint8Array = ctx.resourceManager.getRawFileContentSync(DATA_NAME)
      return util.TextDecoder.create('utf-8').decodeToString(raw)
    } catch (err) {
      log.w('read baseline rawfile failed: ' + String(err))
      return null
    }
  }

  /** 旧数据只需要"有哪些键"，不关心名字 */
  private static keysOf(text: string): Map<string, boolean> | null {
    try {
      const parsed: object = JSON.parse(text) as object
      if (!Array.isArray(parsed)) {
        return null
      }
      const keys: Map<string, boolean> = new Map<string, boolean>()
      const top: Object[] = parsed as Object[]
      for (let i = 0; i < top.length; i++) {
        const element: Object = top[i]
        const list: Object[] = Array.isArray(element) ? element as Object[] : [element]
        for (let j = 0; j < list.length; j++) {
          const p: RawPointLite = list[j] as RawPointLite
          if (typeof p.lat !== 'number' || typeof p.lng !== 'number'
            || !Number.isFinite(p.lat) || !Number.isFinite(p.lng)
            || p.lat < -90 || p.lat > 90 || p.lng < -180 || p.lng > 180) {
            continue
          }
          keys.set(p.lng.toFixed(6) + ',' + p.lat.toFixed(6), true)
        }
      }
      return keys
    } catch (err) {
      return null
    }
  }

  /** 新数据要"键 → 路名"，用来在提示里点名 */
  private static pointsOf(text: string): Map<string, string> | null {
    try {
      const parsed: object = JSON.parse(text) as object
      if (!Array.isArray(parsed)) {
        return null
      }
      const map: Map<string, string> = new Map<string, string>()
      const top: Object[] = parsed as Object[]
      for (let i = 0; i < top.length; i++) {
        const element: Object = top[i]
        const list: Object[] = Array.isArray(element) ? element as Object[] : [element]
        for (let j = 0; j < list.length; j++) {
          const p: RawPointLite = list[j] as RawPointLite
          if (typeof p.lat !== 'number' || typeof p.lng !== 'number'
            || !Number.isFinite(p.lat) || !Number.isFinite(p.lng)
            || p.lat < -90 || p.lat > 90 || p.lng < -180 || p.lng > 180) {
            continue
          }
          const name: string = typeof p.roadName === 'string' ? p.roadName : ''
          map.set(p.lng.toFixed(6) + ',' + p.lat.toFixed(6), name)
        }
      }
      return map
    } catch (err) {
      return null
    }
  }

  private async getStore(ctx: common.Context): Promise<preferences.Preferences | null> {
    const cached: preferences.Preferences | null = this.store
    if (cached !== null) {
      return cached
    }
    try {
      this.store = await preferences.getPreferences(ctx, STORE_NAME)
      return this.store
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.e('getPreferences failed: ' + String(e.code) + ' ' + String(e.message))
      return null
    }
  }

  /** 拉 latest.json。任何异常都折成 null */
  private async fetchLatest(): Promise<LatestMeta | null> {
    const timeoutMs: number = remoteConfigService.get().update.checkTimeoutMs
    const url: string = this.resolveUrl('latest.json')
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        // 清单必须实时，走系统缓存会一直拿到旧版本号
        usingCache: false
      })
      if (resp.responseCode !== http.ResponseCode.OK) {
        log.w('latest.json http code ' + resp.responseCode)
        return null
      }
      const body: string = typeof resp.result === 'string' ? resp.result : ''
      if (body === '') {
        return null
      }
      const meta: LatestMeta = JSON.parse(body) as LatestMeta
      if (typeof meta.version !== 'number' || !isFinite(meta.version)) {
        log.w('latest.json 缺少合法 version')
        return null
      }
      if (typeof meta.sha256 !== 'string' || meta.sha256.length !== 64) {
        log.w('latest.json 缺少合法 sha256')
        return null
      }
      if (typeof meta.url !== 'string' || meta.url === '') {
        return null
      }
      return meta
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('fetch latest failed: ' + String(e.code) + ' ' + String(e.message))
      return null
    } finally {
      request.destroy()
    }
  }

  /** 下载全量数据，返回二进制；失败返回 null */
  private async download(url: string): Promise<ArrayBuffer | null> {
    const updateCfg = remoteConfigService.get().update
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: updateCfg.checkTimeoutMs,
        readTimeout: updateCfg.downloadTimeoutMs,
        usingCache: false,
        // 【必须要求不压缩】服务端若对 cameras.json 开 gzip，客户端拿到的
        // 字节数取决于 HTTP 层是否自动解压——不解压时 byteLength 是压缩后大小，
        // 与 latest.json 里的原始大小永远对不上，每次更新都会被大小校验误杀。
        // 显式 identity 让行为确定：拿到多少字节就是文件多少字节。
        header: { 'Accept-Encoding': 'identity' }
      })
      if (resp.responseCode !== http.ResponseCode.OK) {
        log.w('cameras.json http code ' + resp.responseCode)
        return null
      }
      const body: Object = resp.result
      if (body instanceof ArrayBuffer) {
        return body as ArrayBuffer
      }
      log.w('cameras.json 返回类型不是二进制')
      return null
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('download failed: ' + String(e.code) + ' ' + String(e.message))
      return null
    } finally {
      request.destroy()
    }
  }

  /**
   * 原子写：先完整写 .tmp，fsync 后再 rename 覆盖目标。
   * 中途断电/写满只会留下一个无用的 .tmp，旧文件完好。
   * 旧文件先复制成 cameras.prev.json，便于本地回滚排查。
   */
  private writeAtomic(ctx: common.Context, data: ArrayBuffer): boolean {
    const dir: string = ctx.filesDir + '/' + DATA_DIR
    const target: string = dir + '/' + DATA_NAME
    const tmp: string = dir + '/' + TMP_NAME
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir)
      }
      const file: fileIo.File = fileIo.openSync(tmp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC)
      try {
        fileIo.writeSync(file.fd, data)
        fileIo.fsyncSync(file.fd)
      } finally {
        fileIo.closeSync(file)
      }
      if (fileIo.accessSync(target)) {
        fileIo.copyFileSync(target, dir + '/' + PREV_NAME)
      }
      fileIo.renameSync(tmp, target)
      return true
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.e('write atomic failed: ' + String(e.code) + ' ' + String(e.message))
      // 清理半截临时文件，避免下次误读
      try {
        if (fileIo.accessSync(tmp)) {
          fileIo.unlinkSync(tmp)
        }
      } catch (cleanErr) {
        log.w('clean tmp failed: ' + String(cleanErr))
      }
      return false
    }
  }

  /** meta.url 可能是相对路径（推荐）或绝对地址 */
  private resolveUrl(url: string): string {
    if (url.indexOf('http://') === 0 || url.indexOf('https://') === 0) {
      return url
    }
    const baseUrl: string = remoteConfigService.get().update.baseUrl
    const base: string = baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl
    return url.startsWith('/') ? base + url : base + '/' + url
  }

  /** 数点位条数（兼容扁平数组与批次数组）；解析失败返回 -1 */
  private static countPoints(data: ArrayBuffer): number {
    try {
      const text: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(data))
      const parsed: object = JSON.parse(text) as object
      if (!Array.isArray(parsed)) {
        return -1
      }
      const top: Object[] = parsed as Object[]
      let n: number = 0
      for (let i = 0; i < top.length; i++) {
        const el: Object = top[i]
        if (Array.isArray(el)) {
          n += (el as Object[]).length
        } else {
          n += 1
        }
      }
      return n
    } catch (err) {
      log.e('count points failed: ' + String(err))
      return -1
    }
  }

  /** 整块算 SHA256。1.6MB 一次 update 即可，不必分块 */
  /** 包内基线（rawfile）的 sha256；读不到返回 null */
  private static async baselineSha256(ctx: common.Context): Promise<string | null> {
    try {
      const raw: Uint8Array = ctx.resourceManager.getRawFileContentSync(DATA_NAME)
      const copy: ArrayBuffer = new ArrayBuffer(raw.byteLength)
      new Uint8Array(copy).set(raw)
      return await CameraDataUpdater.sha256(copy)
    } catch (err) {
      log.w('baseline sha256 failed: ' + String(err))
      return null
    }
  }

  private static async sha256(data: ArrayBuffer): Promise<string | null> {
    try {
      const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256')
      await md.update({ data: new Uint8Array(data) })
      const out: cryptoFramework.DataBlob = await md.digest()
      return CameraDataUpdater.toHex(out.data)
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.e('sha256 failed: ' + String(e.code) + ' ' + String(e.message))
      return null
    }
  }

  private static toHex(bytes: Uint8Array): string {
    let s: string = ''
    for (let i = 0; i < bytes.length; i++) {
      const h: string = bytes[i].toString(16)
      s += h.length === 1 ? '0' + h : h
    }
    return s
  }

  /** 当前是否移动网络（无网络按移动网络处理，宁可不下） */
  private static async isCellular(): Promise<boolean> {
    try {
      const net: connection.NetHandle = await connection.getDefaultNet()
      if (net.netId === 0) {
        return true
      }
      const caps: connection.NetCapabilities = await connection.getNetCapabilities(net)
      const bearers: connection.NetBearType[] = caps.bearerTypes
      for (let i = 0; i < bearers.length; i++) {
        if (bearers[i] === connection.NetBearType.BEARER_CELLULAR) {
          return true
        }
      }
      return false
    } catch (err) {
      log.w('isCellular failed: ' + String(err))
      return true
    }
  }
}

/** 全局单例 */
export const cameraDataUpdater: CameraDataUpdater = new CameraDataUpdater()
