/**
 * 京行 - 华为账号登录服务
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

/** AppStorage 键：华为账号 UnionID（页面用 @StorageProp 引用这个字面量） */
export const STORAGE_KEY_UNION_ID: string = 'hwAccountUnionId'

/** AppStorage 键：账号昵称（未授权 profile 时为空串） */
export const STORAGE_KEY_NICKNAME: string = 'hwAccountNickName'

/** AppStorage 键：账号头像 URL（未授权 profile 时为空串） */
export const STORAGE_KEY_AVATAR: string = 'hwAccountAvatarUrl'

/** Preferences 文件名 */
const PREF_NAME: string = 'hw_account_store'

/** Preferences 键 */
const PREF_KEY_UNION_ID: string = 'unionId'

/** Preferences 键：昵称与头像（JSON，含归属 unionID） */
const PREF_KEY_PROFILE: string = 'profile'

/**
 * 本地缓存的账号资料。
 *
 * 【为什么带 unionId】资料来自一次显式授权，属于"某个华为账号"。
 * 换账号后旧资料必须失效，否则 B 账号会顶着 A 的头像——判断依据只能是 unionId。
 */
interface StoredProfile {
  unionId: string
  nickName: string
  avatarUri: string
}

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

/**
 * 静默授权失败后，还值不值得再弹一次授权页。
 *
 * 只排除"弹页也解决不了"的确定性失败：配置错、网络断、系统服务忙、请求过于频繁——
 * 这几类重发一次只是多弹一屏再失败一次。其余错误（含"用户还没同意过 profile"）
 * 都可能是没授权导致的，值得走一次显式授权让用户同意。
 */
function isAuthorizableFailure(code: number): boolean {
  return code !== HuaweiAuthErrorCode.ERROR_CODE_CONFIG_INVALID
    && code !== HuaweiAuthErrorCode.ERROR_CODE_APP_NOT_CONFIGURED
    && code !== HuaweiAuthErrorCode.ERROR_CODE_NETWORK_ERROR
    && code !== HuaweiAuthErrorCode.ERROR_CODE_SYSTEM_SERVICE
    && code !== HuaweiAuthErrorCode.ERROR_CODE_REQUEST_REFUSE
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
  /**
   * 本次从系统拿到的 unionID；失败时为空串。
   *
   * 【为什么要带出来】调用方需要判断"本机当前账号"是否就是本地记录的那个。
   * 只看 result 无法区分"同一个账号续期"和"换了个账号"，后者必须更新本地记录，
   * 否则下次启动会拿旧记录再比一次，界面来回跳。
   */
  unionId: string
}

/**
 * 「完善头像昵称」的结果。
 *
 * 【为什么要单独一套结果】这条路径和登录是两回事：登录是静默或一键完成，
 * 完善资料一定会弹系统授权页，用户随时可能取消。取消属于正常交互，
 * 页面不能弹"失败"，只能安静退回色块头像。
 */
export interface ProfileOutcome {
  /** 拿到了至少一项资料并已缓存 */
  ok: boolean
  /** 用户主动取消授权（正常交互，不提示错误） */
  cancelled: boolean
  nickName: string
  avatarUri: string
  /** 失败原因（ok=true 时为空串） */
  message: string
}

/**
 * 单次授权尝试的结果（内部用，不对外）。
 *
 * 【为什么要多一个 needAuthorize】静默授权拿不到资料有两种截然不同的原因：
 * 账号从没同意过 profile（该弹页让他同意），或者网络/配置有问题（弹页也没用）。
 * 只有前者才值得再走一次显式授权，所以要把"要不要再弹页"单独带出来，
 * 不能靠 ProfileOutcome.message 反推。
 */
interface ProfileAttempt {
  outcome: ProfileOutcome
  /** true = 这次没拿到资料但可以再走一次显式授权（必然弹系统授权页） */
  needAuthorize: boolean
}

export class HuaweiAccountService {
  private store: preferences.Preferences | undefined = undefined

  /** 本地缓存的昵称头像；undefined = 从未授权过 profile */
  private profile: StoredProfile | undefined = undefined

  /** 静默补资料是否在飞：防止冷启动核对与手动登录前后脚各发一次授权请求 */
  private profileRestoring: boolean = false

  /**
   * UIAbility 上下文。
   * 静默登录不需要它，但「完善资料」要拉起系统授权页——SDK 明确要求
   * 传入 UIAbilityContext，否则返回 401（Incorrect context parameter type）。
   */
  private abilityContext: common.UIAbilityContext | undefined = undefined

