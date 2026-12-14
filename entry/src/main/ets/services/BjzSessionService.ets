/**
 * 京行 - 进京证会话
 *
 * 【职责】只回答一个问题：现在能不能用交管业务接口，用的 token 是哪来的。
 * 不碰证件数据，不碰办证流程。
 *
 * 【为什么只存 token、不存密码】
 * 密码登录要过图形验证码，前端和服务端双层拦（前端 `if (pwMobile && pwCaptcha && pwPassword)`
 * 直接不发请求，服务端还有 5021「请输入图形验证码」），去不掉。所以"自动"的天花板
 * 不取决于密码，而取决于 SSO token 能活多久。
 *
 * 整条链上只有两段凭证：
 *   1) SSO token：密码登录换来的，唯一需要用户在场的产物，有效期以天计；
 *   2) jjzToken：由 SSO 换来的业务令牌，短命，401 就用 SSO 重换，不需要用户。
 *
 * 因此"首次授权一次"成立的条件是 SSO 还在有效期内。SSO 一旦失效，
 * 必须让用户重新登录一次——这一点无法绕过，也不该假装能绕过。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { makeLogger } from '../utils/AppLog'
import { bjzPostJson, BjzHttpResult } from '../utils/BjzHttp'
import {
  BJZ_APP_ID,
  BJZ_H5_APP_ID,
  BJZ_JJZ_API_BASE,
  BJZ_PATH_LOGIN_BY_USER_CENTER
} from '../config/BjzConfig'

const log = makeLogger('BjzSession')

/** AppStorage 键：页面用 @StorageProp 监听会话状态 */
export const BJZ_SESSION_KEY: string = 'bjzSessionState'

/** 会话状态 */
export enum BjzSessionState {
  /** 从未登录 */
  NONE = 'none',
  /** 有 SSO，业务可用（jjz 可随时换） */
  ACTIVE = 'active',
  /** 凭证已失效，需要重新登录 */
  EXPIRED = 'expired'
}

/** Preferences 文件名 */
const PREF_NAME: string = 'bjz_session_store'
const KEY_SSO: string = 'ssoToken'
const KEY_JJZ: string = 'jjzToken'
const KEY_SSO_AT: string = 'ssoSavedAt'
const KEY_JJZ_AT: string = 'jjzSavedAt'

/** 取 token 的结果 */
export interface BjzTokenResult {
  ok: boolean
  token: string
  /** 需要用户重新登录 */
  needLogin: boolean
  /** 失败原因（可直接展示） */
  reason: string
}

/** 换 token 的响应结构 */
interface JjzTokenData {
  jjzToken?: string
  accessToken?: string
}

interface JjzTokenBody {
  code?: number
  msg?: string
  data?: JjzTokenData
}

/** 换 token 的请求体 */
interface LoginTokenRequest {
  token: string
  state: string
}

export class BjzSessionService {
  private store: preferences.Preferences | undefined = undefined
  private ssoToken: string = ''
  private jjzToken: string = ''

  /** 载入本地凭证并广播状态。应用入口调用一次。 */
  async init(context: common.Context): Promise<void> {
    if (this.store) {
      return
    }
    if (AppStorage.get<string>(BJZ_SESSION_KEY) === undefined) {
      AppStorage.setOrCreate<string>(BJZ_SESSION_KEY, BjzSessionState.NONE)
    }
    try {
      const store: preferences.Preferences = await preferences.getPreferences(context, PREF_NAME)
      const sso: preferences.ValueType = store.getSync(KEY_SSO, '')
      const jjz: preferences.ValueType = store.getSync(KEY_JJZ, '')
      this.store = store
      this.ssoToken = typeof sso === 'string' ? sso : ''
      this.jjzToken = typeof jjz === 'string' ? jjz : ''
      this.publishState()
      log.evt('session_store_ready', 'hasSso=' + String(this.ssoToken !== ''))
      log.i('session loaded, hasSso=' + String(this.ssoToken !== ''))
    } catch (e) {
      log.evt('session_store_failed', String(e))
      log.w('load session failed')
      this.publishState()
      throw new Error('进京证本地授权读取失败')
    }
  }

  /** 当前状态 */
  state(): BjzSessionState {
    if (this.ssoToken === '') {
      return BjzSessionState.NONE
    }
    return BjzSessionState.ACTIVE
  }

  /** 是否已授权 */
  hasSession(): boolean {
    return this.ssoToken !== ''
  }

  /**
   * 登录完成后写入 SSO token。
   * @param sso 从官方回调地址里抠出来的 token
   */
  setSsoToken(sso: string): void {
    if (sso === '') {
      return
    }
    this.ssoToken = sso
    // 旧 jjz 是上一个会话的，必须一起清掉，否则会拿旧令牌打业务接口
    this.jjzToken = ''
    this.persist(KEY_SSO, sso)
    this.persist(KEY_JJZ, '')
    this.persist(KEY_SSO_AT, String(Date.now()))
    this.publishState()
    log.i('sso token saved, len=' + String(sso.length))
  }

  /**
   * 业务接口返回 401 时调用：只清 jjzToken，SSO 留着。
   * 下一次 ensureJjzToken 会用 SSO 重新换，不需要用户在场。
   */
  invalidateJjz(): void {
    this.jjzToken = ''
    this.persist(KEY_JJZ, '')
    log.i('jjz token invalidated, sso kept')
  }

