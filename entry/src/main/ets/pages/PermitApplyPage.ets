import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit'
import { BjzSessionState, bjzSessionService } from '../services/BjzSessionService'
import { bjzPermitService, BjzOuterApplicationInfo, validTrip } from '../services/BjzPermitService'
import { applicationBlock, bjzRenewService, BjzRenewOutcome, BjzRenewResult, crossVehicleBlock } from '../services/BjzRenewService'
import { bjzLoginService, BjzLoginFailure, BjzLoginResult } from '../services/BjzLoginService'
import { BjzTripSuggestion, suggestedRoad, suggestOuterTrip } from '../models/BjzTripSuggestions'
import {
  BjzDriver,
  BjzPermitRecord,
  BjzPermitType,
  BjzStateResult,
  BjzVehicle,
  daysUntilExpire,
  isActivePermit,
  isExpiredPermit,
  isRejectedPermit,
  parseBjzTime, todayStart, formatBjzDate
} from '../models/BjzModels'
import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  HDS_GLASS_TITLE_BAR_STYLE,
  SIZE_BOTTOM_GESTURE_SAFE_AREA,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_HDS_MINI_TITLE_BAR,
  SPACE_CARD_PADDING,
  SPACE_PAGE_PADDING,
  SPACE_SECTION,
  TEXT_BODY,
  TEXT_CARD_TITLE,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

/** 卡片统一宽度：撑满减左右留白（width 100% 再加左右 margin 会溢出屏幕） */
const CARD_WIDTH: string = 'calc(100% - 32vp)'

interface ReasonOption {
  code: string
  label: string
}

/** 官方进京目的代码（jjmd）：按官方 App 选项顺序 01-06 */
const REASON_OPTIONS: ReasonOption[] = [
  { code: '01', label: '自驾旅游' },
  { code: '02', label: '看病就医' },
  { code: '03', label: '探亲访友' },
  { code: '04', label: '学习培训' },
  { code: '05', label: '公务差旅' },
  { code: '06', label: '其它' }
]

interface RoadOption {
  name: string
  code: string
}

interface DistrictOption {
  name: string
  /** 高德坐标（GCJ02）：区中心点，选地区时自动填入坐标（表单不展示） */
  longitude: number
  latitude: number
  /** 百度坐标（BD09） */
  mapLongitude: number
  mapLatitude: number
}

/** 北京 16 区（区中心坐标）：官方抓包口径 jjdq 可直接传区名 */
const BEIJING_DISTRICTS: DistrictOption[] = [
  { name: '东城区', longitude: 116.4165, latitude: 39.9283, mapLongitude: 116.422903, mapLatitude: 39.93452 },
  { name: '西城区', longitude: 116.366, latitude: 39.912, mapLongitude: 116.372514, mapLatitude: 39.917924 },
  { name: '朝阳区', longitude: 116.4865, latitude: 39.9215, mapLongitude: 116.493005, mapLatitude: 39.92743 },
  { name: '海淀区', longitude: 116.298, latitude: 39.9593, mapLongitude: 116.304429, mapLatitude: 39.965505 },
  { name: '丰台区', longitude: 116.2865, latitude: 39.8585, mapLongitude: 116.292903, mapLatitude: 39.864834 },
  { name: '石景山区', longitude: 116.2228, latitude: 39.9062, mapLongitude: 116.229412, mapLatitude: 39.911853 },
  { name: '门头沟区', longitude: 116.1018, latitude: 39.9395, mapLongitude: 116.108403, mapLatitude: 39.945148 },
  { name: '房山区', longitude: 116.143, latitude: 39.749, mapLongitude: 116.149444, mapLatitude: 39.755226 },
  { name: '通州区', longitude: 116.6564, latitude: 39.91, mapLongitude: 116.662812, mapLatitude: 39.916225 },
  { name: '顺义区', longitude: 116.6546, latitude: 40.13, mapLongitude: 116.661023, mapLatitude: 40.136256 },
  { name: '昌平区', longitude: 116.231, latitude: 40.2207, mapLongitude: 116.237618, mapLatitude: 40.226413 },
  { name: '大兴区', longitude: 116.3413, latitude: 39.7268, mapLongitude: 116.347926, mapLatitude: 39.732454 },
  { name: '怀柔区', longitude: 116.6317, latitude: 40.316, mapLongitude: 116.638086, mapLatitude: 40.322316 },
  { name: '平谷区', longitude: 117.1213, latitude: 40.1406, mapLongitude: 117.127679, mapLatitude: 40.14695 },
  { name: '密云区', longitude: 116.8432, latitude: 40.3765, mapLongitude: 116.849746, mapLatitude: 40.382379 },
  { name: '延庆区', longitude: 115.9748, latitude: 40.4567, mapLongitude: 115.981431, mapLatitude: 40.46237 }
]

/** 常见进京道路；道路代码由载荷构造逻辑按需补充，不作为人工必填项 */
const ROAD_OPTIONS: RoadOption[] = [
  { name: '京藏高速', code: '00401' },
  { name: '京承高速', code: '' },
  { name: '京平高速', code: '' },
  { name: '大广高速', code: '' },
  { name: '京港澳高速', code: '' },
  { name: '京哈高速', code: '' },
  { name: '京沪高速', code: '' },
  { name: '京开高速', code: '' },
  { name: '京新高速', code: '' },
  { name: '其他道路', code: '00606' }
]

@Entry
@Component
struct PermitApplyPage {
  /** 会话状态（none / active / expired） */
  @StorageProp('bjzSessionState') sessionState: string = BjzSessionState.NONE

  /** 登录方式：password = 账号密码，sms = 短信验证码 */
  @State private loginMode: string = 'password'
  /** 短信验证码 */
  @State private smsCode: string = ''
  /** 短信重发倒计时（秒），0 表示可发送 */
  @State private smsCountdown: number = 0
  /** 正在发送短信 */
  @State private smsSending: boolean = false
  /** 正在拉取证件 */
  @State private loading: boolean = false
  /** 正在执行续办 */
  @State private renewing: boolean = false
  /** 车辆列表 */
  @State private vehicles: Array<BjzVehicle> = []
  /** 证件列表 */
  @State private permits: Array<BjzPermitRecord> = []
  /** 页面提示（一句话） */
  @State private tip: string = ''
  /** 自动续办开关 */
  @State private autoRenew: boolean = false
  @StorageProp('bjzServicesReady') @Watch('initializePage') ready: boolean = false
  @StorageProp('bjzInitFailed') initFailed: boolean = false
  @StorageProp('bjzCheckTime') @Watch('refreshAfterCheck') checkTime: number = 0
  @State private consent: boolean = false
  @State private editing: boolean = false
  @State private first: boolean = false
  @State private draft: string[] = []
  @State private suggestion: BjzTripSuggestion | undefined = undefined
  @State private entryDate: string = ''
  /** 首次申请向导：1 选择证件 / 2 人员信息 / 3 进京信息 */
  @State private applyType: BjzPermitType = BjzPermitType.OUTER
  @State private applyStep: number = 1
  @State private driverInfo: BjzDriver | undefined = undefined
  @State private driverLoading: boolean = false
  /** 港澳台及外籍人士：未勾选即否 */
  @State private foreignPerson: string = 'no'
  /** 可选进京日期（第 2~4 日，官方 checkHandle 返回后过滤） */
  @State private dateOptions: string[] = []
  @State private datesLoading: boolean = false
  /** 车辆是否在京（是 → 在京详细地址；否 → 选择进京道路） */
  @State private inBeijing: boolean = false
  @State private stayAddress: string = ''
  @State private destOpen: boolean = false
  @State private roadOpen: boolean = false
  private selected: BjzVehicle | undefined = undefined
  private fields: string[] = ['目的地区县', '进京地区代码', '详细目的地', '高德经度', '高德纬度', '百度经度', '百度纬度',
    '进京目的', '目的代码', '进京道路', '道路代码']
  /** 短信倒计时句柄 */
  private smsTimer: number = -1

