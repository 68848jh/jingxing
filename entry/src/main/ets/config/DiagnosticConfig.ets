/**
 * 诊断日志配置。
 *
 * 只有开关与上限，逻辑全在 utils/DiagnosticLog。想临时看详细日志，
 * 在「设置 → 诊断日志」里打开开关即可（只对本次运行有效，不落盘成配置）。
 */

/**
 * release 默认只记 warn/error 与关键事件。
 *
 * 为什么不默认全开：info 级日志在路线规划、地图回调里密度很高，
 * 全量落盘既费电又会让真正有用的错误被淹掉。真机排查时再打开。
 */
export const DIAG_VERBOSE: boolean = false

/** 内存环形缓冲条数：崩溃时能带出"出事前最后这些操作" */
export const DIAG_BUFFER_CAP: number = 200

/** 单个日志文件上限，超过就滚动为 app.1.log（只保留 2 个文件，不做可配置） */
export const DIAG_FILE_MAX_BYTES: number = 256 * 1024

/** 攒多久写一次盘：2 秒内的日志合并成一次 append */
export const DIAG_FLUSH_DELAY_MS: number = 2000

/** 反馈邮件里默认带最近多少条 */
export const DIAG_SUMMARY_LINES: number = 40
