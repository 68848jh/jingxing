/**
 * 诊断日志配置。
 *
 * 只有开关与上限，逻辑全在 utils/DiagnosticLog。
 *
 * 【verbose 只能在源码层改，故意不给 UI 开关】`utils/DiagnosticLog` 里保留了
 * `diagSetVerbose()`，但当前没有任何界面调用它（诊断日志页只有复制摘要/导出/清空）。
 * 真机上要临时看 info 级落盘日志，就改这里的常量重新打包，别加开关：
 * 一旦可开关，用户开着它跑一天，规划链路里那些带精确经纬度的 info 日志就会进到
 * 可导出的诊断文件，与"落盘日志不含精确坐标"的合规口径冲突。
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