  /** 登录表单：手机号 / 密码 / 图形验证码。密码只在提交时用一次，不落盘。 */
  @State private loginMobile: string = ''
  @State private loginPassword: string = ''
  @State private loginCaptcha: string = ''
  @State private captchaUri: string = ''
  @State private captchaLoading: boolean = false
  @State private loginError: string = ''

  aboutToAppear(): void {
    this.initializePage()
  }

  private initializePage(): void {
    if (!this.ready) {
      return
    }
    this.consent = bjzRenewService.isServiceConsentGranted()
    this.autoRenew = bjzRenewService.isAutoRenewEnabled()
    this.refreshAfterCheck()
    if (!this.consent || this.sessionState !== BjzSessionState.ACTIVE) {
      this.ensureCaptcha()
    }
  }

  private refreshAfterCheck(): void {
    if (this.consent && bjzSessionService.hasSession() && !this.loading && !this.renewing && !this.editing) {
      this.loadData()
    }
  }

  private async loadData(): Promise<void> {
    if (!bjzRenewService.isServiceConsentGranted() || !bjzSessionService.hasSession()) {
      return
    }
    this.loading = true
    try {
      const state: BjzStateResult = await bjzPermitService.fetchState()
      if (!this.consent || !bjzSessionService.hasSession()) {
        return
      }
      this.vehicles = state.ok ? state.vehicles : []
      this.permits = state.ok ? state.permits : []
      if (!state.ok) {
        this.tip = state.reason
      }
    } catch (e) {
      this.vehicles = []
      this.permits = []
      this.tip = '证件查询异常，请刷新'
    } finally {
      this.loading = false
    }
  }

  /** 首次进入未授权态时取一张验证码；已有图就不重复请求 */
  private ensureCaptcha(): void {
    if (this.captchaUri === '' && !this.captchaLoading && !this.renewing) {
      this.refreshCaptcha()
    }
  }

  /** 短信重发倒计时 */
  private startCountdown(): void {
    this.stopCountdown()
    this.smsCountdown = 60
    this.smsTimer = setInterval((): void => {
      this.smsCountdown = this.smsCountdown - 1
      if (this.smsCountdown <= 0) {
        this.stopCountdown()
      }
    }, 1000)
  }

  private stopCountdown(): void {
    if (this.smsTimer !== -1) {
      clearInterval(this.smsTimer)
      this.smsTimer = -1
    }
    this.smsCountdown = 0
  }

  /** 发送登录短信（发短信前必须过图形验证码，官方用它挡机器刷短信） */
  private async doSendSms(): Promise<void> {
    if (this.smsSending || this.smsCountdown > 0 || this.renewing) {
      return
    }
    const mobile: string = this.loginMobile.trim()
    if (!/^1\d{10}$/.test(mobile)) {
      this.loginError = '请输入 11 位手机号'
      return
    }
    if (this.loginCaptcha.length !== 4) {
      this.loginError = '请先输入 4 位图形验证码'
      return
    }
    this.loginError = ''
    this.smsSending = true
    const result = await bjzLoginService.sendSmsCode(mobile, this.loginCaptcha)
    this.smsSending = false
    if (!result.ok) {
      this.loginError = result.message
      // 图形验证码用一次即失效，失败后换一张
      this.refreshCaptcha()
      return
    }
    this.startCountdown()
  }

  aboutToDisappear(): void {
    this.stopCountdown()
    this.loginPassword = ''
    this.smsCode = ''
  }

  /**
   * 取（或刷新）图形验证码。
   *
   * 验证码与公钥绑在同一个会话 cookie 上，所以第一次要先 prepare 拿公钥和会话，
   * 之后刷新只重新取图，不重开会话（重开会话会让用户已输入的内容对不上）。
   */
  private async refreshCaptcha(): Promise<void> {
    if (this.captchaLoading) {
      return
    }
    this.captchaLoading = true
    this.captchaUri = ''
    this.loginCaptcha = ''
    try {
      if (!bjzLoginService.isPrepared()) {
        const prepared: boolean = await bjzLoginService.prepare()
        if (!prepared) {
          this.loginError = '连接认证服务失败，请检查网络后重试'
          return
        }
      }
      const result = await bjzLoginService.fetchCaptcha()
      if (!result.ok) {
        this.loginError = result.message
        return
      }
      this.captchaUri = result.imageUri
    } finally {
      this.captchaLoading = false
    }
  }

  /** 提交登录：校验格式 → 官方加密登录 → 拿到 SSO token 后走既有授权流程 */
  private async doLogin(): Promise<void> {
    if (this.renewing || this.captchaLoading) {
      return
    }
    const mobile: string = this.loginMobile.trim()
    if (!/^1\d{10}$/.test(mobile)) {
      this.loginError = '请输入 11 位手机号'
      return
    }
    const byPassword: boolean = this.loginMode === 'password'
    if (byPassword) {
      if (this.loginPassword.length < 8) {
        this.loginError = '请输入北京通账号密码'
        return
      }
      if (this.loginCaptcha.length !== 4) {
        this.loginError = '请输入 4 位图形验证码'
        return
      }
    } else if (this.smsCode.length < 4) {
      this.loginError = '请输入短信验证码'
      return
    }
    this.loginError = ''
    this.renewing = true
    let result: BjzLoginResult = { ok: false, token: '', failure: BjzLoginFailure.UNKNOWN, message: '' }
    if (byPassword) {
      result = await bjzLoginService.login(mobile, this.loginPassword, this.loginCaptcha)
    } else {
      result = await bjzLoginService.loginBySms(mobile, this.smsCode)
    }
    if (!result.ok) {
      this.renewing = false
      this.loginError = result.message
      // 验证码用一次即失效；密码错误也会连带刷新，避免用户反复撞同一张图
      if (result.failure === BjzLoginFailure.CAPTCHA
        || result.failure === BjzLoginFailure.CREDENTIALS
        || result.failure === BjzLoginFailure.SESSION) {
        this.refreshCaptcha()
      }
      return
    }
    // 密码、图形码、短信码用完即清，不等页面销毁
    this.loginPassword = ''
    this.loginCaptcha = ''
    this.smsCode = ''
    this.stopCountdown()
    await this.completeAuthorization(result.token)
  }

  /** 收到官方登录结果后才切换账号。打开、取消或关闭窗口均不写入授权。 */
  private async completeAuthorization(token: string): Promise<void> {
    this.renewing = true
    this.consent = false
    this.autoRenew = false
    this.cancelEditing()
    this.vehicles = []
    this.permits = []
    try {
      const cleared = await bjzSessionService.clear()
      const saved = await bjzRenewService.resetAuthorization(cleared)
      if (!cleared || !saved) {
        this.tip = '授权设置保存失败，请重试'
        return
      }
      bjzSessionService.setSsoToken(token)
      this.consent = true
      await this.loadData()
    } finally {
      this.renewing = false
    }
  }

