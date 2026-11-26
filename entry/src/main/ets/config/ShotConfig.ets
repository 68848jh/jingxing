/**
 * 京行 - 摄像头实景图配置
 *
 * 图片由运营在云端后台上传，客户端按需下载单张并落盘缓存。
 *
 * 【为什么不随安装包发】后台改一张图就要发版，等于没有后台。
 * 【为什么不塞进 cameras.json】1.6MB 的清单里放几百张图会变成几十 MB，
 * 而且图更新会顶掉点位数据的版本号，逼所有用户重下全量点位。
 */

import { CAMERA_DATA_BASE_URL } from './UpdateConfig'

/**
 * 实景图服务根地址，不带结尾斜杠。
 *
 * 和点位数据同机同目录树（nginx 静态托管），所以直接复用同一个域名：
 * 换域名只改 UpdateConfig 一处，这里自动跟随。
 * 留空 = 关闭实景图（卡片不显示入口，不产生任何图片请求）。
 */
export const SHOT_BASE_URL: string = CAMERA_DATA_BASE_URL

/** 实景图功能总开关。地址为空即关闭 */
export const SHOT_ENABLED: boolean = SHOT_BASE_URL !== ''

/** 单张图片的下载超时。弱网下 200KB 也要留足余量 */
export const SHOT_TIMEOUT_MS: number = 15000

/**
 * 本地缓存张数上限。
 *
 * 【为什么必须有上限】单张约 200KB，用户跑一趟长途可能点开上百个点位；
 * 不设上限的话，一年下来沙箱里能攒出几百 MB，而用户完全感知不到。
 * 超出后按最后访问时间淘汰最旧的（LRU 近似：用文件 mtime）。
 */
export const SHOT_CACHE_MAX_COUNT: number = 200

/** 服务端存放实景图的目录名，与 tools/admin_server.py 的 SHOT_DIR 保持一致 */
export const SHOT_REMOTE_DIR: string = 'shots'

/** 图片扩展名（服务端统一转 jpg） */
export const SHOT_EXT: string = '.jpg'

/**
 * 本地图的有效期（毫秒）。超过就重新下载一次，失败则继续用旧的。
 *
 * 【为什么需要 TTL】没有版本清单的话，本地有图就永不重下——运营换了图、
 * 删了图，用户那边永远看到旧的，而且没有任何入口能纠正。
 * 7 天是折中：图本来就不常变，一周内刷到最新够用，也不会让每次打开都发请求。
 */
export const SHOT_TTL_MS: number = 7 * 24 * 60 * 60 * 1000
