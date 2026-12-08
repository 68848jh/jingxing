/**
 * 京行 - 摄像头实景图片服务
 *
 * 图片由运营在云端后台上传，客户端按需下载单张到应用沙箱，之后离线可看。
 *
 * 【键是什么】文件名是「点位稳定键」pointKey（坐标 6 位小数，如
 * 116_397128_39_916527.jpg，逗号与小数点被转成下划线）。**不能用 marker id**：
 * id 是抓取脚本每次重抓重新编号的，数据一更新，已下载的图全变孤儿、
 * 缓存无限膨胀，而且永远查不到刚传的新图。
 *
 * 【为什么按需下载而不是预下载】单张约 200KB，全量点位 6000+，
 * 预下载是 1GB 级别。用户实际只看得到沿途几十个点位。
 *
 * 【为什么不存 Preferences】图片转 base64 塞进键值库，读一次全表都要反序列化，
 * 等于每次开地图都在搬几 MB 字符串。图片本来就有文件形态，直接落盘。
 *
 * 目录：<应用沙箱>/files/camera_shots/<pointKey>.jpg
 */

import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { fileIo } from '@kit.CoreFileKit'
import { http } from '@kit.NetworkKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { image } from '@kit.ImageKit'
import { SHOT_EXT, SHOT_REMOTE_DIR } from '../config/ShotConfig'
import { remoteConfigService } from './RemoteConfigService'

const DOMAIN: number = 0x0001
const TAG: string = 'CameraShotService'

/** 沙箱内子目录名 */
const SHOT_DIR: string = 'camera_shots'

/** 全屏预览长边上限（px）。约等于常见手机屏短边的 2 倍，再大肉眼无收益。 */
const PREVIEW_MAX_EDGE: number = 1440

/** 缓存清理时用的临时条目（ArkTS 不支持元组，用类承载） */
class CacheEntry {
  path: string = ''
  mtime: number = 0
}

export class CameraShotService {
  /** 沙箱 files 目录，init 后可用 */
  private filesDir: string = ''
  private ready: boolean = false
  /** 已确认过目录存在的标记，避免每次都 stat */
  private dirChecked: boolean = false
  /**
   * 本次进程内已确认"服务端没有这张图"的键。
   *
   * 【为什么需要】没有版本清单，客户端只能靠 404 判断有没有图。用户反复点开
   * 同一个没图的点位会反复发请求，既费流量也让弱网下的卡片变慢。
   * 只缓存"没有"这一种结果（有图的走本地文件），进程重启即清空，
   * 所以运营后补的图最迟下次启动就能看到。
   */
  private missing: Set<string> = new Set<string>()

