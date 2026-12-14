/**
 * 京行 - 进京证接口配置
 *
 * 【唯一真值来源】参数取自参考实现 `auto-jjz/server`（`config/constants.js`、
 * `utils/request.js`、`src/services/authService.js`、`tasks/renewService.js`）。
 * 参数不确定时读那套代码，不要抓包、不要猜。
 *
 * 【为什么把常量集中在这里】进京证链路有四个域、三个 appId、一个 source 头，
 * 分散写在各 service 里，改一处漏一处，出错表现又都是"查不到数据"这种
 * 最难定位的形态。
 */

// ============================================================
// 一、域名
// ============================================================

/** 统一身份认证域（密码登录提交、取公钥、取图形验证码） */
export const BJZ_AUTH_BASE: string = 'https://bjt.beijing.gov.cn'

/**
 * 官方登录页所在域。
 * 【注意】"认证域"和"登录页域"不是同一个：goUserLogin 会 302 到 portal 域，
 * WebView 实际加载的是这一层。判定登录完成时不能只认 bjt 域。
 */
export const BJZ_PORTAL_BASE: string = 'https://portal.bjt.beijing.gov.cn'

/** SSO 域（code 换 token 的回调落点） */
export const BJZ_SSP_BASE: string = 'https://ssp.jtgl.beijing.gov.cn'

/** 交管业务域（业务接口，免端口） */
export const BJZ_JJZ_BASE: string = 'https://jjz.jtgl.beijing.gov.cn'

/** 交管业务域（2443 端口，SSO → jjzToken 走它） */
export const BJZ_JJZ_API_BASE: string = 'https://jjz.jtgl.beijing.gov.cn:2443'

// ============================================================
// 二、客户端标识
// ============================================================

/** 客户端 ID（登录入口 URL 参数） */
export const BJZ_CLIENT_ID: string = '100100001423'

/** SSO 回调 state */
export const BJZ_SSO_STATE: string = '100009'

/** 交管 appId（换 jjzToken） */
export const BJZ_APP_ID: string = '101000004071'

/** 交管 H5 appId（Referer 里用） */
export const BJZ_H5_APP_ID: string = '300003'

/**
 * 服务端识别的客户端标识头。
 * 【格式对不代表值对】值错的表现是所有业务接口都查不到数据，不报鉴权错。
 */
export const BJZ_SOURCE: string = '8724a2428c3f47358741f978fd082810'

/** 登录入口（WebView 首次加载这一条） */
export const BJZ_LOGIN_URL: string =
  `${BJZ_AUTH_BASE}/renzheng/open/m/login/goUserLogin?client_id=${BJZ_CLIENT_ID}`

/** 账号密码登录 */
export const BJZ_PATH_LOGIN_BY_PWD: string = '/renzheng/inner/m/login/doUserLoginByPwd'

/** 发送登录短信验证码（注意没有 /login/ 这一段） */
export const BJZ_PATH_SEND_SMS: string = '/renzheng/inner/m/sendSmsBeforeLogin'

/** 短信验证码登录 */
export const BJZ_PATH_LOGIN_BY_SMS: string = '/renzheng/inner/m/login/doUserLoginBySms'

/** 图形验证码 */
export const BJZ_PATH_CAPTCHA: string = '/renzheng/common/generateCaptcha'

// ============================================================
// 三、接口路径
// ============================================================

/** 换 jjzToken（POST，body {token, state}） */
export const BJZ_PATH_LOGIN_BY_USER_CENTER: string =
  '/auth/userController/loginUserByUserCenter?state=101000004071'

/**
 * 车辆与证件列表。
 * 【双斜杠是真实路径】`/pro//applyRecordController/` 少一个斜杠就 404，
 * 不是笔误，不要"顺手修正"。
 */
export const BJZ_PATH_STATE_LIST: string = '/pro//applyRecordController/stateList'

/** 驾驶人信息 */
export const BJZ_PATH_JSRXX: string = '/pro//applyRecordController/getJsrxx'

/** 驾驶人资格校验，无法确认通过时停止办理 */
export const BJZ_PATH_CHECK_NUM: string = '/pro//applyRecordController/applyCheckNum'

/** 查询可选生效日期（返回 data.jjrqs[]） */
export const BJZ_PATH_CHECK_HANDLE: string = '/pro//applyRecordController/checkHandle'

/** 提交申请 */
export const BJZ_PATH_INSERT_APPLY: string = '/pro//applyRecordController/insertApplyRecord'

// ============================================================
// 四、超时与重试
// ============================================================

/** 连接超时 */
export const BJZ_CONNECT_TIMEOUT_MS: number = 10000

/** 读超时（只有 connectTimeout 时读取可以无限挂起，必须补） */
export const BJZ_READ_TIMEOUT_MS: number = 15000

/**
 * 业务失败重试次数。
 * 【只能 1 次】实测重试 3 次会打出账号级限流"操作过于频繁"，一锁几十分钟，
 * 比办不成更糟。这里的"次"指首次失败后的追加次数。
 */
export const BJZ_RETRY_TIMES: number = 1

/** 重试间隔（与参考实现一致） */
export const BJZ_RETRY_INTERVAL_MS: number = 5000

/** 换 jjzToken 时遇到"人数较多"的等待 */
export const BJZ_BUSY_WAIT_MS: number = 5000

// ============================================================
// 五、业务常量
// ============================================================

/** 接口成功码 */
export const BJZ_CODE_OK: number = 200

/** 登录接口成功码（字符串 '0'，与业务接口不同） */
export const BJZ_LOGIN_OK: string = '0'

/** 六环内证类型码 */
export const BJZ_TYPE_INNER: string = '01'

/** 六环外证类型码 */
export const BJZ_TYPE_OUTER: string = '02'

/** 六环外证有效期（天） */
export const BJZ_VALID_DAYS: number = 7

/** 申请结果不明确时只回查，不重发。 */
export const BJZ_VERIFY_WAITS: Array<number> = [0, 3000, 5000]
