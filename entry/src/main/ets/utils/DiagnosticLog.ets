/**
 * 诊断日志：内存环形缓冲 + 批量落盘 + 崩溃现场。
 *
 * 为什么不是"再包一层 hilog"：hilog 是系统环形缓冲，重启即清空，
 * 用户侧取不回来。线上"路线不对""点开就闪退"这类问题，只有把现场写进
 * 应用沙箱、再由用户主动导出，才有证据可查。
 *
 * 三条硬约束，改这个文件前先读：
 * 1. 写盘只在 flush 时批量做，且是异步的——日志不能反过来拖慢主线程
 *    （11-14 主线程同步比对被看门狗强杀过一次，别在日志上重犯）。
 * 2. 不记地址原文与完整坐标：坐标最多 1 位小数（约 10km 精度），
 *    地址只记长度或是否为空。日志本身不能变成位置轨迹。
 * 3. 文件滚动 2 个、单个 256KB 封顶，日志不会无限长。
 */

import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import {
  DIAG_BUFFER_CAP,
  DIAG_FILE_MAX_BYTES,
  DIAG_FLUSH_DELAY_MS,
  DIAG_VERBOSE
} from '../config/DiagnosticConfig'

const DOMAIN: number = 0x0300
const TAG: string = 'DiagLog'
const APP_LOG: string = 'app.log'
const OLD_LOG: string = 'app.1.log'

/** 日志级别：数值越大越重要，release 下低于阈值的直接丢弃 */
export enum DiagLevel {
  D = 0,
  I = 1,
  W = 2,
  E = 3
}

/** 诊断页要展示的统计 */
export interface DiagStats {
  /** 本次运行累计写入条数（含未落盘的） */
  total: number
  /** 其中 error 条数 */
  errors: number
  /** 环形缓冲当前条数 */
  buffered: number
  /** 已落盘字节数 */
  fileBytes: number
  /** 日志文件绝对路径，未初始化时为空串 */
  filePath: string
  /** 详细日志开关当前状态 */
  verbose: boolean
}

/** 导出结果：文件路径 + 文本内容（页面直接拿去分享/复制） */
export interface DiagExport {
  path: string
  text: string
}

let verbose: boolean = DIAG_VERBOSE
let logDir: string = ''
let cacheDir: string = ''
let totalCount: number = 0
let errorCount: number = 0

/** 环形缓冲：只留最近 DIAG_BUFFER_CAP 条，崩溃时靠它还原"出事前干了什么" */
const ring: string[] = []

/** 待落盘队列：flush 时整体写一次，减少 IO 次数 */
let pending: string[] = []

let flushTimer: number = -1

function pad(value: number, width: number): string {
  let text: string = String(value)
  while (text.length < width) {
    text = '0' + text
  }
  return text
}

/** 时间戳只到毫秒，不带年份——文件本身按月滚动，年份没有区分价值 */
function stamp(ms: number): string {
  const d: Date = new Date(ms)
  return pad(d.getMonth() + 1, 2) + '-' + pad(d.getDate(), 2) + ' '
    + pad(d.getHours(), 2) + ':' + pad(d.getMinutes(), 2) + ':' + pad(d.getSeconds(), 2)
    + '.' + pad(d.getMilliseconds(), 3)
}

function levelTag(level: DiagLevel): string {
  if (level === DiagLevel.E) {
    return 'E'
  }
  if (level === DiagLevel.W) {
    return 'W'
  }
  if (level === DiagLevel.I) {
    return 'I'
  }
  return 'D'
}

function appLogPath(): string {
  return logDir.length > 0 ? logDir + '/' + APP_LOG : ''
}

function ensureDir(dir: string): boolean {
  try {
    if (fs.accessSync(dir)) {
      return true
    }
  } catch (err) {
    // 目录不存在时 accessSync 抛错或返回 false，下面统一创建
  }
  try {
    fs.mkdirSync(dir)
    return true
  } catch (err) {
    const e = err as BusinessError
    hilog.error(DOMAIN, TAG, 'mkdir failed: %{public}s', String(e.code) + ' ' + e.message)
    return false
  }
}

function fileSizeOf(path: string): number {
  if (path.length === 0) {
    return 0
  }
  try {
    return fs.statSync(path).size
  } catch (err) {
    return 0
  }
}

function readFileSafe(path: string): string {
  if (path.length === 0) {
    return ''
  }
  try {
    return fs.readTextSync(path)
  } catch (err) {
    return ''
  }
}

/**
 * 异步追加写。失败只往 hilog 说一声，绝不向上抛：
 * 日志写不进去不能反过来把业务逻辑带崩。
 */