  /** SSO 也失效了：清空并要求重新登录 */
  invalidateAll(): void {
    this.ssoToken = ''
    this.jjzToken = ''
    this.persist(KEY_SSO, '')
    this.persist(KEY_JJZ, '')
    AppStorage.setOrCreate<string>(BJZ_SESSION_KEY, BjzSessionState.EXPIRED)
    log.w('session expired, need login')
  }

  /** 用户主动退出 */
  async clear(): Promise<boolean> {
    this.ssoToken = ''
    this.jjzToken = ''
    AppStorage.setOrCreate<string>(BJZ_SESSION_KEY, BjzSessionState.NONE)
    const store = this.store
    if (!store) {
      return false
    }
    try {
      store.deleteSync(KEY_SSO)
      store.deleteSync(KEY_JJZ)
      store.deleteSync(KEY_SSO_AT)
      store.deleteSync(KEY_JJZ_AT)
      await store.flush()
      return true
    } catch (err) {
      log.w('session clear failed')
      return false
    }
  }

  /**
   * 确保有一个可用的 jjzToken。
   *
   * 顺序：内存 jjz → 用 SSO 换。换失败时按官方错误分流：
   *   - 明确说 token 无效/认证失败 → 清 SSO，返回 needLogin
   *   - 其它（限流、网络） → 保留 SSO，返回可重试原因
   *
   * 【为什么不在失败时立刻重试】重试 3 次会触发账号级限流，
   * 一锁几十分钟。这里只换一次，把重试交给上层决定。
   */
  async ensureJjzToken(): Promise<BjzTokenResult> {
    if (this.jjzToken !== '') {
      return { ok: true, token: this.jjzToken, needLogin: false, reason: '' }
    }
    if (this.ssoToken === '') {
      return { ok: false, token: '', needLogin: true, reason: '尚未登录进京证账号' }
    }
    const result: BjzTokenResult = await this.exchangeJjzToken()
    return result
  }

  /** 用 SSO 换 jjzToken */
  private async exchangeJjzToken(): Promise<BjzTokenResult> {
    const url: string = BJZ_JJZ_API_BASE + BJZ_PATH_LOGIN_BY_USER_CENTER
    const referer: string = `${BJZ_JJZ_API_BASE}/login_h5_byUserCenter.html`
      + `?token=${this.ssoToken}&appId=${BJZ_H5_APP_ID}&userType=Z`
    const request: LoginTokenRequest = { token: this.ssoToken, state: BJZ_APP_ID }
    const body: string = JSON.stringify(request)
    const session = this.ssoToken
    const resp: BjzHttpResult = await bjzPostJson(url, body, '', referer)
    if (session !== this.ssoToken) {
      return { ok: false, token: '', needLogin: true, reason: '授权已变化' }
    }
    if (!resp.ok) {
      if (resp.unauthorized) {
        this.invalidateAll()
        return { ok: false, token: '', needLogin: true, reason: '登录已过期，请重新授权' }
      }
      return { ok: false, token: '', needLogin: false, reason: resp.error !== '' ? resp.error : '网络异常' }
    }
    let parsed: JjzTokenBody | undefined = undefined
    try {
      parsed = JSON.parse(resp.body) as JjzTokenBody
    } catch (e) {
      return { ok: false, token: '', needLogin: false, reason: '返回内容异常' }
    }
    const code: number = parsed.code === undefined ? -1 : parsed.code
    const data: JjzTokenData | undefined = parsed.data
    const token: string = data === undefined ? ''
      : (data.jjzToken !== undefined ? data.jjzToken : (data.accessToken !== undefined ? data.accessToken : ''))
    if ((code === 200 || code === 0) && token !== '') {
      this.jjzToken = token
      this.persist(KEY_JJZ, token)
      this.persist(KEY_JJZ_AT, String(Date.now()))
      this.publishState()
      return { ok: true, token: token, needLogin: false, reason: '' }
    }
    const msg: string = parsed.msg === undefined ? '' : parsed.msg
    // 官方用"人数较多"表示限流，此时 SSO 仍然有效，不能清
    if (msg.indexOf('人数较多') >= 0 || msg.indexOf('限流') >= 0) {
      return { ok: false, token: '', needLogin: false, reason: '交管服务繁忙，请稍后再试' }
    }
    if (msg.indexOf('token') >= 0 || msg.indexOf('Token') >= 0 || msg.indexOf('认证') >= 0
      || msg.indexOf('过期') >= 0) {
      this.invalidateAll()
      return { ok: false, token: '', needLogin: true, reason: '登录已过期，请重新授权' }
    }
    return { ok: false, token: '', needLogin: false, reason: msg !== '' ? msg : '登录失败' }
  }

  private publishState(): void {
    if (this.ssoToken === '') {
      const current: string | undefined = AppStorage.get<string>(BJZ_SESSION_KEY)
      // 已经标记过"失效"就不要退回"未登录"，否则 UI 会闪一下
      if (current !== BjzSessionState.EXPIRED) {
        AppStorage.setOrCreate<string>(BJZ_SESSION_KEY, BjzSessionState.NONE)
      }
      return
    }
    AppStorage.setOrCreate<string>(BJZ_SESSION_KEY, BjzSessionState.ACTIVE)
  }

  private async persist(key: string, value: string): Promise<void> {
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      return
    }
    try {
      // 同步更新内存缓存，避免之前排队的 put 在退出清除之后才执行。
      store.putSync(key, value)
      await store.flush()
    } catch (err) {
      log.w('persist ' + key + ' failed')
    }
  }
}

/** 全局单例 */
export const bjzSessionService: BjzSessionService = new BjzSessionService()
