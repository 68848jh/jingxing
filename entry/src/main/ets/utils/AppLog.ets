/**
 * 统一日志出口。
 *
 * 为什么不用 console：console 输出在真机日志里不稳定，且多参数 hilog 在参数
 * 类型不合法时会抛异常；地图回调里的异常会被原生层静默吞掉，表现为"这行之后
 * 的逻辑凭空消失"。
 *
 * 约定：单参数拼好字符串再输出，永不多传参。
 *
 * 输出分两路：hilog（连 hdc 调试时看）+ 诊断缓冲/文件（用户能导出）。
 * 落地逻辑在 utils/DiagnosticLog，这里只保留按模块取 logger 的便利。
 */

import { diagD, diagE, diagEvent, diagI, diagW } from './DiagnosticLog'

/** 按模块取日志器，tag 用文件名即可。 */
export class AppLogger {
  private readonly tag: string

  constructor(tag: string) {
    this.tag = tag
  }

  d(msg: string): void {
    diagD(this.tag, msg)
  }

  i(msg: string): void {
    diagI(this.tag, msg)
  }

  w(msg: string): void {
    diagW(this.tag, msg)
  }

  e(msg: string): void {
    diagE(this.tag, msg)
  }

  /**
   * 关键事件：不受详细日志开关影响，release 也记录。
   * detail 只放计数、距离、耗时这类数字，不放地址与坐标。
   */
  evt(name: string, detail: string): void {
    diagEvent(this.tag, name, detail)
  }
}

export function makeLogger(tag: string): AppLogger {
  return new AppLogger(tag)
}
