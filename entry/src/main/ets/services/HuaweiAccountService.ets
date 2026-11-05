/**
 * 京行地图 - 华为账号登录服务
 *
 * 基于 Account Kit 实现两种登录方式：
 *   - 华为账号登录：「我的」页内嵌 LoginWithHuaweiIDButton（LoginType.ID），
 *     用户点击按钮完成授权，回调返回 authorizationCode / unionID / openID；
 *   - 静默登录：应用启动时调用 createLoginWithHuaweiIDRequest 且
 *     forceLogin = false，不拉起任何界面即可拿到授权码，
 *     适用于"卸载重装 / 换机后自动恢复登录"场景。
 *
 * 【能力边界，请诚实看待】
 *   - 规范流程是把 authorizationCode 交给应用服务端，由服务端换取
 *     Access Token 后解析 UnionID/OpenID（避免凭证被篡改）；
 *   - 本应用无后端，因此直接使用客户端返回的 unionID 作为登录标识，
 *     仅持久化到本地 Preferences 用于展示与状态保持，不做服务端校验；
 *   - 登录状态经 AppStorage 广播，页面用 @StorageProp 响应变化。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { util } from '@kit.ArkTS'
import { authentication } from '@kit.AccountKit'
import { BusinessError } from '@kit.BasicServicesKit'

const DOMAIN: number = 0x0800
const TAG: string = 'HuaweiAccount'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

/** AppStorage 键：是否已登录华为账号 */
const STORAGE_KEY_LOGGED_IN: string = 'hwAccountLoggedIn'

/** AppStorage 键：华为账号 UnionID */
const STORAGE_KEY_UNION_ID: string = 'hwAccountUnionId'

/** Preferences 文件名 */
const PREF_NAME: string = 'hw_account_store'

/** Preferences 键 */
const PREF_KEY_UNION_ID: string = 'unionId'

/** 登录相关错误码（Account Kit） */
export enum HuaweiAuthErrorCode {
  /** 应用配置错误：module.json5 未配 client_id，或 Client ID 与 AGC 不一致 */
  ERROR_CODE_CONFIG_INVALID = 1001502003,
  /** 应用未在 AGC 开通账号服务 / 签名指纹未配置 */
  ERROR_CODE_APP_NOT_CONFIGURED = 1001500001,
  /** 用户未登录华为账号 */
  ERROR_CODE_LOGIN_OUT = 1001502001,
  /** 网络错误 */
  ERROR_CODE_NETWORK_ERROR = 1001502005,
  /** 内部错误 */
  ERROR_CODE_INTERNAL_ERROR = 1001502009,
  /** 用户取消授权 */
  ERROR_CODE_USER_CANCEL = 1001502012,
  /** 用户未同意协议 */
  ERROR_CODE_AGREEMENT_NOT_ACCEPTED = 1005300001,
  /** 系统服务异常 */
  ERROR_CODE_SYSTEM_SERVICE = 12300001,
  /** 重复请求 */
  ERROR_CODE_REQUEST_REFUSE = 1001500002
}

/** 把 Account Kit 错误翻译成用户可读的提示文案 */
export function describeHuaweiAuthError(error: BusinessError): string {
  // 这两个码全是配置问题，不翻译成"稍后重试"就是在坑使用者：
  // 应用没有后端，重试一百次也是同一个结果，必须直接指向 AGC 配置。
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_CONFIG_INVALID) {
    return '应用未完成华为账号配置（Client ID 缺失或不匹配），请检查 AGC 项目设置'
  }
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_APP_NOT_CONFIGURED) {
    return '华为账号服务未开通或签名指纹未在 AGC 配置，请检查 AGC 应用信息'
  }
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_LOGIN_OUT) {
    return '未登录华为账号，请先在系统设置中登录'
  }
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_NETWORK_ERROR) {
    return '网络异常，请检查网络后重试'
  }
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_AGREEMENT_NOT_ACCEPTED) {
    return '请先阅读并勾选同意相关协议'
  }
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_USER_CANCEL) {
    return '已取消授权'
  }
  if (error.code === HuaweiAuthErrorCode.ERROR_CODE_REQUEST_REFUSE) {
    return '操作过于频繁，请稍后重试'
  }
  return '登录失败，请稍后重试'
}

/** 静默登录结果：成功只认 LOGGED_IN，其余都是具体失败原因 */
export enum SilentLoginResult {
  /** 拿到有效凭证，登录态已广播并持久化 */
  LOGGED_IN = 'logged_in',
  /** 用户没登录系统华为账号 —— 正常业务分支，不算故障 */
  ACCOUNT_NOT_LOGIN = 'account_not_login',
  /** AGC 配置有误（client_id / 签名指纹），必须改正才能用 */
  CONFIG_INVALID = 'config_invalid',
  /** 网络异常 */
  NETWORK_ERROR = 'network_error',
  /** 其他失败 */
  FAILED = 'failed'
}

/** 静默登录的详细结果：result 决定分支，code/message 供页面显示原始错误，避免只看到一个笼统提示 */
export interface SilentLoginOutcome {
  result: SilentLoginResult
  /** Account Kit 原始错误码；成功时为 0 */
  code: number
  /** Account Kit 原始错误消息；成功时为空串 */
  message: string
}