async function appendAsync(path: string, text: string): Promise<void> {
  if (path.length === 0 || text.length === 0) {
    return
  }
  let file: fs.File | undefined = undefined
  try {
    file = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND)
    await fs.write(file.fd, text)
  } catch (err) {
    const e = err as BusinessError
    hilog.error(DOMAIN, TAG, 'append failed: %{public}s', String(e.code) + ' ' + e.message)
  } finally {
    if (file !== undefined) {
      try {
        await fs.close(file)
      } catch (err) {
        // 关闭失败没有补救手段，忽略
      }
    }
  }
}

/** 超过上限就滚动：app.log → app.1.log，旧的 app.1.log 直接丢 */
function rotateIfNeeded(incoming: number): void {
  const path: string = appLogPath()
  if (path.length === 0) {
    return
  }
  if (fileSizeOf(path) + incoming <= DIAG_FILE_MAX_BYTES) {
    return
  }
  const old: string = logDir + '/' + OLD_LOG
  try {
    if (fs.accessSync(old)) {
      fs.unlinkSync(old)
    }
  } catch (err) {
    // 旧文件删不掉就让它覆盖失败，下次再试
  }
  try {
    fs.renameSync(path, old)
  } catch (err) {
    const e = err as BusinessError
    hilog.error(DOMAIN, TAG, 'rotate failed: %{public}s', String(e.code) + ' ' + e.message)
  }
}

/** 取出待写队列；返回空串表示没有内容要写 */
function takePending(): string {
  if (pending.length === 0) {
    return ''
  }
  const text: string = pending.join('\n') + '\n'
  pending = []
  return text
}

function flushNow(): void {
  if (logDir.length === 0) {
    return
  }
  const text: string = takePending()
  if (text.length === 0) {
    return
  }
  rotateIfNeeded(text.length)
  // 不 await：调用点可能是 UI 事件回调，不能因为写盘卡住
  appendAsync(appLogPath(), text)
}

/** 导出前用这个：等写盘真的完成，否则刚记的几行会漏在导出文件外 */
async function flushAndWait(): Promise<void> {
  if (logDir.length === 0) {
    return
  }
  const text: string = takePending()
  if (text.length === 0) {
    return
  }
  rotateIfNeeded(text.length)
  await appendAsync(appLogPath(), text)
}

function scheduleFlush(): void {
  if (flushTimer !== -1 || logDir.length === 0) {
    return
  }
  flushTimer = setTimeout(() => {
    flushTimer = -1
    flushNow()
  }, DIAG_FLUSH_DELAY_MS)
}

function write(level: DiagLevel, tag: string, msg: string): void {
  // release 下 info/debug 不落盘也不进缓冲，避免有用信息被淹没
  if (!verbose && level < DiagLevel.W) {
    return
  }
  const line: string = stamp(Date.now()) + ' ' + levelTag(level) + ' [' + tag + '] ' + msg
  totalCount++
  if (level === DiagLevel.E) {
    errorCount++
  }
  ring.push(line)
  while (ring.length > DIAG_BUFFER_CAP) {
    ring.shift()
  }
  pending.push(line)
  // 没初始化成功（写不了盘）时 pending 不能无限涨，按缓冲上限截断
  while (pending.length > DIAG_BUFFER_CAP) {
    pending.shift()
  }
  scheduleFlush()

  // 同时进 hilog：连 hdc 调试时行为与改造前一致
  if (level === DiagLevel.E) {
    hilog.error(DOMAIN, tag, '%{public}s', msg)
  } else if (level === DiagLevel.W) {
    hilog.warn(DOMAIN, tag, '%{public}s', msg)
  } else {
    hilog.info(DOMAIN, tag, '%{public}s', msg)
  }
}

/**
 * 初始化。必须在 EntryAbility.onCreate 里调用一次：
 * 没初始化时日志只进内存缓冲，不写盘（不会崩，只是导不出文件）。
 */
export function initDiag(context: common.UIAbilityContext): void {
  try {
    logDir = context.filesDir + '/diag'
    cacheDir = context.cacheDir + '/diag'
  } catch (err) {
    const e = err as BusinessError
    hilog.error(DOMAIN, TAG, 'read context dir failed: %{public}s', String(e.code) + ' ' + e.message)
    return
  }
  if (!ensureDir(logDir)) {
    logDir = ''
  }
  ensureDir(cacheDir)
  write(DiagLevel.I, TAG, 'diag ready, dir=' + logDir + ', verbose=' + String(verbose))
}