  /** 初始化。必须在使用前调用一次。 */
  init(context: common.Context): void {
    try {
      this.filesDir = context.filesDir
      this.ready = this.filesDir !== ''
      hilog.info(DOMAIN, TAG, 'init ok, filesDir=%{public}s', this.filesDir)
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'init failed: %{public}s', JSON.stringify(err))
      this.ready = false
    }
  }

  /**
   * 确保本地有这张图：有就直接用，没有就下载。
   * 返回 true 表示可以解码。任何失败都返回 false，不抛异常。
   *
   * 【调用方要能接受"没有图"】网络不通、服务端还没传这张图，都是正常状态，
   * 卡片该正常弹出，只是不显示缩略图。
   */
  async ensureShot(pointKey: string): Promise<boolean> {
    if (!this.ready || pointKey === '' || !remoteConfigService.isShotEnabled()) {
      return false
    }
    if (this.missing.has(pointKey)) {
      return false
    }
    const local: boolean = this.hasShot(pointKey)
    if (local && !this.isStale(pointKey)) {
      return true
    }
    const data: ArrayBuffer | null = await this.download(pointKey)
    if (data === null) {
      if (local) {
        // 刷新失败但本地还有旧图：继续用旧的，比突然变成"暂无实景图"好
        return true
      }
      this.missing.add(pointKey)
      return false
    }
    const written: boolean = this.writeShot(pointKey, data)
    if (!written && local) {
      return true
    }
    return written
  }

  /**
   * 本地图是否已过有效期。
   *
   * 【失败按"不过期"处理】stat 抛异常时无法判断新旧，宁可继续用本地图，
   * 也不要因为一次 stat 失败就把好好的图重下一遍。
   */
  private isStale(pointKey: string): boolean {
    const path: string = this.shotPath(pointKey)
    if (path === '') {
      return true
    }
    try {
      const stat: fileIo.Stat = fileIo.statSync(path)
      // stat.mtime 单位是秒
      return Date.now() - stat.mtime * 1000 > remoteConfigService.get().shot.ttlMs
    } catch (err) {
      return false
    }
  }

  /** 该点位本地是否已有实景图 */
  hasShot(pointKey: string): boolean {
    const path: string = this.shotPath(pointKey)
    if (path === '') {
      return false
    }
    try {
      return fileIo.accessSync(path)
    } catch (err) {
      return false
    }
  }

  /** 实景图本地路径，无图或服务未就绪返回空串（Image 组件传空串即不渲染） */
  shotPath(pointKey: string): string {
    if (!this.ready || pointKey === '') {
      return ''
    }
    return this.filesDir + '/' + SHOT_DIR + '/' + this.encodeFileName(pointKey) + SHOT_EXT
  }

  /** 删除本地实景图，返回是否成功（无图也算成功） */
  async removeShot(pointKey: string): Promise<boolean> {
    const path: string = this.shotPath(pointKey)
    if (path === '') {
      return true
    }
    try {
      if (!fileIo.accessSync(path)) {
        return true
      }
      fileIo.unlinkSync(path)
      return true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'removeShot failed: %{public}s', JSON.stringify(err))
      return false
    }
  }

  /**
   * 统计已缓存的实景图张数。
   *
   * 只数 .jpg：目录里只应存在这一种文件，但仍按扩展名过滤，
   * 万一将来目录被别的临时文件污染，不把它们算进"实景图"误导用户。
   */
  countShots(): number {
    const dir: string = this.shotDirPath()
    if (dir === '') {
      return 0
    }
    try {
      if (!fileIo.accessSync(dir)) {
        return 0
      }
      const names: string[] = fileIo.listFileSync(dir)
      let count: number = 0
      for (let i = 0; i < names.length; i++) {
        if (names[i].endsWith(SHOT_EXT)) {
          count++
        }
      }
      return count
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'countShots failed: %{public}s', JSON.stringify(err))
      return 0
    }
  }

  /**
   * 清空全部实景图缓存，返回实际删除的张数。
   *
   * 【逐条删而不是删目录】删目录再建会遇到"下次 accessSync 判断失效"的时序问题
   * （目录不存在时 ensureDir 的缓存标志 dirChecked 已经是 true，不会再建）。
   * 张数最多几百，逐条 unlink 的代价可以忽略。单条失败不中断，继续删剩下的。
   */
  async clearAllShots(): Promise<number> {
    const dir: string = this.shotDirPath()
    if (dir === '') {
      return 0
    }
    let removed: number = 0
    try {
      if (!fileIo.accessSync(dir)) {
        return 0
      }
      const names: string[] = fileIo.listFileSync(dir)
      for (let i = 0; i < names.length; i++) {
        if (!names[i].endsWith(SHOT_EXT)) {
          continue
        }
        try {
          fileIo.unlinkSync(dir + '/' + names[i])
          removed++
        } catch (err) {
          hilog.error(DOMAIN, TAG, 'clear shot failed: %{public}s', String(names[i]))
        }
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'clearAllShots failed: %{public}s', JSON.stringify(err))
    }
    return removed
  }

  /** 实景图目录绝对路径；服务未就绪返回空串 */
  private shotDirPath(): string {
    if (!this.ready || this.filesDir === '') {
      return ''
    }
    return this.filesDir + '/' + SHOT_DIR
  }

  /**
   * 加载全屏预览用的图。
   *
   * 不用原图直出：手机照片动辄 4000x3000，整幅解到内存要几十 MB，
   * 全屏看图其实只用到屏幕像素量级。按屏幕短边 2 倍采样，肉眼看不出差别，
   * 内存省一个数量级。
   */
  async loadPreview(pointKey: string): Promise<image.PixelMap | undefined> {
    const ready: boolean = await this.ensureShot(pointKey)
    if (!ready) {
      return undefined
    }
    return this.decode(pointKey, PREVIEW_MAX_EDGE, 'preview')
  }

  /**
   * 下载单张实景图，返回二进制；失败返回 null。
   *
   * 【路径里的逗号不编码】坐标键里的 ',' 在 URL path 中是合法字符，
   * 编码成 %2C 后 nginx 虽然也能解开，但日志和磁盘文件名会对不上，
   * 排查"为什么这张图 404"时多一层干扰。服务端按原样命名。
   */
  private async download(pointKey: string): Promise<ArrayBuffer | null> {
    const shotCfg = remoteConfigService.get().shot
    if (!remoteConfigService.isShotEnabled()) {
      return null
    }
    const url: string = shotCfg.baseUrl + '/' + SHOT_REMOTE_DIR + '/' + pointKey + SHOT_EXT
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: shotCfg.timeoutMs,
        readTimeout: shotCfg.timeoutMs,
        usingCache: false,
        // 和点位数据同样的理由：开 gzip 后拿到的字节数取决于 HTTP 层是否自动解压，
        // 大小校验永远对不上。图片本身已压缩，再套一层没有收益。
        header: { 'Accept-Encoding': 'identity' }
      })
      if (resp.responseCode !== http.ResponseCode.OK) {
        hilog.info(DOMAIN, TAG, 'shot http %{public}d key=%{public}s',
          resp.responseCode, pointKey)
        return null
      }
      const body: Object = resp.result
      if (body instanceof ArrayBuffer) {
        return body as ArrayBuffer
      }
      hilog.warn(DOMAIN, TAG, 'shot 返回类型不是二进制')
      return null
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.warn(DOMAIN, TAG, 'download shot failed: %{public}s %{public}s',
        String(e.code), String(e.message))
      return null
    } finally {
      request.destroy()
    }
  }

  /**
   * 原子写：先写 .tmp，fsync 后再 rename 覆盖目标。
   *
   * 直接对目标文件 TRUNC 写入时，磁盘满 / IO 中断会留下半截文件，
   * 下次解码失败且不会重下（hasShot 认为"有图"）。临时文件 + rename
   * 保证要么是完整图，要么什么都没有。
   */
  private writeShot(pointKey: string, data: ArrayBuffer): boolean {
    const dir: string = this.shotDirPath()
    if (dir === '') {
      return false
    }
    const target: string = this.shotPath(pointKey)
    if (target === '') {
      return false
    }
    const tmp: string = target + '.tmp'
    this.ensureDir()
    try {
      const file: fileIo.File = fileIo.openSync(tmp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC)
      try {
        fileIo.writeSync(file.fd, data)
        fileIo.fsyncSync(file.fd)
      } finally {
        fileIo.closeSync(file)
      }
      fileIo.renameSync(tmp, target)
      this.pruneCache()
      return true
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.error(DOMAIN, TAG, 'write shot failed: %{public}s %{public}s',
        String(e.code), String(e.message))
      try {
        if (fileIo.accessSync(tmp)) {
          fileIo.unlinkSync(tmp)
        }
      } catch (cleanErr) {
        hilog.warn(DOMAIN, TAG, 'clean shot tmp failed')
      }
      return false
    }
  }

  /**
   * 缓存淘汰：超过张数上限时按 mtime 从旧到新删。
   *
   * 【为什么用 mtime 而不是真实 LRU】维护访问顺序要额外记账（每次读都写盘），
   * 而图片的下载时间已经足够接近"用户最后一次看它"——图下下来就是为了马上看的。
   * 多删一张的代价是下次重下 200KB，远小于每次打开都写一次索引的开销。
   */
  private pruneCache(): void {
    const dir: string = this.shotDirPath()
    if (dir === '') {
      return
    }
    try {
      if (!fileIo.accessSync(dir)) {
        return
      }
      const names: string[] = fileIo.listFileSync(dir)
      const entries: CacheEntry[] = []
      for (let i = 0; i < names.length; i++) {
        if (!names[i].endsWith(SHOT_EXT)) {
          continue
        }
        const full: string = dir + '/' + names[i]
        try {
          const stat: fileIo.Stat = fileIo.statSync(full)
          const entry: CacheEntry = new CacheEntry()
          entry.path = full
          entry.mtime = stat.mtime
          entries.push(entry)
        } catch (statErr) {
          // 单条 stat 失败就跳过，不因为一个坏文件放弃整轮清理
        }
      }
      const maxCount: number = remoteConfigService.get().shot.cacheMaxCount
      if (entries.length <= maxCount) {
        return
      }
      entries.sort((a: CacheEntry, b: CacheEntry): number => a.mtime - b.mtime)
      const removeCount: number = entries.length - maxCount
      for (let i = 0; i < removeCount; i++) {
        try {
          fileIo.unlinkSync(entries[i].path)
        } catch (delErr) {
          hilog.warn(DOMAIN, TAG, 'prune shot failed: %{public}s', entries[i].path)
        }
      }
      hilog.info(DOMAIN, TAG, 'pruned %{public}d shots', removeCount)
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'pruneCache failed: %{public}s', JSON.stringify(err))
    }
  }

  /**
   * 解码沙箱图片为 PixelMap。
   *
   * 【为什么 Image 不能直接用路径】实测 Image 传 file:///data/storage/el2/base/...
   * 这类沙箱绝对路径时是 "empty source"，图完全不显示，必须先解成 PixelMap。
   *
   * @param longEdgeCap 长边上限（px），按它算采样率
   */
  private async decode(pointKey: string, longEdgeCap: number, tag: string):
    Promise<image.PixelMap | undefined> {
    const path: string = this.shotPath(pointKey)
    if (path === '' || !this.hasShot(pointKey)) {
      return undefined
    }
    let source: image.ImageSource | null = null
    try {
      source = image.createImageSource(path)
      const info: image.ImageInfo = await source.getImageInfo()
      hilog.info(DOMAIN, TAG, '%{public}s src %{public}dx%{public}d path=%{public}s',
        tag, info.size.width, info.size.height, path)
      const longEdge: number = Math.max(info.size.width, info.size.height)
      const sample: number = longEdge > longEdgeCap ? Math.ceil(longEdge / longEdgeCap) : 1
      const opts: image.DecodingOptions = {
        desiredSize: {
          width: Math.floor(info.size.width / sample),
          height: Math.floor(info.size.height / sample)
        }
      }
      const pixel: image.PixelMap = await source.createPixelMap(opts)
      const gi: image.ImageInfo = await pixel.getImageInfo()
      hilog.info(DOMAIN, TAG, '%{public}s ok %{public}dx%{public}d bytes=%{public}d',
        tag, gi.size.width, gi.size.height, pixel.getPixelBytesNumber())
      return pixel
    } catch (err) {
      hilog.error(DOMAIN, TAG, '%{public}s failed: %{public}s', tag, JSON.stringify(err))
      return undefined
    } finally {
      if (source !== null) {
        try {
          source.release()
        } catch (err) {
          hilog.warn(DOMAIN, TAG, '%{public}s', 'release source failed')
        }
      }
    }
  }

  /**
   * 点位键 → 安全文件名。
   *
   * 坐标键形如「116.397128,39.916527」，其中的 '.' 和 ',' 会被换成下划线，
   * 得到 116_397128_39_916527。转换是单射的（两种字符都映射到同一个符号，
   * 但坐标里不会出现下划线，所以不会撞名）。
   */
  private encodeFileName(pointKey: string): string {
    return pointKey.replace(/[^A-Za-z0-9\-_]/g, '_')
  }

  private ensureDir(): void {
    if (this.dirChecked) {
      return
    }
    const dir: string = this.filesDir + '/' + SHOT_DIR
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true)
      }
      this.dirChecked = true
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'ensureDir failed: %{public}s', JSON.stringify(err))
    }
  }
}

/** 全局单例 */
export const cameraShotService: CameraShotService = new CameraShotService()