export class HuaweiAccountService {
  private store: preferences.Preferences | undefined = undefined

  /** 载入本地持久化的登录状态并广播到 AppStorage。应用入口调用一次。 */
  init(context: common.Context): void {
    preferences.getPreferences(context, PREF_NAME)
      .then((store: preferences.Preferences): void => {
        this.store = store
        const saved: preferences.ValueType = store.getSync(PREF_KEY_UNION_ID, '')
        const unionId: string = typeof saved === 'string' ? saved : ''
        if (unionId.length > 0) {
          this.broadcastLogin(unionId)
          // 曾登录过：静默登录刷新凭证（forceLogin=false，未登录华为账号时不拉起界面）
          this.silentLogin()
        } else {
          this.broadcastLogout()
        }
        logi('account state loaded, logged in: ' + (unionId.length > 0))
      })
      .catch((): void => {
        logw('load account state failed, fallback to guest')
        this.broadcastLogout()
      })
  }

  /** 当前是否已登录华为账号 */
  isLoggedIn(): boolean {
    return AppStorage.get<boolean>(STORAGE_KEY_LOGGED_IN) === true
  }

  /** 当前登录用户的 UnionID（未登录返回空串） */
  getUnionId(): string {
    return AppStorage.get<string>(STORAGE_KEY_UNION_ID) ?? ''
  }

  /**
   * 静默登录：不弹任何界面，华为账号已登录即返回授权结果。
   * 适用于应用启动时自动恢复登录态；未登录华为账号会抛 1001502001。
   */
  async silentLogin(): Promise<SilentLoginOutcome> {
    try {
      const request: authentication.LoginWithHuaweiIDRequest =
        new authentication.HuaweiIDProvider().createLoginWithHuaweiIDRequest()
      // false 表示静默登录：不强制拉起华为账号登录页
      request.forceLogin = false
      // state 用于一致性比对，防跨站攻击
      request.state = util.generateRandomUUID()
      const controller: authentication.AuthenticationController = new authentication.AuthenticationController()
      const response: authentication.AuthenticationResponse = await controller.executeRequest(request)
      const loginResponse: authentication.LoginWithHuaweiIDResponse =
        response as authentication.LoginWithHuaweiIDResponse
      const requestState: string = request.state ?? ''
      const responseState: string = loginResponse.state ?? ''
      if (requestState !== responseState) {
        logw('silent login state mismatch, drop response')
        return { result: SilentLoginResult.FAILED, code: 0, message: 'state mismatch' }
      }
      const credential: authentication.LoginWithHuaweiIDCredential | undefined = loginResponse.data
      if (credential === undefined || credential.unionID.length === 0) {
        logw('silent login got empty credential')
        return { result: SilentLoginResult.FAILED, code: 0, message: 'empty credential' }
      }
      this.broadcastLogin(credential.unionID)
      this.persist(credential.unionID)
      logi('silent login succeeded')
      return { result: SilentLoginResult.LOGGED_IN, code: 0, message: '' }
    } catch (error) {
      const err = error as BusinessError
      logw(`silent login failed, code: ${err.code}, message: ${err.message}`)
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_LOGIN_OUT) {
        return { result: SilentLoginResult.ACCOUNT_NOT_LOGIN, code: err.code, message: err.message }
      }
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_CONFIG_INVALID
        || err.code === HuaweiAuthErrorCode.ERROR_CODE_APP_NOT_CONFIGURED) {
        return { result: SilentLoginResult.CONFIG_INVALID, code: err.code, message: err.message }
      }
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_NETWORK_ERROR) {
        return { result: SilentLoginResult.NETWORK_ERROR, code: err.code, message: err.message }
      }
      return { result: SilentLoginResult.FAILED, code: err.code, message: err.message }
    }
  }

  /**
   * 记录华为账号登录成功（「我的」页登录按钮回调拿到凭证后调用）。
   * @returns unionID 是否有效；有效时登录态已广播并持久化
   */
  saveLoginCredential(unionId: string): boolean {
    if (unionId.length === 0) {
      return false
    }
    this.broadcastLogin(unionId)
    this.persist(unionId)
    logi('huawei id login saved')
    return true
  }

  /** 退出登录：清空本地登录态（不影响系统华为账号） */
  logout(): void {
    this.broadcastLogout()
    this.persist('')
    logi('huawei id logout')
  }

  private broadcastLogin(unionId: string): void {
    AppStorage.setOrCreate<string>(STORAGE_KEY_UNION_ID, unionId)
    AppStorage.setOrCreate<boolean>(STORAGE_KEY_LOGGED_IN, true)
  }

  private broadcastLogout(): void {
    AppStorage.setOrCreate<string>(STORAGE_KEY_UNION_ID, '')
    AppStorage.setOrCreate<boolean>(STORAGE_KEY_LOGGED_IN, false)
  }

  /** 把 UnionID 写入本地存储（失败不影响当前会话，仅下次启动回退为游客） */
  private persist(unionId: string): void {
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      logw('persist skipped: store not ready')
      return
    }
    store.put(PREF_KEY_UNION_ID, unionId)
      .then((): Promise<void> => {
        return store.flush()
      })
      .catch((): void => {
        logw('persist unionId failed')
      })
  }
}

/** 全局单例 */
export const huaweiAccountService: HuaweiAccountService = new HuaweiAccountService()