  private async logout(): Promise<void> {
    this.consent = false
    this.autoRenew = false
    this.renewing = true
    this.vehicles = []
    this.permits = []
    this.cancelEditing()
    const cleared = await Promise.all([bjzSessionService.clear(), bjzRenewService.resetAuthorization(false)])
    this.tip = cleared[0] && cleared[1] ? '' : '清除本机设置失败，请重试'
    this.renewing = false
  }

  private async toggleRenew(enabled: boolean): Promise<void> {
    this.renewing = true
    const saved = await bjzRenewService.setAutoRenew(enabled)
    this.autoRenew = bjzRenewService.isAutoRenewEnabled()
    this.renewing = false
    this.tip = saved ? '' : '设置保存失败，请重试'
    if (saved && enabled) {
      this.runRenew()
    }
  }

  private async runRenew(): Promise<void> {
    if (this.renewing) {
      return
    }
    this.renewing = true
    this.tip = '正在检查证件状态…'
    const res = await bjzRenewService.autoRenewIfDue(true)
    this.showResult(res)
    await this.loadData()
    this.renewing = false
  }

  private showResult(res: BjzRenewResult): void {
    this.tip = (res.plate ? res.plate + ' · ' : '') + res.reason
  }

  private cancelEditing(): void {
    this.editing = false
    this.selected = undefined
    this.draft = []
    this.suggestion = undefined
    this.entryDate = ''
    this.applyStep = 1
    this.applyType = BjzPermitType.OUTER
    this.inBeijing = false
    this.stayAddress = ''
    this.destOpen = false
    this.roadOpen = false
    this.driverInfo = undefined
    this.driverLoading = false
    this.foreignPerson = 'no'
    this.dateOptions = []
    this.datesLoading = false
    this.tip = ''
  }

  private editTrip(car: BjzVehicle, first: boolean, type: BjzPermitType = BjzPermitType.OUTER): void {
    this.tip = ''
    this.selected = car
    this.first = first
    this.applyType = type
    this.applyStep = 1
    this.entryDate = ''
    this.driverInfo = undefined
    this.driverLoading = false
    this.foreignPerson = 'no'
    this.dateOptions = []
    this.datesLoading = false
    this.suggestion = first && type === BjzPermitType.OUTER ? suggestOuterTrip() : undefined
    const info = bjzRenewService.tripFor(car)
    this.draft = info ? [info.district, info.districtCode, info.address, String(info.longitude), String(info.latitude),
      String(info.mapLongitude), String(info.mapLatitude), info.reasonLabel, info.reasonCode, info.roadName, info.roadCode]
      : this.fields.map((): string => '')
    this.inBeijing = info !== undefined && info.inBeijing === true
    this.stayAddress = info !== undefined && info.stayAddress !== undefined ? info.stayAddress : ''
    this.destOpen = false
    this.roadOpen = false
    this.editing = true
    if (first) {
      this.loadApplyMeta(car, type)
    }
  }

  /** 首次申请向导：拉取当前驾驶人资料 + 官方可选进京日期（第 2~4 日） */
  private async loadApplyMeta(car: BjzVehicle, type: BjzPermitType): Promise<void> {
    this.driverLoading = true
    this.datesLoading = true
    try {
      const driver: BjzDriver | undefined = await bjzPermitService.fetchDriver()
      if (this.selected !== car || !this.editing) {
        return
      }
      this.driverInfo = driver
      this.driverLoading = false
      const dates: string[] = await bjzPermitService.checkHandle(car.vId, car.hphm, type)
      if (this.selected !== car || !this.editing) {
        return
      }
      const today: number = todayStart()
      const options: string[] = []
      const hasActivePermit: boolean = this.permits.some((permit: BjzPermitRecord): boolean =>
        permit.hphm === car.hphm && isActivePermit(permit))
      if (!hasActivePermit) {
        options.push(formatBjzDate(today))
      }
      for (const d of dates) {
        const time: number = parseBjzTime(d)
        if (time >= today && options.length < 4 && formatBjzDate(time) === d
          && options.indexOf(d) < 0
          && (!hasActivePermit || d !== formatBjzDate(today))) {
          options.push(d)
        }
      }
      this.dateOptions = options
      this.entryDate = options.length > 0 ? options[0] : ''
      this.datesLoading = false
    } catch (err) {
      this.driverLoading = false
      this.datesLoading = false
    }
  }

  private selectDistrict(d: DistrictOption): void {
    this.editField(0, d.name)
    // jjdq 官方抓包口径可直接传区名
    this.draft[1] = d.name
    // 坐标不再让用户手填：按所选地区中心点自动带入（高德 + 百度两套）
    this.draft[3] = String(d.longitude)
    this.draft[4] = String(d.latitude)
    this.draft[5] = String(d.mapLongitude)
    this.draft[6] = String(d.mapLatitude)
  }

  private selectRoad(r: RoadOption): void {
    this.draft[9] = r.name
    this.draft[10] = r.code
  }

  private destSummary(): string {
    const d: string = this.draft.length > 0 ? this.draft[0] : ''
    const a: string = this.draft.length > 2 ? this.draft[2] : ''
    if (d === '' && a === '') {
      return '请选择地区并填写详细地址'
    }
    return (d + ' ' + a).trim()
  }

  private roadSummary(): string {
    if (this.inBeijing) {
      return this.stayAddress !== '' ? '在京：' + this.stayAddress : '在京（请填写详细地址）'
    }
    return this.draft.length > 9 && this.draft[9] !== '' ? this.draft[9] : '请选择进京道路'
  }

  /** 日期（MM 月 DD 日）+ 星期 */
  private dateLabel(date: string): string {
    const time: number = parseBjzTime(date)
    if (time < 0) {
      return date
    }
    const weekdays: string[] = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六']
    const weekday: number = new Date(time + 8 * 3600000).getUTCDay()
    const md: string[] = date.split('-')
    return md.length === 3
      ? md[1] + '月' + md[2] + '日 ' + weekdays[weekday]
      : date + ' ' + weekdays[weekday]
  }

  private chooseSuggestion(): void {
    const trip = this.suggestion
    if (!this.first || !trip || this.renewing) {
      return
    }
    // 参考地按填报表单格式一次填满：区县/地址/高德+百度坐标/进京目的(自驾旅游 01)/道路名；
    // 地区代码与道路代码官方字典未公开，留空由用户核对填写。
    this.draft = [trip.district, trip.districtCode, trip.address,
      String(trip.longitude), String(trip.latitude), String(trip.mapLongitude), String(trip.mapLatitude),
      trip.reasonLabel, trip.reasonCode, trip.roadName, trip.roadCode]
    this.suggestion = undefined
    this.tip = ''
  }

  private editField(index: number, value: string): void {
    if (this.draft[index] === value) {
      return
    }
    this.draft[index] = value
    if (index === 0 || index === 2) {
      if (index === 0) {
        this.draft[1] = ''
      }
      for (let i = 3; i <= 6; i++) {
        this.draft[i] = ''
      }
      this.draft[9] = suggestedRoad(this.draft[0], this.draft[2])
      this.draft[10] = ''
    } else if (index === 7 || index === 9) {
      this.draft[index + 1] = ''
    }
  }

