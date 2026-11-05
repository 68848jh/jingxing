/**
 * 京行地图 - 摄像头实景图片服务
 *
 * 用户给摄像头点位补一张现场照片（"这个杆子上到底有没有摄像头"），
 * 图片只存本机应用沙箱，不上传、不跨设备。
 *
 * 【为什么存文件而不是 Preferences】Preferences 存字符串，图片要转 base64
 * 才能塞进去，一张 3MB 的照片转完 4MB，读一次全表都要反序列化，等于每次
 * 开地图都在搬几 MB 字符串。图片本来就有天然的文件形态，直接落盘。
 *
 * 目录：<应用沙箱>/files/camera_shots/<点位id>.jpg
 * 点位 id 里的字符（如 json-cam-4747）正好是文件名安全字符，无需转义；
 * 若将来出现非法字符，用 encodeFileName 兜底。
 */

import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { fileIo } from '@kit.CoreFileKit'
import { photoAccessHelper } from '@kit.MediaLibraryKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { image } from '@kit.ImageKit'

const DOMAIN: number = 0x0001
const TAG: string = 'CameraShotService'

/** 沙箱内子目录名 */
const SHOT_DIR: string = 'camera_shots'

/** 缩略图长边上限（px）。卡片上只显示几十 vp，存原图纯属浪费内存。 */
const THUMB_MAX_EDGE: number = 480

/** 全屏预览长边上限（px）。约等于常见手机屏短边的 2 倍，再大肉眼无收益。 */
const PREVIEW_MAX_EDGE: number = 1440

export class CameraShotService {
  /** 沙箱 files 目录，init 后可用 */
  private filesDir: string = ''
  private ready: boolean = false
  /** 已确认过目录存在的点位集合，避免每次都 stat */
  private dirChecked: boolean = false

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

  /** 拉起系统相册选一张图，返回本地 uri；用户取消返回空串。 */
  async pickImage(): Promise<string> {
    try {
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions()
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE
      options.maxSelectNumber = 1
      const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker()
      const result: photoAccessHelper.PhotoSelectResult = await picker.select(options)
      if (result.photoUris === undefined || result.photoUris.length === 0) {
        return ''
      }
      return result.photoUris[0]
    } catch (err) {
      const e = err as BusinessError
      hilog.warn(DOMAIN, TAG, 'pickImage failed: %{public}s %{public}s',
        String(e.code), String(e.message))
      return ''
    }
  }

  /**
   * 把选中的图片拷进沙箱，覆盖该点位的旧图。
   * 返回是否成功。失败不抛异常，交调用方提示。
   */
  async saveShot(context: common.Context, markerId: string, srcUri: string): Promise<boolean> {
    if (!this.ready) {
      hilog.error(DOMAIN, TAG, '%{public}s', 'saveShot: service not initialized')
      return false
    }
    const dstPath: string = this.shotPath(markerId)
    if (dstPath === '') {
      return false
    }
    this.ensureDir()
    let src: fileIo.File | null = null
    let dst: fileIo.File | null = null
    try {
      src = fileIo.openSync(srcUri, fileIo.OpenMode.READ_ONLY)
      // TRUNC 必须显式给：不加就是追加写，换图后文件里是两张图拼起来的垃圾
      dst = fileIo.openSync(dstPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC)
      fileIo.copyFileSync(src.fd, dst.fd)
      hilog.info(DOMAIN, TAG, 'saveShot ok: %{public}s', dstPath)
      return true
    } catch (err) {
      const e = err as BusinessError
      hilog.error(DOMAIN, TAG, 'saveShot failed: %{public}s %{public}s',
        String(e.code), String(e.message))
      return false
    } finally {
      this.closeQuietly(src)
      this.closeQuietly(dst)
    }
  }

  /** 该点位是否已有实景图 */
  hasShot(markerId: string): boolean {
    const path: string = this.shotPath(markerId)
    if (path === '') {
      return false
    }
    try {
      return fileIo.accessSync(path)
    } catch (err) {
      return false
    }
  }

  /** 实景图路径，无图或服务未就绪返回空串（Image 组件传空串即不渲染） */
  shotPath(markerId: string): string {
    if (!this.ready || markerId === '') {
      return ''
    }
    return this.filesDir + '/' + SHOT_DIR + '/' + this.encodeFileName(markerId) + '.jpg'
  }

  /** 删除实景图，返回是否成功（无图也算成功） */
  async removeShot(markerId: string): Promise<boolean> {
    const path: string = this.shotPath(markerId)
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
   * 生成缩略图用的小图，返回 PixelMap 供 Image 组件直接渲染。
   *
   * 【为什么要缩】原图动辄 4000x3000，Image 组件按原尺寸解码要几十 MB，
   * 卡片上却只占 100 vp 见方。这里用 createImageSource + 采样尺寸一次性解到小图，
   * 解码量降到千分之一。
   */
  async loadThumbnail(markerId: string): Promise<image.PixelMap | undefined> {
    return this.decode(markerId, THUMB_MAX_EDGE, 'thumb')
  }

  /**
   * 加载全屏预览用的图。
   *
   * 不用原图直出：手机照片动辄 4000x3000，整幅解到内存要几十 MB，
   * 全屏看图其实只用到屏幕像素量级。按屏幕短边 2 倍采样，肉眼看不出差别，
   * 内存省一个数量级。
   */
  async loadPreview(markerId: string): Promise<image.PixelMap | undefined> {
    return this.decode(markerId, PREVIEW_MAX_EDGE, 'preview')
  }

  /**
   * 解码沙箱图片为 PixelMap。
   *
   * 【为什么 Image 不能直接用路径】实测 Image 传 file:///data/storage/el2/base/...
   * 这类沙箱绝对路径时是 "empty source"，图完全不显示，必须先解成 PixelMap。
   *
   * @param longEdgeCap 长边上限（px），按它算采样率
   */
  private async decode(markerId: string, longEdgeCap: number, tag: string):
    Promise<image.PixelMap | undefined> {
    const path: string = this.shotPath(markerId)
    if (path === '' || !this.hasShot(markerId)) {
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

  /** 点位 id → 安全文件名。保留 ASCII 字母数字与 - _，其余转下划线。 */
  private encodeFileName(markerId: string): string {
    return markerId.replace(/[^A-Za-z0-9\-_]/g, '_')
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

  private closeQuietly(file: fileIo.File | null): void {
    if (file === null) {
      return
    }
    try {
      fileIo.closeSync(file)
    } catch (err) {
      // 关闭失败没有补救手段，忽略
    }
  }
}

/** 全局单例 */
export const cameraShotService: CameraShotService = new CameraShotService()
