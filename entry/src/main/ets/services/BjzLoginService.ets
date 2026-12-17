/**
 * 京行 - 进京证原生登录
 *
 * 复刻官方登录页的四步，让用户只看到三个输入框，不看到官方页面：
 *   ① GET goUserLogin → 302，Location 带 pubKey，Set-Cookie 带会话
 *   ② GET generateCaptcha → 图片 + Set-Cookie（验证码绑会话）
 *   ③ POST doUserLoginByPwd → 加密凭据 + 验证码，返回 redirectUrl 里的 code
 *   ④ GET sso/callback/userauth?code= → 302，Location 带 token
 *
 * 【密码只在本函数里活一次】不落盘、不进日志、登录结束立刻随作用域释放。
 * 应用保存的只有第 ④ 步拿到的 token。
 *
 * 【鸿蒙 http 的两个坑】
 *   1) 没有 cookie jar：Set-Cookie 要自己收、自己回传；
 *   2) `maxRedirects: 0` 不返回 302，而是抛 2300047——跳转头只能从
 *      `on('headersReceive')` 捞，该事件在抛错前已经触发。
 * 所以这里的请求方法永远是"先挂监听、再发请求、异常也继续读已收到的头"。
 */

import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { makeLogger } from '../utils/AppLog'
import { buildEncryptData, buildSmsEncryptData, bytesToBase64 } from '../utils/BjzCrypto'
import {
  BJZ_AUTH_BASE,
  BJZ_CLIENT_ID,
  BJZ_CONNECT_TIMEOUT_MS,
  BJZ_LOGIN_URL,
  BJZ_PATH_CAPTCHA,
  BJZ_PATH_LOGIN_BY_PWD,
  BJZ_PATH_LOGIN_BY_SMS,
  BJZ_PATH_SEND_SMS,
  BJZ_READ_TIMEOUT_MS,
  BJZ_SSO_STATE,
  BJZ_SSP_BASE
} from '../config/BjzConfig'

const log = makeLogger('BjzLogin')

/** 登录失败类型 */
export enum BjzLoginFailure {
  NONE = 0,
  /** 网络/服务不可达 */
  NETWORK = 1,
  /** 验证码错误或过期 */
  CAPTCHA = 2,
  /** 账号或密码错误 */
  CREDENTIALS = 3,
  /** 触发限流 */
  LOCKED = 4,
  /** 登录会话失效，需要重新建立会话 */
  SESSION = 5,
  /** 其它 */
  UNKNOWN = 6
}

/** 一次登录的结果 */
export interface BjzLoginResult {
  ok: boolean
  /** 成功时的 SSO token */
  token: string
  failure: BjzLoginFailure
  /** 可直接展示的一句话 */
  message: string
}

/** 验证码结果 */
export interface BjzCaptchaResult {
  ok: boolean
  /** 可直接喂给 Image 的 data URI */
  imageUri: string
  message: string
}

/** 发送短信的结果 */
export interface BjzSmsResult {
  ok: boolean
  message: string
}

/** 一次裸请求的结果 */
interface BjzRawResponse {
  status: number
  text: string
  buffer: Uint8Array
  error: string
}

/** 登录响应结构 */
interface LoginRedirect {
  code?: string
  redirectUrl?: string
}

interface LoginMeta {
  code?: string
  message?: string
}

interface LoginBody {
  meta?: LoginMeta
  data?: LoginRedirect
  message?: string
}

export class BjzLoginService {
  /** 会话 cookie（name → value） */
  private cookies: Map<string, string> = new Map()
  /** 公钥（base64 DER） */
  private pubKey: string = ''
  /** 最近一次响应头里的 Location */
  private lastLocation: string = ''
  /** 最近一次响应头里的 Set-Cookie */
  private lastSetCookies: Array<string> = []

  /** 是否已准备好（拿到公钥） */
  isPrepared(): boolean {
    return this.pubKey !== ''
  }

  /** 登录会话失效时清空公钥和 cookie，下一次操作会重新准备。 */
  resetSession(): void {
    this.cookies.clear()
    this.pubKey = ''
    this.lastLocation = ''
    this.lastSetCookies = []
  }