export function diagD(tag: string, msg: string): void {
  write(DiagLevel.D, tag, msg)
}

export function diagI(tag: string, msg: string): void {
  write(DiagLevel.I, tag, msg)
}

export function diagW(tag: string, msg: string): void {
  write(DiagLevel.W, tag, msg)
}

export function diagE(tag: string, msg: string): void {
  write(DiagLevel.E, tag, msg)
}

/**
 * 关键事件：不受 verbose 开关影响，release 也一定记录。
 *
 * 用于"结果不对"类问题——闪退看堆栈，结果不对看输入输出摘要。
 * detail 里只放计数、距离、耗时这类数字，不放地址与坐标。
 */
export function diagEvent(tag: string, name: string, detail: string): void {
  const line: string = stamp(Date.now()) + ' I [' + tag + '] EVT ' + name
    + (detail.length > 0 ? ' | ' + detail : '')
  totalCount++
  ring.push(line)
  while (ring.length > DIAG_BUFFER_CAP) {
    ring.shift()
  }
  pending.push(line)
  scheduleFlush()
  hilog.info(DOMAIN, tag, '%{public}s', 'EVT ' + name + ' ' + detail)
}

/** 崩溃/冻屏现场：单独落一个文件，不跟普通日志混在一起 */
export function diagFault(name: string, detail: string): void {
  const tail: string = diagSnapshot(100)
  const text: string = stamp(Date.now()) + ' ' + name + '\n' + detail
    + '\n\n--- 出事前最后 100 条 ---\n' + tail + '\n'
  write(DiagLevel.W, TAG, 'fault captured: ' + name)
  if (logDir.length === 0) {
    return
  }
  const path: string = logDir + '/crash-' + Date.now() + '.log'
  appendAsync(path, text)
}

/** 最近 n 条日志（老的在前），未初始化也能用——读的是内存缓冲 */
export function diagSnapshot(n: number): string {
  if (n <= 0 || ring.length === 0) {
    return ''
  }
  const from: number = ring.length > n ? ring.length - n : 0
  return ring.slice(from).join('\n')
}

export function diagStats(): DiagStats {
  const path: string = appLogPath()
  return {
    total: totalCount,
    errors: errorCount,
    buffered: ring.length,
    fileBytes: fileSizeOf(path),
    filePath: path,
    verbose: verbose
  }
}

/**
 * 运行期开关：当前**没有任何界面调用**（诊断页只有复制摘要/导出/清空）。
 * 留着是为了将来做"内部调试包"时能一行接上；发布包里不要接 UI，
 * 否则带精确经纬度的 info 日志会进到用户可导出的诊断文件。
 */
export function diagSetVerbose(on: boolean): void {
  verbose = on
  write(DiagLevel.I, TAG, 'verbose=' + String(on))
}

export function diagIsVerbose(): boolean {
  return verbose
}

export function diagFlush(): void {
  flushNow()
}

/** 导出：完整日志文件（读不到就退回内存缓冲），写到缓存目录供分享 */
export async function diagExport(header: string): Promise<DiagExport> {
  await flushAndWait()
  const fileText: string = readFileSafe(appLogPath())
  const body: string = fileText.length > 0 ? fileText : diagSnapshot(DIAG_BUFFER_CAP)
  const text: string = header + '\n\n' + body
  if (cacheDir.length === 0 || !ensureDir(cacheDir)) {
    return { path: '', text: text }
  }
  const path: string = cacheDir + '/jingxing-diag-' + Date.now() + '.log'
  await appendAsync(path, text)
  return { path: path, text: text }
}

/** 清空：内存 + 已落盘文件，用户主动点"清空"时才走这里 */
export function diagClear(): void {
  ring.length = 0
  pending = []
  totalCount = 0
  errorCount = 0
  if (logDir.length === 0) {
    return
  }
  const targets: string[] = [logDir + '/' + APP_LOG, logDir + '/' + OLD_LOG]
  for (const path of targets) {
    try {
      if (fs.accessSync(path)) {
        fs.unlinkSync(path)
      }
    } catch (err) {
      // 删不掉就留着，不影响后续写入
    }
  }
  write(DiagLevel.I, TAG, 'log cleared by user')
}

/**
 * 坐标降精度：1 位小数约 10km，够判断"在哪个区域"，不构成轨迹。
 * 需要坐标进日志时一律走这里，不要直接拼经纬度。
 */
export function coarseCoord(lat: number, lng: number): string {
  if (!Number.isFinite(lat) || !Number.isFinite(lng)) {
    return 'na'
  }
  return lat.toFixed(1) + ',' + lng.toFixed(1)
}