  /**
   * 载入本地持久化的登录状态，并与**本机当前华为账号**校验后才广播。
   *
   * 【为什么不直接信任本地记录】Preferences 会随系统云备份/换机克隆一起迁移，
   * 而登录凭证是绑定"某个华为账号"的。直接读本地就广播登录态，会出现：
   * 在 A 设备登录过 → 备份被恢复到 B 设备 → B 设备一装上就显示"已登录 A"，
   * 哪怕 B 上登录的是另一个华为账号、甚至根本没登录华为账号。
   * 表现就是"不管什么设备都是同一个账号"。
   *
   * 所以顺序改成：先置为未登录 → 静默登录向系统要一次当前账号的凭证 →
   * 拿到就广播（此时 identity 一定属于本机账号）→ 拿不到就保持未登录。
   * 唯一的副作用是首帧会短暂显示未登录，但那是**真实状态**，比显示别人的身份强。
   */
  init(context: common.Context): void {
    this.abilityContext = context as common.UIAbilityContext
    preferences.getPreferences(context, PREF_NAME)
      .then((store: preferences.Preferences): void => {
        this.store = store
        this.loadProfile(store)
        const saved: preferences.ValueType = store.getSync(PREF_KEY_UNION_ID, '')
        const unionId: string = typeof saved === 'string' ? saved : ''
        if (unionId.length === 0) {
          this.broadcastLogout()
          logi('account state loaded, no local record')
          return
        }
        // 本地有记录 ≠ 本机有效：先按未登录对外，再用静默登录向系统核对。
        // 核对通过后 silentLogin 内部会重新广播正确的登录态。
        this.broadcastLogout()
        logi('local record found, verifying against current device account')
        this.verifySavedLogin(unionId)
      })
      .catch((): void => {
        logw('load account state failed, fallback to guest')
        this.broadcastLogout()
      })
  }

  /**
   * 用本机当前华为账号的凭证核对本地记录。
   *
   * 【必须逐字比对 unionID，不能只看"静默登录成功了没"】
   * silentLogin 成功只说明**本机有华为账号**，不代表它就是本地记录里的那个账号。
   * 少这一步就会出现两种串号：
   *   - 本地记着 A、本机登录的是 B：静默登录成功 → 登录态变成 B，
   *     但本地 Preferences 里还是 A，下次启动又变回 A，来回横跳；
   *   - 本地记着 A、本机没登录华为账号：静默登录失败，
   *     若沿用旧逻辑"失败也不清"，A 就会一直挂在界面上。
   * 所以三条分支要分开处理：一致才留、不一致就换、拿不到就清。
   */
  private verifySavedLogin(savedUnionId: string): void {
    this.silentLogin()
      .then((outcome: SilentLoginOutcome): void => {
        if (outcome.result === SilentLoginResult.LOGGED_IN) {
          // silentLogin 已把本机真实账号广播出去；这里只补一件事——
          // 让本地记录跟上本机账号，否则下次启动还会拿旧记录去核对。
          if (outcome.unionId === savedUnionId) {
            logi('saved login matches current device account')
          } else {
            logw('saved login belongs to another account, switch local record to current one')
            this.persist(outcome.unionId)
          }
          return
        }
        // 只有"明确未登录系统华为账号"才清本地记录；
        // 网络抖动、AGC 配置错误、其他临时失败都保留记录允许下次重试——
        // 短暂断网不该把用户在本地界面上登出。
        if (outcome.result === SilentLoginResult.ACCOUNT_NOT_LOGIN) {
          logw('saved login not verifiable (account not login), discard local record')
          this.discardSavedLogin()
          return
        }
        logw('saved login verify failed (' + outcome.result + '), keep local record for retry')
        this.broadcastLogout()
      })
      .catch((): void => {
        // 异常多为临时性（系统服务忙/网络断）：保留记录，仅按未登录对外
        logw('saved login verify threw, keep local record for retry')
        this.broadcastLogout()
      })
  }