  /**
   * 第 ① 步：拿公钥与会话 cookie。
   * 失败返回 false，调用方提示"网络异常，请重试"。
   */
  async prepare(): Promise<boolean> {
    this.pubKey = ''
    this.lastLocation = ''
    this.lastSetCookies = []
    const resp: BjzRawResponse = await this.request(BJZ_LOGIN_URL, http.RequestMethod.GET, '', '')
    // 302 时 request 会抛错，但 Location 已经收到，这里照常解析
    const fromLocation: string = this.extractQuery(this.lastLocation, 'pubKey')
    if (fromLocation !== '') {
      this.pubKey = fromLocation.replace(/ /g, '+')
      log.i('pubKey ready, len=' + String(this.pubKey.length))
      return true
    }
    log.w('prepare failed: no pubKey, status=' + String(resp.status) + ' loc=' + this.lastLocation)
    return false
  }

  /**
   * 第 ② 步：取图形验证码。
   * 图片与验证码绑同一个会话 cookie，所以必须在 prepare 之后调用。
   */
  async fetchCaptcha(): Promise<BjzCaptchaResult> {
    const url: string = `${BJZ_AUTH_BASE}/renzheng/common/generateCaptcha?${Date.now()}`
    const resp: BjzRawResponse = await this.request(url, http.RequestMethod.GET, '', '', true)
    if (resp.buffer.length === 0) {
      return { ok: false, imageUri: '', message: '验证码获取失败，请重试' }
    }
    const uri: string = 'data:image/jpeg;base64,' + bytesToBase64(resp.buffer)
    return { ok: true, imageUri: uri, message: '' }
  }

  /**
   * 第 ③④ 步：提交账号密码，换 SSO token。
   *
   * @param mobile 手机号
   * @param password 明文密码（只在本次调用内使用）
   * @param captcha 4 位图形验证码
   */
  async login(mobile: string, password: string, captcha: string): Promise<BjzLoginResult> {
    if (this.pubKey === '') {
      const prepared: boolean = await this.prepare()
      if (!prepared) {
        return { ok: false, token: '', failure: BjzLoginFailure.NETWORK, message: '连接认证服务失败，请重试' }
      }
    }
    let encryptData: string = ''
    try {
      // md5 + 分段 RSA 都在 buildEncryptData 里完成，明文顺序与官方一致
      encryptData = await buildEncryptData(mobile, password, this.pubKey)
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('encrypt failed: ' + String(e.code) + ' ' + String(e.message))
      return { ok: false, token: '', failure: BjzLoginFailure.UNKNOWN, message: '登录加密失败，请重试' }
    }

    const body: string = `encryptData=${encodeURIComponent(encryptData)}&captcha=${encodeURIComponent(captcha)}`
    const resp: BjzRawResponse = await this.request(BJZ_AUTH_BASE + BJZ_PATH_LOGIN_BY_PWD,
      http.RequestMethod.POST, body, '', false, this.formHeaders())
    return await this.handleLoginResponse(resp)
  }

  /**
   * 发送登录短信验证码。
   *
   * 【为什么还要图形验证码】官方在发短信前先校验图形验证码，用来挡机器刷短信；
   * 少了这一步服务端直接拒绝，还可能触发风控。
   */
  async sendSmsCode(mobile: string, captcha: string): Promise<BjzSmsResult> {
    if (this.pubKey === '') {
      const prepared: boolean = await this.prepare()
      if (!prepared) {
        return { ok: false, message: '连接认证服务失败，请重试' }
      }
    }
    const body: string = `mobile=${encodeURIComponent(mobile)}&captcha=${encodeURIComponent(captcha)}`
      + '&type=login&smsType=login_type'
    const resp: BjzRawResponse = await this.request(BJZ_AUTH_BASE + BJZ_PATH_SEND_SMS,
      http.RequestMethod.POST, body, '', false, this.formHeaders())
    if (resp.text === '') {
      return { ok: false, message: '短信发送失败，请重试' }
    }
    let parsed: LoginBody | undefined = undefined
    try {
      parsed = JSON.parse(resp.text) as LoginBody
    } catch (e) {
      return { ok: false, message: '短信发送失败，请重试' }
    }
    const meta: LoginMeta | undefined = parsed.meta
    const metaCode: string = meta === undefined || meta.code === undefined ? '' : meta.code
    const metaMsg: string = meta === undefined || meta.message === undefined ? '' : meta.message
    if (metaCode === '0') {
      return { ok: true, message: '' }
    }
    if (metaCode === '5020' || metaMsg.indexOf('失效') >= 0
      || metaMsg.indexOf('过期') >= 0 || metaMsg.indexOf('退出重新进入') >= 0) {
      this.resetSession()
    }
    return { ok: false, message: metaMsg !== '' ? metaMsg : '短信发送失败，请重试' }
  }

