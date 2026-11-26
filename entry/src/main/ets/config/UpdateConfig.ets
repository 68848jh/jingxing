/**
 * 京行 - 点位数据更新配置
 *
 * 服务端把 cameras.json 与 latest.json 放在同一目录，由 nginx 静态托管。
 * 换域名/换目录只改这一个文件，其余代码不感知。
 *
 * 【为什么默认空串】地址没填时更新器直接跳过，不发任何请求。
 * 留个 example.com 占位会让每个用户每天白等一次超时。
 */

/**
 * 数据服务根地址，不带结尾斜杠。
 * 例如 'https://data.jingxing.example.com/jingxing'
 * 留空 = 关闭每日更新（仅用 rawfile 内置基线）。
 *
 * 当前指向备案期间的 8443（阿里云拦截未备案域名的 80/443）。
 * 备案通过后改成 'https://jingxingmap.top' 并重新发版，
 * 服务端保留 8443 监听一段时间，等老版本用户升级完再关。
 */
export const CAMERA_DATA_BASE_URL: string = 'https://jingxingmap.top:8443'

/** 拉 latest.json 的超时。清单只有几百字节，5s 足够 */
export const CHECK_TIMEOUT_MS: number = 5000

/** 下载全量数据的超时。1.6MB 在弱网下也要留足余量 */
export const DOWNLOAD_TIMEOUT_MS: number = 30000

/**
 * 是否允许在移动网络下下载全量数据。
 * true = 不区分网络类型（默认，保证用户能及时拿到修正）；
 * false = 仅 Wi-Fi 下下载，移动网络下只检查不下载。
 */
export const ALLOW_CELLULAR_DOWNLOAD: boolean = true
