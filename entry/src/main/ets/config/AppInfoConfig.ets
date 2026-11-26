/**
 * 京行 - 应用信息配置
 *
 * 【备案号为什么单独放常量】应用市场审核与工信部要求都必须展示备案号，
 * 但号码要等备案通过才有。这里留一个空串：填了就在设置页和「关于我们」页脚
 * 显示并可点击跳转工信部查询，空串则整行不渲染——不留"待补充"占位。
 */

/** 应用显示名（与 AppScope 的 app_name 保持一致，仅用于页内文案） */
export const APP_DISPLAY_NAME: string = '京行'

/** 一句话定位：设置页应用卡副标题，替代原来散落各处的功能描述 */
export const APP_TAGLINE: string = '北京出行辅助工具'

/**
 * ICP 备案号。
 * 例：'京ICP备2026000000号-1A'
 * 留空 = 尚未取得备案号，页面上不显示这一行。
 */
export const ICP_LICENSE: string = ''

/** 备案号点击跳转（工信部备案查询，官方唯一入口） */
export const ICP_LICENSE_URL: string = 'https://beian.miit.gov.cn/'

/** 版权年份：发版时手改一次即可，不动态取系统时间（跨年不会自己变，但也不会错得离谱） */
export const COPYRIGHT_YEAR: string = '2026'