  /**
   * 短信验证码登录。
   * 明文只有 {mobile, smsCode}，提交时不再带图形验证码。
   */
  async loginBySms(mobile: string, smsCode: string): Promise<BjzLoginResult> {
    if (this.pubKey === '') {
      const prepared: boolean = await this.prepare()
      if (!prepared) {
        return { ok: false, token: '', failure: BjzLoginFailure.NETWORK, message: '连接认证服务失败，请重试' }
      }
    }
    let encryptData: string = ''
    try {
      encryptData = await buildSmsEncryptData(mobile, smsCode, this.pubKey)
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('sms encrypt failed: ' + String(e.code) + ' ' + String(e.message))
      return { ok: false, token: '', failure: BjzLoginFailure.UNKNOWN, message: '登录加密失败，请重试' }
    }
    const body: string = `encryptData=${encodeURIComponent(encryptData)}`
    const resp: BjzRawResponse = await this.request(BJZ_AUTH_BASE + BJZ_PATH_LOGIN_BY_SMS,
      http.RequestMethod.POST, body, '', false, this.formHeaders())
    return await this.handleLoginResponse(resp)
  }

  /** 登录类接口的公共表单头 */
  private formHeaders(): Record<string, string> {
    return {
      'Content-Type': 'application/x-www-form-urlencoded;charset=UTF-8',
      'X-Requested-With': 'XMLHttpRequest',
      'Origin': 'https://portal.bjt.beijing.gov.cn',
      'Referer': 'https://portal.bjt.beijing.gov.cn/'
    }
  }

  /** 统一的登录响应处理：解析 meta → 取 code → 换 token */
  private async handleLoginResponse(resp: BjzRawResponse): Promise<BjzLoginResult> {
    if (resp.text === '') {
      return { ok: false, token: '', failure: BjzLoginFailure.NETWORK, message: '登录无响应，请重试' }
    }
    let parsed: LoginBody | undefined = undefined
    try {
      parsed = JSON.parse(resp.text) as LoginBody
    } catch (e) {
      return { ok: false, token: '', failure: BjzLoginFailure.UNKNOWN, message: '登录返回异常，请重试' }
    }
    const meta: LoginMeta | undefined = parsed.meta
    const metaCode: string = meta === undefined || meta.code === undefined ? '' : meta.code
    const metaMsg: string = meta === undefined || meta.message === undefined ? '' : meta.message
    if (metaCode !== '0') {
      log.w('login rejected: metaCode=' + metaCode + ' message=' + metaMsg)
      if (metaCode === '5020' || metaMsg.indexOf('失效') >= 0
        || metaMsg.indexOf('过期') >= 0 || metaMsg.indexOf('退出重新进入') >= 0) {
        this.resetSession()
        return {
          ok: false,
          token: '',
          failure: BjzLoginFailure.SESSION,
          message: metaMsg !== '' ? metaMsg : '登录会话已失效，请重试'
        }
      }
      return {
        ok: false,
        token: '',
        failure: this.classifyFailure(metaMsg),
        message: metaMsg !== '' ? metaMsg : '登录失败，请重试'
      }
    }
    const redirectUrl: string = parsed.data === undefined || parsed.data.redirectUrl === undefined
      ? '' : parsed.data.redirectUrl
    const code: string = this.extractQuery(redirectUrl, 'code')
    if (code === '') {
      return { ok: false, token: '', failure: BjzLoginFailure.UNKNOWN, message: '登录未完成，请重试' }
    }
    return await this.exchangeToken(code)
  }

