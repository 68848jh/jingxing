/**
 * 京行 - 点位评论配置
 *
 * 评论和实景图同机同域（nginx 静态目录的兄弟路径），所以复用同一个域名。
 * 留空 = 关闭评论（卡片不显示入口，不产生任何请求）。
 */

import { CAMERA_DATA_BASE_URL } from './UpdateConfig'

/** 评论服务根地址，不带结尾斜杠 */
export const COMMENT_BASE_URL: string = CAMERA_DATA_BASE_URL

/** 评论功能总开关。地址为空即关闭 */
export const COMMENT_ENABLED: boolean = COMMENT_BASE_URL !== ''

/** 单次请求超时。评论是轻量交互，等太久不如让用户重试 */
export const COMMENT_TIMEOUT_MS: number = 10000

/** 单条评论字数上限，与服务端 COMMENT_MAX_LEN 必须一致 */
export const COMMENT_MAX_LEN: number = 200

/** 一页拉多少条 */
export const COMMENT_PAGE_SIZE: number = 20

/**
 * 列表缓存有效期（毫秒）。
 *
 * 卡片弹出时会拉一次评论（为了在入口上显示"评论 3"）。用户可能连续划很多点位，
 * 同一个点位来回点几次不该反复请求。2 分钟足够覆盖一次浏览会话。
 */
export const COMMENT_CACHE_TTL_MS: number = 2 * 60 * 1000
