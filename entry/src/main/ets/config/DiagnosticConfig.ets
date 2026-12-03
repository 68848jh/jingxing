/**
 * 诊断日志配置。
 *
 * 只有开关与上限，逻辑全在 utils/DiagnosticLog。
 *
 * 【verbose 的合规口径】`utils/DiagnosticLog` 里的 `diagSetVerbose()` 由
 * 诊断日志页（DiagnosticPage）的「详细日志」Toggle 调用：默认关闭、
 * 仅本次运行有效、用户主动开启，符合"落盘日志不含精确坐标"的口径——
 * 开启后 info 级日志（含规划链路的精确经纬度）会进入可导出的诊断文件，
 * 这是用户知情且主动选择的动作。这里发布的默认值必须保持 false。
 */

/**
 * release 默认只记 warn/error 与关键事件。
 *
 * 为什么不默认全开：info 级日志在路线规划、地图回调里密度很高，
 * 全量落盘既费电又会让真正有用的错误被淹掉。真机排查时再打开。
 *
 * 【发布包必须保持 false】这是落盘日志的隐私闸门：`write()` 在 verbose 为 false 时
 * 直接丢弃 info/debug，连内存环形缓冲都不进。改 true 前先确认合规口径。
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