  /**
   * 第 ④ 步：code 换 token。
   * 落地页可能落在认证域/中转域/交管域任一个，所以不限定域名，
   * 只按"键名含 token + 长度 ≥20"过滤。
   */
  private async exchangeToken(code: string): Promise<BjzLoginResult> {
    let target: string = `${BJZ_SSP_BASE}/sso/callback/userauth?code=${encodeURIComponent(code)}`
      + `&state=${BJZ_SSO_STATE}`
    for (let hop = 0; hop < 3; hop++) {
      this.lastLocation = ''
      await this.request(target, http.RequestMethod.GET, '', '')
      const token: string = this.extractToken(this.lastLocation)
      if (token !== '') {
        return { ok: true, token: token, failure: BjzLoginFailure.NONE, message: '' }
      }
      if (this.lastLocation === '') {
        break
      }
      // 还没落到带 token 的页面：跟着 Location 再走一跳
      target = this.lastLocation
    }
    return { ok: false, token: '', failure: BjzLoginFailure.UNKNOWN, message: '登录成功但未取到凭证，请重试' }
  }

  private classifyFailure(message: string): BjzLoginFailure {
    if (message.indexOf('验证码') >= 0 || message.indexOf('图片') >= 0) {
      return BjzLoginFailure.CAPTCHA
    }
    if (message.indexOf('密码') >= 0 || message.indexOf('账号') >= 0 || message.indexOf('用户') >= 0) {
      return BjzLoginFailure.CREDENTIALS
    }
    if (message.indexOf('频繁') >= 0 || message.indexOf('锁定') >= 0) {
      return BjzLoginFailure.LOCKED
    }
    return BjzLoginFailure.UNKNOWN
  }

  // ============================================================
  // 底层请求
  // ============================================================

  /**
   * 发一次请求。
   *
   * @param expectBuffer 是否要二进制响应（验证码图片）
   * @param extraHeaders 额外请求头（登录提交需要 Origin/Referer）
   */
  private async request(url: string, method: http.RequestMethod, body: string,
    cookieOverride: string = '', expectBuffer: boolean = false,
    extraHeaders: Record<string, string> | undefined = undefined): Promise<BjzRawResponse> {
    const request: http.HttpRequest = http.createHttp()
    this.lastLocation = ''
    this.lastSetCookies = []
    // 先挂监听：302 会抛错，但头在这之前就到了
    request.on('headersReceive', (header: Object): void => {
      this.absorbHeader(header)
    })

    const headers: Record<string, string> = {
      'Accept': 'application/json, text/plain, */*',
      'Accept-Language': 'zh-CN,zh;q=0.9',
      'User-Agent': 'Mozilla/5.0 (Phone; OpenHarmony) AppleWebKit/537.36'
    }
    if (extraHeaders !== undefined) {
      const keys: Array<string> = Object.keys(extraHeaders)
      for (let i = 0; i < keys.length; i++) {
        headers[keys[i]] = extraHeaders[keys[i]]
      }
    }
    const cookie: string = cookieOverride !== '' ? cookieOverride : this.cookieHeader()
    if (cookie !== '') {
      headers['Cookie'] = cookie
    }

    const options: http.HttpRequestOptions = {
      method: method,
      header: headers,
      expectDataType: expectBuffer ? http.HttpDataType.ARRAY_BUFFER : http.HttpDataType.STRING,
      connectTimeout: BJZ_CONNECT_TIMEOUT_MS,
      readTimeout: BJZ_READ_TIMEOUT_MS,
      usingCache: false,
      // 不跟随：302 的头要自己读（跟随了就拿不到 Location）
      maxRedirects: 0
    }
    if (body !== '') {
      options.extraData = body
    }

    try {
      const resp: http.HttpResponse = await request.request(url, options)
      const text: string = typeof resp.result === 'string' ? resp.result : ''
      let buffer: Uint8Array = new Uint8Array(0)
      if (expectBuffer && resp.result instanceof ArrayBuffer) {
        buffer = new Uint8Array(resp.result as ArrayBuffer)
      }
      this.absorbCookies()
      return { status: resp.responseCode, text: text, buffer: buffer, error: '' }
    } catch (err) {
      const e: BusinessError = err as BusinessError
      // 2300047 = 遇到重定向但未允许跟随，属于预期内，头已经收到
      this.absorbCookies()
      if (e.code === 2300047) {
        return { status: 302, text: '', buffer: new Uint8Array(0), error: '' }
      }
      log.w('request failed: ' + String(e.code) + ' ' + String(e.message))
      return { status: 0, text: '', buffer: new Uint8Array(0), error: '网络异常（' + String(e.code) + '）' }
    } finally {
      request.off('headersReceive')
      request.destroy()
    }
  }