  /** 丢弃本地登录记录并广播未登录（系统华为账号本身不受影响） */
  private discardSavedLogin(): void {
    this.broadcastLogout()
    this.persist('')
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
        return { result: SilentLoginResult.FAILED, code: 0, message: 'state mismatch', unionId: '' }
      }
      const credential: authentication.LoginWithHuaweiIDCredential | undefined = loginResponse.data
      if (credential === undefined || credential.unionID.length === 0) {
        logw('silent login got empty credential')
        return { result: SilentLoginResult.FAILED, code: 0, message: 'empty credential', unionId: '' }
      }
      // 广播的是**系统当前账号**的 unionID，不是本地记录里的那个。
      // 这一步已经保证了"每台设备只显示自己登录的账号"。
      this.broadcastLogin(credential.unionID)
      this.persist(credential.unionID)
      // 登录成功顺手静默补一次资料：已授权过的账号因此重装后也不必点「完善资料」
      this.restoreProfileSilently(credential.unionID)
      logi('silent login succeeded')
      return { result: SilentLoginResult.LOGGED_IN, code: 0, message: '', unionId: credential.unionID }
    } catch (error) {
      const err = error as BusinessError
      logw(`silent login failed, code: ${err.code}, message: ${err.message}`)
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_LOGIN_OUT) {
        return { result: SilentLoginResult.ACCOUNT_NOT_LOGIN, code: err.code, message: err.message, unionId: '' }
      }
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_CONFIG_INVALID
        || err.code === HuaweiAuthErrorCode.ERROR_CODE_APP_NOT_CONFIGURED) {
        return { result: SilentLoginResult.CONFIG_INVALID, code: err.code, message: err.message, unionId: '' }
      }
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_NETWORK_ERROR) {
        return { result: SilentLoginResult.NETWORK_ERROR, code: err.code, message: err.message, unionId: '' }
      }
      return { result: SilentLoginResult.FAILED, code: err.code, message: err.message, unionId: '' }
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
    // 与静默登录同一套：点按钮登录成功后也补一次资料，已有授权就直接显示头像
    this.restoreProfileSilently(unionId)
    logi('huawei id login saved')
    return true
  }

  // 【不再提供 logout()】
  // 身份由本机华为账号决定：清掉本地记录后，下次启动 init() 会再向系统要当前账号，
  // 系统原样返回同一个 unionID，又变回已登录——对外暴露一个"退不掉"的方法只会误导。
  // 应用内唯一该清登录态的场景是 verifySavedLogin() 发现账号对不上（discardSavedLogin），
  // 那是内部纠错，不是用户操作，所以走私有方法即可。

  /**
   * 从本地读取缓存的昵称头像。
   *
   * 解析失败按"没有资料"处理：这份 JSON 是我们自己写的，
   * 坏了也只影响头像显示，不值得为它中断登录流程。
   */
  private loadProfile(store: preferences.Preferences): void {
    const raw: preferences.ValueType = store.getSync(PREF_KEY_PROFILE, '')
    if (typeof raw !== 'string' || raw.length === 0) {
      this.profile = undefined
      return
    }
    try {
      const parsed: StoredProfile = JSON.parse(raw) as StoredProfile
      this.profile = (typeof parsed.unionId === 'string' && parsed.unionId.length > 0)
        ? parsed
        : undefined
    } catch (err) {
      logw('cached profile parse failed, ignore')
      this.profile = undefined
    }
  }

  private broadcastLogin(unionId: string): void {
    AppStorage.setOrCreate<string>(STORAGE_KEY_UNION_ID, unionId)
    AppStorage.setOrCreate<boolean>(STORAGE_KEY_LOGGED_IN, true)
    this.broadcastProfile(unionId)
  }

  /**
   * 把昵称头像广播出去。
   *
   * 【必须比对 unionId】缓存属于"某个华为账号"，换账号后旧资料要立刻失效。
   * 这里只广播不删除：换回原账号时资料还在，不必让用户重新授权一次。
   */
  private broadcastProfile(unionId: string): void {
    const cached: StoredProfile | undefined = this.profile
    if (cached !== undefined && cached.unionId === unionId) {
      AppStorage.setOrCreate<string>(STORAGE_KEY_NICKNAME, cached.nickName)
      AppStorage.setOrCreate<string>(STORAGE_KEY_AVATAR, cached.avatarUri)
      return
    }
    AppStorage.setOrCreate<string>(STORAGE_KEY_NICKNAME, '')
    AppStorage.setOrCreate<string>(STORAGE_KEY_AVATAR, '')
  }

  private broadcastLogout(): void {
    AppStorage.setOrCreate<string>(STORAGE_KEY_UNION_ID, '')
    AppStorage.setOrCreate<boolean>(STORAGE_KEY_LOGGED_IN, false)
    AppStorage.setOrCreate<string>(STORAGE_KEY_NICKNAME, '')
    AppStorage.setOrCreate<string>(STORAGE_KEY_AVATAR, '')
  }

  /** 当前账号昵称（未授权 profile 时为空串） */
  getNickName(): string {
    return AppStorage.get<string>(STORAGE_KEY_NICKNAME) ?? ''
  }

  /** 当前账号头像 URL（未授权 profile 时为空串） */
  getAvatarUrl(): string {
    return AppStorage.get<string>(STORAGE_KEY_AVATAR) ?? ''
  }

  /**
   * 申请华为账号的头像与昵称（scope = profile）。
   *
   * 【两步走：先静默，再显式】
   * 第一次发 forceAuthorization = false：账号此前同意过 profile 时，系统直接返回
   * 昵称头像、**不弹任何界面**（重装/换机后点一下就能恢复头像）。
   * 只有静默拿不到资料才发第二次 forceAuthorization = true，由系统拉起授权页。
   *
   * 【为什么不能只发静默】没授权过的账号在静默模式下不弹页、只拿不到资料，
   * 那样「完善资料」就成了永远点不出结果的死按钮。
   *
   * 【为什么不能只发显式】显式每次必弹页，已授权过的账号也要再点一次同意，
   * 重装一次烦一次。
   *
   * 【只接受当前账号的资料】授权页理论上会带上本机当前账号，
   * 但仍要拿返回的 unionID 与已登录账号比对：不一致时采纳就等于
   * 让 B 账号顶了 A 的昵称，这类串号问题排查起来极其费时。
   */
  async requestProfile(): Promise<ProfileOutcome> {
    const unionId: string = this.getUnionId()
    if (unionId.length === 0) {
      return { ok: false, cancelled: false, nickName: '', avatarUri: '', message: '请先登录' }
    }
    const silent: ProfileAttempt = await this.authorizeProfile(unionId, false)
    if (!silent.needAuthorize) {
      return silent.outcome
    }
    logi('profile silent attempt got nothing, fall back to explicit authorization')
    const explicit: ProfileAttempt = await this.authorizeProfile(unionId, true)
    return explicit.outcome
  }

  /**
   * 发一次 profile 授权请求。
   *
   * @param force true = 强制拉起系统授权页；false = 静默，已授权过才有结果
   */
  private async authorizeProfile(unionId: string, force: boolean): Promise<ProfileAttempt> {
    const ctx: common.UIAbilityContext | undefined = this.abilityContext
    if (ctx === undefined) {
      return {
        needAuthorize: false,
        outcome: { ok: false, cancelled: false, nickName: '', avatarUri: '', message: '登录上下文未就绪，请重启应用后重试' }
      }
    }
    try {
      // 必须经 Provider 工厂创建：直接 new 这个类在运行时不是可调用的构造函数
      // （报 "Constructor is false"），与 createLoginWithHuaweiIDRequest 同一套用法。
      const request: authentication.AuthorizationWithHuaweiIDRequest =
        new authentication.HuaweiIDProvider().createAuthorizationWithHuaweiIDRequest()
      request.scopes = ['profile', 'openid']
      // 静默时不弹页；已授权过的账号因此能直接拿到资料
      request.forceAuthorization = force
      request.state = util.generateRandomUUID()
      const controller: authentication.AuthenticationController =
        new authentication.AuthenticationController(ctx)
      const response: authentication.AuthenticationResponse = await controller.executeRequest(request)
      const authResponse: authentication.AuthorizationWithHuaweiIDResponse =
        response as authentication.AuthorizationWithHuaweiIDResponse
      if ((request.state ?? '') !== (authResponse.state ?? '')) {
        logw('profile auth state mismatch, drop response')
        return {
          needAuthorize: false,
          outcome: { ok: false, cancelled: false, nickName: '', avatarUri: '', message: '授权校验失败，请重试' }
        }
      }
      const credential: authentication.AuthorizationWithHuaweiIDCredential | undefined = authResponse.data
      if (credential === undefined) {
        logw('profile authorization returned no credential, force=' + force)
        return {
          needAuthorize: !force,
          outcome: { ok: false, cancelled: false, nickName: '', avatarUri: '', message: '未获得账号资料' }
        }
      }
      const credUnionId: string = credential.unionID ?? ''
      if (credUnionId.length > 0 && credUnionId !== unionId) {
        logw('profile belongs to another account, discard')
        return {
          needAuthorize: false,
          outcome: { ok: false, cancelled: false, nickName: '', avatarUri: '', message: '授权账号与当前登录不一致' }
        }
      }
      const nickName: string = credential.nickName ?? ''
      const avatarUri: string = credential.avatarUri ?? ''
      if (nickName.length === 0 && avatarUri.length === 0) {
        // 用户可能只同意了一部分 scope，或账号本身没设置昵称头像
        logw('profile authorization returned empty fields, force=' + force)
        return {
          needAuthorize: !force,
          outcome: { ok: false, cancelled: false, nickName: '', avatarUri: '', message: '未获得昵称或头像' }
        }
      }
      this.saveProfile(unionId, nickName, avatarUri)
      logi('profile saved (' + (force ? 'explicit' : 'silent') + '), nick='
        + (nickName.length > 0 ? 'yes' : 'no') + ' avatar=' + (avatarUri.length > 0 ? 'yes' : 'no'))
      return {
        needAuthorize: false,
        outcome: { ok: true, cancelled: false, nickName: nickName, avatarUri: avatarUri, message: '' }
      }
    } catch (error) {
      const err = error as BusinessError
      logw(`profile authorization failed, force=${force}, code: ${err.code}, message: ${err.message}`)
      if (err.code === HuaweiAuthErrorCode.ERROR_CODE_USER_CANCEL) {
        return {
          needAuthorize: false,
          outcome: { ok: false, cancelled: true, nickName: '', avatarUri: '', message: '' }
        }
      }
      // 静默失败要不要再弹一次页，看这个错是不是"弹页也解决不了"：
      // 配置错、网络断、系统服务忙、请求过于频繁，重发一次只是多弹一屏再失败。
      return {
        needAuthorize: !force && isAuthorizableFailure(err.code),
        outcome: {
          ok: false, cancelled: false, nickName: '', avatarUri: '',
          message: describeHuaweiAuthError(err)
        }
      }
    }
  }

  /** 缓存资料并立刻广播，界面无需等下次启动 */
  private saveProfile(unionId: string, nickName: string, avatarUri: string): void {
    const profile: StoredProfile = { unionId: unionId, nickName: nickName, avatarUri: avatarUri }
    this.profile = profile
    this.broadcastProfile(unionId)
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      logw('persist profile skipped: store not ready')
      return
    }
    store.put(PREF_KEY_PROFILE, JSON.stringify(profile))
      .then((): Promise<void> => {
        return store.flush()
      })
      .catch((): void => {
        logw('persist profile failed')
      })
  }

  /**
   * 登录成功后静默补一次资料（force = false，绝不弹页）。
   *
   * 【为什么值得做】profile 授权是账号级的，重装/换机后本地 Preferences 没了，
   * 但系统侧的同意还在。不主动要一次，用户就得自己点「完善资料」——而这件事
   * 应用完全能在后台做完，用户全程看不到界面。
   *
   * 【为什么失败必须静默】触发点是登录成功，不是用户点「完善资料」：
   * 用户没请求过资料，所以不能弹授权页、也不能弹错误提示，拿不到就保持色块头像，
   * 等他自己点入口。这也是唯一能用 false 的地方——requestProfile 里静默失败
   * 会紧接着走一次显式授权，这里不能那样做。
   *
   * 【为什么要防重入】冷启动核对与手动点登录按钮可能前后脚都走到这里，
   * 两个授权控制器同时发请求在系统侧会互相干扰，只留一个在飞。
   */
  private restoreProfileSilently(unionId: string): void {
    if (unionId.length === 0 || this.profileRestoring) {
      return
    }
    const cached: StoredProfile | undefined = this.profile
    if (cached !== undefined && cached.unionId === unionId && cached.avatarUri.length > 0) {
      return
    }
    this.profileRestoring = true
    this.authorizeProfile(unionId, false)
      .then((attempt: ProfileAttempt): void => {
        this.profileRestoring = false
        logi(attempt.outcome.ok
          ? 'profile restored silently after login'
          : 'profile silent restore got nothing, keep fallback avatar')
      })
      .catch((): void => {
        this.profileRestoring = false
        logw('profile silent restore threw, ignore')
      })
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

/** AppStorage 键：跨页发起的「请先登录」提示（"我的"页消费后清空） */
export const STORAGE_KEY_LOGIN_TIP: string = 'loginRequiredTip'

/** AppStorage 键：当前 Tab 下标（Index 用 @StorageLink 双向绑定，写它即切页） */
const STORAGE_KEY_SELECTED_TAB: string = 'selectedTab'

/** 「我的」页的 Tab 下标：跳转登录入口的目标 */
const TAB_MINE: number = 2

/**
 * 登录提示文案。按用户实际做了什么来写，不写一句通用的"路线规划"——
 * 用户在收藏页点的是「导航」，却被告知"路线规划需要登录"，会以为自己点错了按钮。
 */
export const LOGIN_TIP_ROUTE: string = '路线规划需登录华为账号，请先完成登录'
export const LOGIN_TIP_NAVI: string = '导航需登录华为账号，请先完成登录'
export const LOGIN_TIP_FAVORITE: string = '收藏需登录华为账号，请先完成登录'
export const LOGIN_TIP_COMMENT: string = '评论需登录华为账号，请先完成登录'

/**
 * 登录门槛：路线规划/导航这类功能未登录时拦截。
 *
 * 【统一在这里判定，不各页面各写一遍】触发入口有八处（信息卡「路线」、
 * 面板「开始规划」、切模式重算、长按设起点/终点/途经点/避让点、收藏页「路线/导航」），
 * 口径必须一致，否则总有一个入口漏掉，用户就还能绕过登录。
 *
 * @param tip 具体是哪个功能被拦了（用 LOGIN_TIP_ROUTE / LOGIN_TIP_NAVI），
 *   不要传一句通用文案，否则用户看到的提示和他点的按钮对不上。
 * @param switchToMinePage 是否跳到「我的」页。地图页内部拦截传 false：
 *   用户在操作地图，直接跳走会打断上下文，只在原地 toast。
 * @returns true = 已登录，调用方可以继续；false = 已拦截
 */
export function requireLogin(tip: string, switchToMinePage: boolean): boolean {
  if (huaweiAccountService.isLoggedIn()) {
    return true
  }
  AppStorage.setOrCreate<string>(STORAGE_KEY_LOGIN_TIP, tip)
  if (switchToMinePage) {
    // 与收藏页跳地图同一套机制：写 AppStorage，Index 的 @StorageLink 感知后切页
    AppStorage.setOrCreate<number>(STORAGE_KEY_SELECTED_TAB, TAB_MINE)
  }
  logw('blocked by login gate, switchToMinePage=' + switchToMinePage + ', tip=' + tip)
  return false
}

/** 路线规划登录门槛 */
export function requireLoginForRoute(switchToMinePage: boolean): boolean {
  return requireLogin(LOGIN_TIP_ROUTE, switchToMinePage)
}

/** 导航登录门槛（应用内导航 / 拉起花瓣地图导航 / 收藏页「导航」都走这里） */
export function requireLoginForNavi(switchToMinePage: boolean): boolean {
  return requireLogin(LOGIN_TIP_NAVI, switchToMinePage)
}

/**
 * 收藏登录门槛。
 *
 * 【只拦"新增收藏"，不拦"取消收藏"】取消收藏属于用户清理自己的数据，
 * 退出登录后也应该能做——否则登录前收的东西就没法删了。
 */
export function requireLoginForFavorite(switchToMinePage: boolean): boolean {
  return requireLogin(LOGIN_TIP_FAVORITE, switchToMinePage)
}

/**
 * 评论登录门槛。
 *
 * 【只拦"发布"，不拦"查看"】读评论不该要登录——用户来看这个路口的情况，
 * 先逼他登录只会把人赶走。发评论才需要账号标识，因为要限流、要能追责。
 */
export function requireLoginForComment(switchToMinePage: boolean): boolean {
  return requireLogin(LOGIN_TIP_COMMENT, switchToMinePage)
}

/**
 * 「我的」页展示提示时的措辞。
 *
 * 别的地方说"请先到我的页登录"，是因为用户不在这一页；
 * 而提示就渲染在「我的」页的登录按钮上方，再补一句"请到我的页登录"等于让用户
 * 在原地再找一次自己——这里只保留"需登录"的结论，把动作交给下面的按钮。
 */
export function loginTipForMinePage(tip: string): string {
  return tip.replace('，请先完成登录', '').replace('，请先到"我的"页登录', '')
}
