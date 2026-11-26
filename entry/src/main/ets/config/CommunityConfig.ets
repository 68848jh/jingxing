/**
 * 京行 - 交流渠道配置
 *
 * 用户群只做两件事：反馈点位问题、交流使用经验。不放广告、不做推广。
 * 入口在「设置 → 反馈与交流」的第二个分段（pages/FeedbackPage）。
 *
 * 【怎么改】
 *   - QQ 群：把群号填进 QQ_GROUP_NUMBER（纯数字）。留空时页面显示"群号待公布"。
 *   - 微信群：目前整块不渲染。等二维码做好后，
 *     1) 替换 entry/src/main/resources/base/media/qr_wechat_group.png；
 *     2) 把 WECHAT_GROUP_QR_READY 改成 true。
 *     页面代码不用动，改完这一行「微信群」卡片就出现在 QQ 群下面。
 *
 *     【开启前必须先想清楚保存权限】用户看到二维码会想长按保存，
 *     那需要 WRITE_IMAGEVIDEO 一类的媒体写入权限（或走系统的保存确认框）。
 *     不给权限就只能截图，体验差；给了权限又要写进隐私政策的权限清单。
 *     现在关着，就是为了不在没想清楚前先把这张图放出去。
 */

/** QQ 群号（纯数字）。空串 = 暂未开通，页面显示"群号待公布" */
export const QQ_GROUP_NUMBER: string = '1031816026'

/** 微信群二维码是否已就位；false 时整张「微信群」卡片不渲染 */
export const WECHAT_GROUP_QR_READY: boolean = false

/** 群规：两条足够，写多了没人看 */
export const COMMUNITY_NOTES: string[] = [
  '群里聊点位准不准、哪条路有变化；要说清具体情况，走上一段的表单更好处理',
  '不发广告、不拉人、不聊无关话题；不承诺客服响应时间'
]
