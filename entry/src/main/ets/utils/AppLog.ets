/**
 * 统一日志出口。
 *
 * 为什么不用 console：console 输出在真机日志里不稳定，且多参数 hilog 在参数
 * 类型不合法时会抛异常；地图回调里的异常会被原生层静默吞掉，表现为"这行之后
 * 的逻辑凭空消失"。
 *
 * 约定：单参数拼好字符串再输出，永不多传参。
 */
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0300

function fmt(tag: string, msg: string): string {
  return '[' + tag + '] ' + msg
}

/** 按模块取日志器，tag 用文件名即可。 */
export class AppLogger {
  private readonly tag: string

  constructor(tag: string) {
    this.tag = tag
  }

  i(msg: string): void {
    hilog.info(DOMAIN, this.tag, '%{public}s', fmt(this.tag, msg))
  }

  w(msg: string): void {
    hilog.warn(DOMAIN, this.tag, '%{public}s', fmt(this.tag, msg))
  }

  e(msg: string): void {
    hilog.error(DOMAIN, this.tag, '%{public}s', fmt(this.tag, msg))
  }
}

export function makeLogger(tag: string): AppLogger {
  return new AppLogger(tag)
}
