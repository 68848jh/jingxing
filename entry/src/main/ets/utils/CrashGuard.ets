/**
 * 崩溃与冻屏接管。
 *
 * 系统会把 APP_CRASH / APP_FREEZE 事件持久化，在应用下次启动时回调给
 * watcher。也就是说：用户闪退后重新打开一次，现场就落到沙箱里了，
 * 不需要他做任何操作，也不需要后端。
 *
 * 这里只做"接住并落盘"，不解析调用栈——系统给的 params 字段名随版本变化，
 * 原样序列化比按字段名猜更可靠。
 */

import { BusinessError } from '@kit.BasicServicesKit'
import { hiAppEvent } from '@kit.PerformanceAnalysisKit'
import { diagEvent, diagFault, diagE } from './DiagnosticLog'

const WATCHER_NAME: string = 'jingxing_diag_watcher'

/** params 可能很长（含堆栈），截断避免把日志文件撑爆 */
const MAX_DETAIL: number = 4000

function truncate(text: string): string {
  return text.length > MAX_DETAIL ? text.substring(0, MAX_DETAIL) + '...(truncated)' : text
}

function collect(domain: string, groups: Array<hiAppEvent.AppEventGroup>): void {
  for (const group of groups) {
    for (const info of group.appEventInfos) {
      let detail: string = 'domain=' + domain + ' name=' + info.name
      try {
        detail = detail + '\nparams=' + truncate(JSON.stringify(info.params))
      } catch (err) {
        detail = detail + '\nparams=<unserializable>'
      }
      diagFault(info.name, detail)
    }
  }
}

/**
 * 注册 watcher。放在 onCreate 最前面调用：
 * 注册得越早，越不容易漏掉上一次的崩溃事件。
 */
export function startCrashWatch(): void {
  try {
    const watcher: hiAppEvent.Watcher = {
      name: WATCHER_NAME,
      appEventFilters: [
        {
          domain: hiAppEvent.domain.OS,
          // 按事件名过滤：APP_CRASH / APP_FREEZE 是事件名（string），
          // 不是 EventType 枚举（FAULT/STATISTIC/...），别混用
          names: [hiAppEvent.event.APP_CRASH, hiAppEvent.event.APP_FREEZE]
        }
      ],
      onReceive: (domain: string, groups: Array<hiAppEvent.AppEventGroup>): void => {
        try {
          collect(domain, groups)
        } catch (err) {
          const e = err as BusinessError
          diagE('CrashGuard', 'collect failed: ' + e.code + ' ' + e.message)
        }
      }
    }
    hiAppEvent.addWatcher(watcher)
    // 用事件记：注册成功与否是排查"为什么没有崩溃日志"的第一现场
    diagEvent('CrashGuard', 'watcher_registered', '')
  } catch (err) {
    const e = err as BusinessError
    // 注册失败不影响主流程：普通日志照旧，只是拿不到崩溃现场
    diagE('CrashGuard', 'addWatcher failed: ' + e.code + ' ' + e.message)
  }
}
