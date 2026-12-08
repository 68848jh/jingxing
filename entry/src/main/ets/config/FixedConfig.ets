/**
 * 编译期固定配置。
 *
 * 这三块（应用信息 / 限行规则 / 路线学习）原先走远程配置，运营侧确认
 * 不会频繁调整，2026-12-08 起改为硬编码：
 *   - 后台不再显示这三个区块（admin_server 的 APP_CONFIG_SECTIONS 标了 hidden）
 *   - 客户端不再解析，改这里必须发版
 *
 * 【为什么值得这么换】远程配置的代价是每次发布都要校验、每个版本都要兼容，
 * 换来的是"改个文案不用发版"。对这三块来说不划算：限行接口来自北京交委、
 * 路线学习服务就是自家域名、应用信息一年改不了一次，挪回常量更省事。
 *
 * 【配置文件里为什么还留着这三个字段】老版本客户端仍在读它们，
 * 删掉会让老包回退到编译期默认值、可能改变线上行为。所以只隐藏、不删除。
 */
export class FixedConfig {
  /** 应用名。关于页的头像取它的首字 */
  static readonly APP_NAME: string = '京行'
  static readonly APP_TAGLINE: string = '外地车在京出行辅助工具'
  static readonly COPYRIGHT_YEAR: string = '2026'

  /**
   * App 备案号。
   *
   * 【别和网站备案号混用】网站备案是 `京ICP备2026024954号-2`，
   * App 是 `-3A` 后缀，两者在工信部系统里是两条独立记录。
   * 应用内显示的是 App 这条。
   */
  static readonly ICP_LICENSE: string = '京ICP备2026024954号-3A'
  static readonly ICP_LICENSE_URL: string = 'https://beian.miit.gov.cn/'

  /** 今日尾号限行：北京交委开放接口，官方地址长期稳定 */
  static readonly TRAFFIC_RULE_ENABLED: boolean = true
  static readonly TRAFFIC_RULE_URL: string =
    'https://ssp.jtgl.beijing.gov.cn/system/open/api/getRuleWithWeek'
  static readonly TRAFFIC_RULE_TIMEOUT_MS: number = 5000

  /** 路线学习远端同步：服务地址就是自家域名 */
  static readonly ROUTE_LEARNING_REMOTE_ENABLED: boolean = true
  static readonly ROUTE_LEARNING_BASE_URL: string = 'https://jingxingmap.top'
  static readonly ROUTE_LEARNING_TIMEOUT_MS: number = 4000
}