  /** 从响应头里收 Location 与 Set-Cookie */
  private absorbHeader(header: Object): void {
    const dict: Record<string, Object> = header as Record<string, Object>
    const keys: Array<string> = Object.keys(dict)
    for (let i = 0; i < keys.length; i++) {
      const key: string = keys[i].toLowerCase()
      const value: Object = dict[keys[i]]
      if (key === 'location' && typeof value === 'string') {
        this.lastLocation = value
      } else if (key === 'set-cookie') {
        if (typeof value === 'string') {
          this.lastSetCookies.push(value)
        } else if (Array.isArray(value)) {
          const list: Array<Object> = value as Array<Object>
          for (let j = 0; j < list.length; j++) {
            const item: Object = list[j]
            if (typeof item === 'string') {
              this.lastSetCookies.push(item)
            }
          }
        }
      }
    }
  }

  /** 把收到的 Set-Cookie 写进本地 jar */
  private absorbCookies(): void {
    for (let i = 0; i < this.lastSetCookies.length; i++) {
      const raw: string = this.lastSetCookies[i]
      const semi: number = raw.indexOf(';')
      const pair: string = semi > 0 ? raw.substring(0, semi) : raw
      const eq: number = pair.indexOf('=')
      if (eq <= 0) {
        continue
      }
      const name: string = pair.substring(0, eq).trim()
      const value: string = pair.substring(eq + 1).trim()
      if (name === '') {
        continue
      }
      if (value === '') {
        this.cookies.delete(name)
      } else {
        this.cookies.set(name, value)
      }
    }
  }

  /** 拼 Cookie 头 */
  private cookieHeader(): string {
    let out: string = ''
    this.cookies.forEach((value: string, name: string): void => {
      out += (out === '' ? '' : '; ') + name + '=' + value
    })
    return out
  }

  /** 从 URL 里取某个参数（支持 ? 与 # 两段） */
  private extractQuery(url: string, key: string): string {
    if (url === '') {
      return ''
    }
    const hashIndex: number = url.indexOf('#')
    const queryIndex: number = url.indexOf('?')
    let segment: string = ''
    if (queryIndex >= 0) {
      const end: number = hashIndex > queryIndex ? hashIndex : url.length
      segment = url.substring(queryIndex + 1, end)
    } else if (hashIndex >= 0) {
      segment = url.substring(hashIndex + 1)
    }
    if (segment === '') {
      return ''
    }
    const pairs: Array<string> = segment.split('&')
    for (let i = 0; i < pairs.length; i++) {
      const pair: string = pairs[i]
      const eq: number = pair.indexOf('=')
      if (eq <= 0) {
        continue
      }
      if (pair.substring(0, eq) !== key) {
        continue
      }
      let value: string = pair.substring(eq + 1)
      try {
        value = decodeURIComponent(value)
      } catch (e) {
        // 解码失败用原值
      }
      return value
    }
    return ''
  }

  /** 从 URL 里取 token（键名含 token、长度 ≥20） */
  private extractToken(url: string): string {
    if (url === '') {
      return ''
    }
    const hashIndex: number = url.indexOf('#')
    const queryIndex: number = url.indexOf('?')
    const segments: Array<string> = []
    if (queryIndex >= 0) {
      const end: number = hashIndex > queryIndex ? hashIndex : url.length
      segments.push(url.substring(queryIndex + 1, end))
    }
    if (hashIndex >= 0) {
      segments.push(url.substring(hashIndex + 1))
    }
    for (let s = 0; s < segments.length; s++) {
      const pairs: Array<string> = segments[s].split('&')
      for (let i = 0; i < pairs.length; i++) {
        const pair: string = pairs[i]
        const eq: number = pair.indexOf('=')
        if (eq <= 0) {
          continue
        }
        if (pair.substring(0, eq).toLowerCase().indexOf('token') < 0) {
          continue
        }
        let value: string = pair.substring(eq + 1)
        try {
          value = decodeURIComponent(value)
        } catch (e) {
          // 用原值
        }
        if (value.length >= 20) {
          return value
        }
      }
    }
    return ''
  }
}

/** 全局单例：cookie 与公钥要在验证码刷新之间保持 */
export const bjzLoginService: BjzLoginService = new BjzLoginService()
