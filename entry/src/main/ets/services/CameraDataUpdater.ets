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
import {
  ALLOW_CELLULAR_DOWNLOAD,
  CAMERA_DATA_BASE_URL,
  CHECK_TIMEOUT_MS,
  DOWNLOAD_TIMEOUT_MS
} from '../config/UpdateConfig'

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

/** 服务端 latest.json 结构 */
interface LatestMeta {
  version: number
  count: number
  size: number
  sha256: string
  url: string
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

  static skipped(reason: string): CameraUpdateResult {
    const r: CameraUpdateResult = new CameraUpdateResult()
    r.reason = reason
    return r
  }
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
    if (CAMERA_DATA_BASE_URL === '') {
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

    if (meta.version <= localVersion) {
      result.reason = '已是最新版本'
      return result
    }

    // 2) 网络类型检查（默认不限制，仅配置关闭移动网络下载时生效）
    if (!ALLOW_CELLULAR_DOWNLOAD && await CameraDataUpdater.isCellular()) {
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
    // 关键事件：用户反馈"数据没更新"时，先看这条有没有出现
    log.evt('data_updated', 'version=' + meta.version + ' count=' + count)
    return result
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
    const url: string = this.resolveUrl('latest.json')
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: CHECK_TIMEOUT_MS,
        readTimeout: CHECK_TIMEOUT_MS,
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
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: CHECK_TIMEOUT_MS,
        readTimeout: DOWNLOAD_TIMEOUT_MS,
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
    const base: string = CAMERA_DATA_BASE_URL.endsWith('/')
      ? CAMERA_DATA_BASE_URL.substring(0, CAMERA_DATA_BASE_URL.length - 1)
      : CAMERA_DATA_BASE_URL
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