  private confirmTrip(): void {
    const car = this.selected
    if (!car || this.renewing) {
      return
    }
    // 续办固定行程不带日期（提交时按到期日选次日）；首次申请的日期由向导日期选项给出
    const v = this.draft.map((x: string): string => x.trim())
    const info: BjzOuterApplicationInfo = {
      district: v[0], districtCode: v[1] !== '' ? v[1] : v[0], address: v[2],
      longitude: Number(v[3]), latitude: Number(v[4]),
      mapLongitude: Number(v[5]), mapLatitude: Number(v[6]),
      reasonLabel: v[7] !== '' ? v[7] : '自驾旅游', reasonCode: v[8] !== '' ? v[8] : '01',
      roadName: v[9], roadCode: v[10], applyDate: this.entryDate,
      foreignPerson: this.foreignPerson,
      inBeijing: this.inBeijing, stayAddress: this.stayAddress.trim()
    }
    if (!validTrip(info)) {
      this.tip = '请补全目的地（地区、详细地址）和进京道路'
      return
    }
    const first = this.first
    const actionText = first ? '确认提交' : '确认保存'
    const typeLabel: string = this.applyType === BjzPermitType.INNER ? '六环内' : '六环外'
    const roadText: string = info.inBeijing === true
      ? '车辆已在京，在京地址' + (info.stayAddress ?? '')
      : '经' + info.roadName + '进京'
    const foreignText: string = this.foreignPerson === 'yes' ? '是港澳台及外籍人士'
      : '不是港澳台及外籍人士（未选择即否）'
    const message = car.hphm + ' · ' + typeLabel + ' · ' + (first ? info.applyDate : '固定续办行程')
      + '。目的地为' + info.district + info.address + '，' + roadText + '，事由为' + info.reasonLabel
      + '。人员身份：' + foreignText + '。使用当前账号驾驶人资料，无同行人。'
      + (first ? '将立即向交管服务申请。' : '行程将保存在本机，自动续办开启时将按此行程申请。')
    this.getUIContext().showAlertDialog({
      title: first ? '确认首次申请' : '确认续办资料', message: message,
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: actionText, action: (): void => { this.finishTrip(car, info, first) } }
    })
  }

  private async finishTrip(car: BjzVehicle, info: BjzOuterApplicationInfo, first: boolean): Promise<void> {
    if (this.renewing) {
      return
    }
    this.renewing = true
    if (first) {
      const res = await bjzRenewService.submitFirstApplication(car, info, true, this.applyType)
      const ok: boolean = res.outcome === BjzRenewOutcome.SUCCESS
        || res.outcome === BjzRenewOutcome.PENDING_VERIFY
      if (ok) {
        // 【自动申请闭环】首次申请成功即保存固定续办行程并开启自动续办：
        // 到期当天打开 App（启动/回前台）由 autoRenewIfDue 自动提交次日续办，
        // 不再需要用户手动再点一次「申请」。
        await bjzRenewService.saveTrip(car, info)
        await bjzRenewService.setAutoRenew(true)
        this.autoRenew = bjzRenewService.isAutoRenewEnabled()
      }
      if (res.outcome !== BjzRenewOutcome.FAILED || bjzRenewService.pendingDate(car) || !bjzSessionService.hasSession()) {
        this.cancelEditing()
      }
      this.showResult(res)
      if (ok) {
        this.tip = this.tip + '；已保存为续办行程并开启自动续办，到期当天自动申请'
      }
    } else {
      const saved = await bjzRenewService.saveTrip(car, info)
      if (saved) {
        this.cancelEditing()
      }
      this.tip = saved ? '已保存该车续办行程' : '行程保存失败，请稍后重试'
      if (saved && this.autoRenew) {
        this.showResult(await bjzRenewService.autoRenewIfDue(true))
      }
    }
    if (!this.editing) {
      await this.loadData()
    }
    this.renewing = false
  }

  private review(car: BjzVehicle): void {
    const date = bjzRenewService.pendingDate(car)
    this.getUIContext().showAlertDialog({
      title: '核实后解除防重保护',
      message: car.hphm + ' · ' + date + '。请先在官方渠道确认未受理或已驳回。解除后，下次检查可能重新申请。',
      primaryButton: { value: '保留保护', action: (): void => {} },
      secondaryButton: { value: '已核实无有效申请', action: (): void => {
        bjzRenewService.clearAfterReview(car, date).then((ok: boolean): void => {
          this.tip = ok ? '已解除防重保护' : '暂时无法解除，请稍后重试'
          this.loadData()
        })
      } }
    })
  }

  /** 某辆车的六环外证（优先取生效中/最近一张） */
  /** 六环外摘要展示用：本车最新六环外记录（含已驳回，展示审核状态如「失败(审核不通过)」） */
  private outerLatestOf(vId: string): BjzPermitRecord | undefined {
    let latest: BjzPermitRecord | undefined = undefined
    for (let i = 0; i < this.permits.length; i++) {
      const p: BjzPermitRecord = this.permits[i]
      if (p.vId !== vId || p.permitType !== BjzPermitType.OUTER) {
        continue
      }
      if (latest === undefined) {
        latest = p
        continue
      }
      if ((isActivePermit(p) && !isActivePermit(latest)) || (isActivePermit(p) === isActivePermit(latest)
        && parseBjzTime(p.expireTime) > parseBjzTime(latest.expireTime))) {
        latest = p
      }
    }
    return latest
  }

  private outerPermitOf(vId: string): BjzPermitRecord | undefined {
    let latest: BjzPermitRecord | undefined = undefined
    for (let i = 0; i < this.permits.length; i++) {
      const p: BjzPermitRecord = this.permits[i]
      if (p.vId !== vId || p.permitType !== BjzPermitType.OUTER || isRejectedPermit(p)) {
        continue
      }
      if (latest === undefined) {
        latest = p
        continue
      }
      if ((isActivePermit(p) && !isActivePermit(latest)) || (isActivePermit(p) === isActivePermit(latest)
        && parseBjzTime(p.expireTime) > parseBjzTime(latest.expireTime))) {
        latest = p
      }
    }
    return latest
  }

  /** 证件状态一句话 */
  private permitSummary(record: BjzPermitRecord): string {
    // 驳回时把官方审核不通过原因一并展示（shsbyyms 文案优先）
    if (isRejectedPermit(record)) {
      const reason: string = record.rejectReason ?? ''
      return record.status + (reason !== '' ? '：' + reason : '')
    }
    const days: number = daysUntilExpire(record)
    if (Number.isNaN(days)) {
      return record.status || '日期待核实'
    }
    const expireText: string = record.expireTime.length >= 10
      ? record.expireTime.substring(0, 10) : record.expireTime
    if (isActivePermit(record)) {
      if (days === 0) {
        return `今天到期（${expireText}）`
      }
      if (days > 0) {
        return `生效中 · 还剩 ${days} 天`
      }
      return `生效中（${expireText} 到期）`
    }
    if (days < 0 && isExpiredPermit(record)) {
      return `已过期（${expireText}）`
    }
    return record.status !== '' ? record.status : '状态待核实'
  }

  private permitColor(record: BjzPermitRecord): Resource {
    if (isActivePermit(record)) {
      return COLOR_STATUS_SUCCESS
    }
    if (isRejectedPermit(record)) {
      return COLOR_STATUS_WARNING
    }
    const days: number = daysUntilExpire(record)
    if (days <= 1) {
      return COLOR_STATUS_WARNING
    }
    return COLOR_TEXT_SECONDARY
  }

  private pageScroller: Scroller = new Scroller()

  build() {
    HdsNavDestination() {
      Column() {
        this.Content()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(COLOR_PAGE_BACKGROUND)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .titleBar({
      style: HDS_GLASS_TITLE_BAR_STYLE,
      content: {
        title: { mainTitle: '进京证' },
        backIcon: {
          label: '返回',
          action: (): void => {
            this.getUIContext().getRouter().back()
          }
        }
      },
      avoidLayoutSafeArea: false
    })
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.pageScroller])
    .backgroundColor(COLOR_PAGE_BACKGROUND)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.BOTTOM])
  }

  /**
   * 登录表单：账号密码 / 短信验证码两种方式，直接做在页面里。
   *
   * 【为什么不做弹层】弹层把"填几个框"变成一次额外的心智跳转：
   * 用户要先理解"这是另一个页面"，填完还要等它关掉；页面内联后，
   * 登录成功与否直接反映在下方的车辆卡片上。
   *
   * 【密码安全】密码只在提交那一刻存在于内存，提交后立刻清空，
   * 不落盘、不进日志，应用保存的只有登录凭证。
   */
  @Builder
  LoginForm() {
    Column({ space: 12 }) {
      // 登录方式切换：账号密码 / 短信验证码
      Row() {
        Text('账号密码登录')
          .fontSize(TEXT_CAPTION)
          .fontColor(this.loginMode === 'password' ? COLOR_TEXT_PRIMARY : COLOR_TEXT_SECONDARY)
          .fontWeight(this.loginMode === 'password' ? FontWeight.Medium : FontWeight.Normal)
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .height(34)
          .borderRadius(15)
          .backgroundColor(this.loginMode === 'password' ? COLOR_CARD_BACKGROUND : Color.Transparent)
          .onClick((): void => {
            if (this.loginMode !== 'password') {
              this.loginMode = 'password'
              this.loginError = ''
              this.smsCode = ''
              // 换方式就换一张图：上一张可能已在另一种方式里用过，服务端已作废
              this.refreshCaptcha()
            }
          })
        Text('验证码登录')
          .fontSize(TEXT_CAPTION)
          .fontColor(this.loginMode === 'sms' ? COLOR_TEXT_PRIMARY : COLOR_TEXT_SECONDARY)
          .fontWeight(this.loginMode === 'sms' ? FontWeight.Medium : FontWeight.Normal)
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .height(34)
          .borderRadius(15)
          .backgroundColor(this.loginMode === 'sms' ? COLOR_CARD_BACKGROUND : Color.Transparent)
          .onClick((): void => {
            if (this.loginMode !== 'sms') {
              this.loginMode = 'sms'
              this.loginError = ''
              this.loginPassword = ''
              this.refreshCaptcha()
            }
          })
      }
      .width('100%')
      .padding(3)
      .borderRadius(18)
      .backgroundColor(COLOR_BUTTON_BACKGROUND)

        TextInput({ text: this.loginMobile, placeholder: '手机号' })
          .type(InputType.PhoneNumber)
          .maxLength(11)
          .height(46)
          .fontSize(TEXT_BODY)
          .onChange((value: string): void => {
            this.loginMobile = value
          })

        if (this.loginMode === 'password') {
          TextInput({ text: this.loginPassword, placeholder: '密码' })
            .type(InputType.Password)
            .maxLength(20)
            .height(46)
            .fontSize(TEXT_BODY)
            .onChange((value: string): void => {
              this.loginPassword = value
            })
        }

        Row({ space: 10 }) {
          TextInput({ text: this.loginCaptcha, placeholder: '图形验证码' })
            .maxLength(4)
            .height(46)
            .fontSize(TEXT_BODY)
            .layoutWeight(1)
            .onChange((value: string): void => {
              this.loginCaptcha = value
            })
          if (this.captchaUri !== '') {
            Image(this.captchaUri)
              .width(108)
              .height(46)
              .objectFit(ImageFit.Fill)
              .borderRadius(6)
              .onClick((): void => {
                this.refreshCaptcha()
              })
          } else {
            Text(this.captchaLoading ? '加载中…' : '点击获取')
              .width(108)
              .height(46)
              .fontSize(TEXT_CAPTION)
              .fontColor(COLOR_TEXT_SECONDARY)
              .textAlign(TextAlign.Center)
              .borderRadius(6)
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .onClick((): void => {
                this.refreshCaptcha()
              })
          }
        }
        .width('100%')

        if (this.loginMode === 'sms') {
          Row({ space: 10 }) {
            TextInput({ text: this.smsCode, placeholder: '短信验证码' })
              .type(InputType.Number)
              .maxLength(6)
              .height(46)
              .fontSize(TEXT_BODY)
              .layoutWeight(1)
              .onChange((value: string): void => {
                this.smsCode = value
              })
            Button(this.smsCountdown > 0 ? this.smsCountdown + 's' : (this.smsSending ? '发送中' : '获取验证码'))
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.smsCountdown > 0 ? COLOR_TEXT_MUTED : COLOR_ACCENT)
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .height(46)
              .width(108)
              .borderRadius(6)
              .enabled(this.smsCountdown === 0 && !this.smsSending && !this.renewing)
              .onClick((): void => {
                this.doSendSms()
              })
          }
          .width('100%')
        }

        if (this.loginError !== '') {
          Text(this.loginError)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_STATUS_WARNING)
            .width('100%')
        }

        Button(this.renewing ? '正在登录…' : '登录')
          .enabled(!this.renewing)
          .fontSize(TEXT_BODY)
          .fontColor(Color.White)
          .backgroundColor(COLOR_ACCENT)
          .height(46)
          .width('100%')
          .borderRadius(SIZE_BUTTON_RADIUS)
          .onClick((): void => {
            this.doLogin()
          })

        Text(this.loginMode === 'password'
          ? '账号密码只用于本次登录，应用不保存；登录后仅保留凭证，用于查询车辆证件和自动续办。'
          : '短信验证码由北京通发送，应用只提交验证码换取登录凭证，不保存密码。')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .lineHeight(17)
          .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  Content() {
    Scroll(this.pageScroller) {
      Column() {
        if (!this.ready) {
          Text(this.initFailed ? '本地数据读取失败，已暂停办理，请重启后重试' : '正在读取本地设置…')
        } else if (!this.consent || this.sessionState !== BjzSessionState.ACTIVE) {
          this.AuthCard()
        } else if (this.editing) {
          this.TripForm()
        } else {
          this.PermitCards()
        }

        if (this.tip !== '') {
          Text(this.tip)
            .fontSize(TEXT_CAPTION)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
            .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 4, bottom: 4 })
        }

        this.FootNote()
      }
      .width('100%')
      // 卡片是 calc 宽度（比屏窄 32vp），父列必须居中，否则整列贴左；顶部预留标题栏高度以支持上滑穿透顶栏模糊，底部让开手势区
      .alignItems(HorizontalAlign.Center)
      .padding({ top: SIZE_HDS_MINI_TITLE_BAR, bottom: 24 + SIZE_BOTTOM_GESTURE_SAFE_AREA })
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }

  /** 未授权态 */
  @Builder
  AuthCard() {
    Column() {
      // 头部：纯文字居中（分层图标资源在部分渠道不渲染，不再依赖它做锚点）
      Column() {
        Text('京行 · 六环外进京证')
          .fontSize(TEXT_CARD_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT_PRIMARY)
        Text(this.sessionState === BjzSessionState.EXPIRED
          ? '授权已过期，请重新验证身份'
          : '连接北京通，查看车辆与证件')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_SECONDARY)
          .margin({ top: 4 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .margin({ top: 6 })

      Divider().color(COLOR_DIVIDER).margin({ top: 16 })

      // 登录是这一页唯一的动作，紧跟头部，不再排在说明之后
      Column() {
        this.LoginForm()
      }
      .width('100%')
      .margin({ top: 16 })

      Text('首次申请需逐车确认真实行程')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .width('100%')
        .textAlign(TextAlign.Center)
        .margin({ top: 4 })
    }
    .width(CARD_WIDTH)
    .padding(SPACE_CARD_PADDING)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ top: 10 })
  }

  /** 已授权态：车辆 + 证件 + 操作 */
  @Builder
  PermitCards() {
    Column() {
      if (this.loading) {
        Text('正在读取证件…')
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
          .textAlign(TextAlign.Start)
          .padding(SPACE_CARD_PADDING)
      } else if (this.vehicles.length === 0) {
        Text('暂无车辆信息，请刷新或在官方渠道绑定车辆')
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
          .textAlign(TextAlign.Start)
          .padding(SPACE_CARD_PADDING)
      } else {
        ForEach(this.vehicles, (vehicle: BjzVehicle) => {
          this.VehicleCard(vehicle)
        }, (vehicle: BjzVehicle): string => 'v-' + vehicle.vId)
      }

      // 自动续办开关
      Row() {
        Column() {
          Text('自动续办六环外')
            .fontSize(TEXT_BODY)
            .fontColor(COLOR_TEXT_PRIMARY)
            .width('100%')
          Text('开启后立即检查。启动或回前台时，按已确认的固定行程和官方可选的最早衔接日期续办。应用关闭期间不会定时办理。')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
            .margin({ top: 2 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Toggle({ type: ToggleType.Switch, isOn: this.autoRenew })
          .enabled(!this.renewing && !this.loading)
          .selectedColor(COLOR_ACCENT)
          .onChange((isOn: boolean): void => {
            this.toggleRenew(isOn)
          })
      }
      .width(CARD_WIDTH)
      .padding(SPACE_CARD_PADDING)
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .borderRadius(SIZE_CARD_RADIUS)
      .margin({ top: 12 })

      // 立即检查
      Button(this.renewing ? '正在检查…' : (this.autoRenew ? '立即检查并续办' : '刷新并核实申请'))
        .fontSize(TEXT_CAPTION)
        .fontColor(COLOR_TEXT_PRIMARY)
        .backgroundColor(COLOR_BUTTON_BACKGROUND)
        .height(40)
        .width(CARD_WIDTH)
        .borderRadius(SIZE_BUTTON_RADIUS)
        .enabled(!this.renewing && !this.loading)
        .margin({ top: 12 })
        .onClick((): void => {
          this.runRenew()
        })

      // 退出授权
      Text('退出授权并清除凭证和行程')
        .enabled(!this.renewing)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 14, bottom: 6 })
        .onClick((): void => {
          this.logout()
        })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  TripForm() {
    if (this.first) {
      this.FirstApplyWizard()
    } else {
      this.RenewTripForm()
    }
  }

  /** 步骤条：1 选择证件 → 2 人员信息 → 3 进京信息 */
  @Builder
  StepIndicator() {
    Row() {
      ForEach(['选择证件', '人员信息', '进京信息'], (label: string, index: number) => {
        Row() {
          Text(String(index + 1))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(this.applyStep === index + 1 ? Color.White : COLOR_TEXT_MUTED)
            .width(18)
            .height(18)
            .textAlign(TextAlign.Center)
            .backgroundColor(this.applyStep === index + 1 ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
            .borderRadius(9)
          Text(label)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(this.applyStep === index + 1 ? COLOR_ACCENT : COLOR_TEXT_MUTED)
            .margin({ left: 4 })
          if (index < 2) {
            Text('›')
              .fontSize(TEXT_CAPTION)
              .fontColor(COLOR_TEXT_MUTED)
              .margin({ left: 6, right: 6 })
          }
        }
      }, (label: string) => label)
    }
    .width('100%')
  }

  @Builder
  PermitTypeOption(type: BjzPermitType, title: string, desc: string) {
    Column() {
      Text(title)
        .fontSize(TEXT_BODY)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.applyType === type ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)
      Text(desc)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .margin({ top: 4 })
      if (this.typeBlockReason(type) !== '') {
        Text(this.typeBlockReason(type))
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_STATUS_WARNING)
          .margin({ top: 4 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(12)
    .borderRadius(SIZE_BUTTON_RADIUS)
    .backgroundColor(this.applyType === type ? COLOR_ACCENT_FILL : COLOR_BUTTON_BACKGROUND)
    .border({ width: 1, color: this.applyType === type ? COLOR_ACCENT : COLOR_DIVIDER })
    .opacity(this.typeBlockReason(type) === '' ? 1 : 0.55)
    .onClick((): void => {
      if (this.typeBlockReason(type) === '') {
        this.applyType = type
      }
    })
  }

  @Builder
  DriverRow(label: string, value: string) {
    Row() {
      Text(label)
        .width(80)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
      Text(value)
        .fontSize(TEXT_CAPTION)
        .fontColor(COLOR_TEXT_PRIMARY)
        .layoutWeight(1)
    }
    .width('100%')
  }

  /** 首次申请三步向导：选择证件 → 人员信息 → 进京日期/目的/目的地/道路 */
  @Builder
  FirstApplyWizard() {
    Column({ space: 10 }) {
      Text((this.selected?.hphm ?? '') + ' · 首次申请')
        .fontSize(TEXT_BODY).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY)
      this.StepIndicator()

      if (this.applyStep === 1) {
        this.PermitTypeOption(BjzPermitType.OUTER, '进京证（六环外）', '不限办理次数，每次限通行 7 天')
        this.PermitTypeOption(BjzPermitType.INNER, '进京证（六环内）', '每年每车最多 12 次，每次限通行 7 天')
        Button('下一步').width('100%').backgroundColor(COLOR_ACCENT)
          .enabled(this.typeBlockReason(this.applyType) === '')
          .onClick((): void => {
            this.applyStep = 2
          })
      } else if (this.applyStep === 2) {
        Text('驾驶员信息')
          .fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY).width('100%')
        if (this.driverLoading) {
          Text('正在读取驾驶人信息…').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_MUTED).width('100%')
        } else if (this.driverInfo) {
          this.DriverRow('姓名', this.driverInfo.name)
          this.DriverRow('驾驶证号', this.driverInfo.licenseNo)
          if (this.driverInfo.fileNo !== '') {
            this.DriverRow('档案编号', this.driverInfo.fileNo)
          }
        } else {
          Text('未读取到驾驶人信息，请稍后重试').fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_STATUS_WARNING).width('100%')
        }
        Text('是否港澳台及外籍人士')
          .fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY).width('100%')
        Row({ space: 8 }) {
          Text('是')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(this.foreignPerson === 'yes' ? Color.White : COLOR_TEXT_PRIMARY)
            .padding({ left: 16, right: 16, top: 8, bottom: 8 })
            .backgroundColor(this.foreignPerson === 'yes' ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .onClick((): void => {
              this.foreignPerson = this.foreignPerson === 'yes' ? 'no' : 'yes'
              if (this.driverInfo) {
                this.driverInfo.foreignPerson = this.foreignPerson
              }
            })
        }.width('100%')
        Text('每个注册用户只能以本人身份申请办理进京证，同一时间只能为一辆机动车申请进京证。')
          .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_SECONDARY).width('100%')
        Row({ space: 10 }) {
          Button('上一步').layoutWeight(1).backgroundColor(COLOR_BUTTON_BACKGROUND).fontColor(COLOR_TEXT_PRIMARY)
            .onClick((): void => {
              this.applyStep = 1
            })
          Button('下一步').layoutWeight(1).backgroundColor(COLOR_ACCENT)
            .enabled(this.driverInfo !== undefined)
            .onClick((): void => {
              this.applyStep = 3
            })
        }.width('100%')
      } else {
        Text('进京日期')
          .fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY).width('100%')
        if (this.datesLoading) {
          Text('正在查询可选日期…').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_MUTED).width('100%')
        } else if (this.dateOptions.length === 0) {
          Text('当前没有可选的进京日期（可能有生效中或审核中的证件）')
            .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_STATUS_WARNING).width('100%')
        } else {
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(this.dateOptions, (d: string) => {
              Text(this.dateLabel(d))
                .fontSize(TEXT_CAPTION)
                .fontColor(this.entryDate === d ? Color.White : COLOR_TEXT_PRIMARY)
                .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                .margin({ right: 8, bottom: 8 })
                .backgroundColor(this.entryDate === d ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .onClick((): void => {
                  this.entryDate = d
                })
            }, (d: string) => d)
          }.width('100%')
        }

        Text('进京目的')
          .fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY).width('100%')
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(REASON_OPTIONS, (r: ReasonOption) => {
            Text(r.label)
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.draft[8] === r.code ? Color.White : COLOR_TEXT_PRIMARY)
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
              .backgroundColor(this.draft[8] === r.code ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .margin({ right: 8, bottom: 8 })
              .onClick((): void => {
                this.draft[7] = r.label
                this.draft[8] = r.code
              })
          }, (r: ReasonOption) => r.code)
        }.width('100%')

        if (this.applyType === BjzPermitType.OUTER && this.suggestion) {
          Column({ space: 8 }) {
            Row() {
              Text('六环外目的地参考').fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY)
              Blank()
              Button('换一个').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_ACCENT).backgroundColor(Color.Transparent)
                .onClick((): void => { this.suggestion = suggestOuterTrip(this.suggestion?.address) })
            }.width('100%')
            Text((this.suggestion?.district ?? '') + ' · ' + (this.suggestion?.address ?? ''))
              .fontSize(TEXT_BODY).fontColor(COLOR_TEXT_PRIMARY).width('100%')
            Text('参考道路为' + (this.suggestion?.roadName ?? '') + '，来自公开自驾指南。请核对实际进京道路。')
              .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_SECONDARY).width('100%')
            Button('符合我的行程，填入表单').fontSize(TEXT_CAPTION).width('100%')
              .fontColor(COLOR_ACCENT).backgroundColor(COLOR_CARD_BACKGROUND)
              .onClick((): void => { this.chooseSuggestion() })
          }.width('100%').padding(12).borderRadius(SIZE_BUTTON_RADIUS).backgroundColor(COLOR_BUTTON_BACKGROUND)
        }

        // ============ 目的地：选择地区 + 详细地址（展开式） ============
        Column() {
          Row() {
            Text('目的地')
              .fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY)
            Blank()
            Text(this.destSummary())
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.destSummary() === '请选择地区并填写详细地址' ? COLOR_TEXT_MUTED : COLOR_TEXT_PRIMARY)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1).textAlign(TextAlign.End)
            SymbolGlyph($r(this.destOpen ? 'sys.symbol.chevron_up' : 'sys.symbol.chevron_down'))
              .fontSize(12).fontColor([COLOR_TEXT_MUTED]).margin({ left: 6 })
          }
          .width('100%').height(40).alignItems(VerticalAlign.Center)
          .onClick((): void => { this.destOpen = !this.destOpen })

          if (this.destOpen) {
            Text('选择地区')
              .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_SECONDARY).width('100%')
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(BEIJING_DISTRICTS, (d: DistrictOption) => {
                Text(d.name)
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(this.draft[0] === d.name ? Color.White : COLOR_TEXT_PRIMARY)
                  .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                  .backgroundColor(this.draft[0] === d.name ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                  .borderRadius(SIZE_BUTTON_RADIUS)
                  .margin({ right: 6, bottom: 6 })
                  .onClick((): void => { this.selectDistrict(d) })
              }, (d: DistrictOption) => d.name)
            }.width('100%')
            Row() {
              Text('详细地址').width('40%').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_PRIMARY)
              TextInput({ text: this.draft[2], placeholder: '请填写详细目的地' })
                .fontSize(TEXT_CAPTION).layoutWeight(1).maxLength(100)
                .onChange((value: string): void => { this.editField(2, value) })
            }
          }
        }.width('100%').alignItems(HorizontalAlign.Start)

        // ============ 进京道路：车辆是否在京（是→在京详细地址 / 否→选择进京道路） ============
        Column() {
          Row() {
            Text('进京道路')
              .fontSize(TEXT_CAPTION).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY)
            Blank()
            Text(this.roadSummary())
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.roadSummary() === '请选择进京道路' ? COLOR_TEXT_MUTED : COLOR_TEXT_PRIMARY)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1).textAlign(TextAlign.End)
            SymbolGlyph($r(this.roadOpen ? 'sys.symbol.chevron_up' : 'sys.symbol.chevron_down'))
              .fontSize(12).fontColor([COLOR_TEXT_MUTED]).margin({ left: 6 })
          }
          .width('100%').height(40).alignItems(VerticalAlign.Center)
          .onClick((): void => { this.roadOpen = !this.roadOpen })

          if (this.roadOpen) {
            Row({ space: 8 }) {
              Text('车辆是否在京')
                .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_SECONDARY)
              Blank()
              Text('是')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(this.inBeijing ? Color.White : COLOR_TEXT_PRIMARY)
                .padding({ left: 16, right: 16, top: 6, bottom: 6 })
                .backgroundColor(this.inBeijing ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .onClick((): void => { this.inBeijing = true })
              Text('否')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(!this.inBeijing ? Color.White : COLOR_TEXT_PRIMARY)
                .padding({ left: 16, right: 16, top: 6, bottom: 6 })
                .backgroundColor(!this.inBeijing ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .onClick((): void => { this.inBeijing = false })
            }.width('100%')

            if (this.inBeijing) {
              Row() {
                Text('在京详细地址').width('40%').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_PRIMARY)
                TextInput({ text: this.stayAddress, placeholder: '请填写在京详细地址' })
                  .fontSize(TEXT_CAPTION).layoutWeight(1).maxLength(100)
                  .onChange((value: string): void => { this.stayAddress = value })
              }
            } else {
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(ROAD_OPTIONS, (r: RoadOption) => {
                  Text(r.name)
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(this.draft[9] === r.name ? Color.White : COLOR_TEXT_PRIMARY)
                    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                    .backgroundColor(this.draft[9] === r.name ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                    .borderRadius(SIZE_BUTTON_RADIUS)
                    .margin({ right: 6, bottom: 6 })
                    .onClick((): void => { this.selectRoad(r) })
                }, (r: RoadOption) => r.name)
              }.width('100%')
            }
          }
        }.width('100%').alignItems(HorizontalAlign.Start)

        Text('仅适用于本人驾驶、无同行人的行程。官方代码请核对官方资料，无法确认请在官方渠道办理。')
          .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_SECONDARY).width('100%')

        Row({ space: 10 }) {
          Button('上一步').layoutWeight(1).backgroundColor(COLOR_BUTTON_BACKGROUND).fontColor(COLOR_TEXT_PRIMARY)
            .onClick((): void => {
              this.applyStep = 2
            })
          Button(this.renewing ? '正在处理…' : '核对首次申请').layoutWeight(1).backgroundColor(COLOR_ACCENT)
            .onClick((): void => { this.confirmTrip() })
        }.width('100%')
      }

      Button('取消').width('100%').backgroundColor(COLOR_BUTTON_BACKGROUND).fontColor(COLOR_TEXT_PRIMARY)
        .onClick((): void => { this.cancelEditing() })
    }
    .enabled(!this.renewing)
    .width(CARD_WIDTH).padding(SPACE_CARD_PADDING).backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS).margin({ top: 12 })
  }

  /** 续办固定行程编辑（仅六环外自动续办使用） */
  @Builder
  RenewTripForm() {
    Column({ space: 10 }) {
      Text((this.selected?.hphm ?? '') + ' · 固定续办行程')
        .fontSize(TEXT_BODY).fontWeight(FontWeight.Medium).fontColor(COLOR_TEXT_PRIMARY)
      Text('仅适用于本人驾驶、无同行人的行程。请按实际行程填写目的地和进京道路。')
        .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_SECONDARY)
      ForEach(this.fields, (name: string, index: number) => {
        Row() {
          Text(name).width('40%').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_PRIMARY)
          TextInput({ text: this.draft[index], placeholder: '请填写' })
            .fontSize(TEXT_CAPTION).layoutWeight(1).maxLength(100)
            .onChange((value: string): void => { this.editField(index, value) })
        }
      }, (name: string): string => name)
      Button(this.renewing ? '正在处理…' : '核对并保存续办行程')
        .width('100%').backgroundColor(COLOR_ACCENT).onClick((): void => { this.confirmTrip() })
      Button('取消').width('100%').backgroundColor(COLOR_BUTTON_BACKGROUND).fontColor(COLOR_TEXT_PRIMARY)
        .onClick((): void => { this.cancelEditing() })
    }
    .enabled(!this.renewing)
    .width(CARD_WIDTH).padding(SPACE_CARD_PADDING).backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS).margin({ top: 12 })
  }

  @Builder
  VehicleCard(vehicle: BjzVehicle) {
    Column() {
      Row() {
        Text(vehicle.hphm)
          .fontSize(TEXT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor(COLOR_TEXT_PRIMARY)
        Blank()
        if (vehicle.innerRemain >= 0) {
          Text('六环内剩 ' + String(vehicle.innerRemain) + ' 次')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
        }
      }
      .width('100%')

      // 六环外（本页主对象）
      Row() {
        Text('六环外')
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width(64)
        Text(this.outerLatestOf(vehicle.vId) === undefined
          ? '未办理'
          : this.permitSummary(this.outerLatestOf(vehicle.vId) as BjzPermitRecord))
          .fontSize(TEXT_CAPTION)
          .fontColor(this.outerLatestOf(vehicle.vId) === undefined
            ? COLOR_TEXT_MUTED
            : this.permitColor(this.outerLatestOf(vehicle.vId) as BjzPermitRecord))
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 10 })

      // 六环内：到期日可续办六环内/六环外；可办时给申请入口（每次独立申请，无自动续办）
      Row() {
        Text('六环内')
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width(64)
        Text(this.innerSummary(vehicle.vId))
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_MUTED)
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 6 })
      if (bjzRenewService.pendingDate(vehicle) !== '') {
        Text(bjzRenewService.pendingDate(vehicle) + ' 申请待核实，已暂停重提')
          .fontColor(COLOR_STATUS_WARNING).fontSize(TEXT_CAPTION_SMALL).margin({ top: 12 })
        Button('已在官方渠道核实结果').onClick((): void => { this.review(vehicle) })
          .enabled(!this.renewing).fontSize(TEXT_CAPTION).margin({ top: 8 })
      } else if (this.canFirstApply(vehicle)) {
        // 六环外首办可办，或六环内可办且无六环外历史（如六环内到期日续办）：
        // 统一一个入口，证件类型在向导第 1 步选，不再并排两个按钮
        Button('申请进京证').onClick((): void => {
          const type: BjzPermitType = applicationBlock(this.permits, vehicle, true) === ''
            ? BjzPermitType.OUTER : BjzPermitType.INNER
          this.editTrip(vehicle, true, type)
        })
          .enabled(!this.renewing).fontSize(TEXT_CAPTION).margin({ top: 12 })
      } else if (vehicle.listsComplete && this.outerPermitOf(vehicle.vId) !== undefined) {
        // 有历史六环外记录时，首次申请的判定会先返回"请使用续办"，
        // 跨车限制要单独提示，否则用户不知道为什么不能办
        if (crossVehicleBlock(this.permits, vehicle) !== '') {
          Text(crossVehicleBlock(this.permits, vehicle)).fontColor(COLOR_STATUS_WARNING)
            .fontSize(TEXT_CAPTION_SMALL).margin({ top: 12 })
        }
        Button(bjzRenewService.tripFor(vehicle) ? '修改续办行程' : '设置续办行程')
          .onClick((): void => { this.editTrip(vehicle, false) })
          .enabled(!this.renewing).fontSize(TEXT_CAPTION).margin({ top: 8 })
      } else {
        Text(applicationBlock(this.permits, vehicle, true)).fontColor(COLOR_STATUS_WARNING)
          .fontSize(TEXT_CAPTION_SMALL).margin({ top: 12 })
      }
    }
    .width(CARD_WIDTH)
    .alignItems(HorizontalAlign.Start)
    .padding(SPACE_CARD_PADDING)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ top: 12 })
  }

  /** 是否可以进入首次申请向导：六环外首办可办，或六环内可办且本车无六环外历史 */
  private canFirstApply(vehicle: BjzVehicle): boolean {
    if (applicationBlock(this.permits, vehicle, true) === '') {
      return true
    }
    return applicationBlock(this.permits, vehicle, true, BjzPermitType.INNER) === ''
      && this.outerPermitOf(vehicle.vId) === undefined
  }

  /** 向导第 1 步：某证件类型当前是否可办（空串 = 可办） */
  private typeBlockReason(type: BjzPermitType): string {
    const car: BjzVehicle | undefined = this.selected
    if (!car) {
      return ''
    }
    return applicationBlock(this.permits, car, true, type)
  }

  private innerSummary(vId: string): string {
    for (let i = 0; i < this.permits.length; i++) {
      const p: BjzPermitRecord = this.permits[i]
      if (p.vId === vId && p.permitType === BjzPermitType.INNER) {
        return this.permitSummary(p)
      }
    }
    return '未办理（本应用不代办理）'
  }

  /** 底部说明：政策口径 + 隐私 */
  @Builder
  FootNote() {
    Column() {
      Text('车辆和证件数据来自北京市公安交通管理部门的进京证服务。京行为第三方应用，办理结果以官方记录为准。')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .lineHeight(17)
        .width('100%')

      if (this.consent && this.sessionState === BjzSessionState.ACTIVE) {
        Text('退出授权会清除本机凭证与固定行程。防重记录保留到核实完成，避免重新登录后重复申请。')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .lineHeight(17)
          .width('100%')
          .margin({ top: 6 })
      }
    }
    .width('100%')
    .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 16 })
  }
}
