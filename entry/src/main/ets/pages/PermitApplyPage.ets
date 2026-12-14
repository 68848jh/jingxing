/**
 * 京行 - 进京证（授权 + 六环外自动续办）
 *
 * 【页面只做三件事】展示车辆与证件状态、发起官方授权、触发一次续办检查。
 * 所有判定逻辑在 BjzRenewService 里，页面不重复算日期、不重复判类型。
 *
 * 【授权走官方页面】Web 组件加载北京市统一身份认证的登录页，账号密码只经过
 * 官方页面，不经过本应用进程。应用只保留登录后的会话凭证。
 *
 * 【为什么不是"账号密码自动填"】官方登录要图形验证码，前端和服务端双层拦，
 * 去不掉；把密码留在设备上换不来更好的体验，只换来更大的风险。
 */

import { webview } from '@kit.ArkWeb'
import { PageTopBar } from '../components/PageTopBar'
import { BjzSessionState, bjzSessionService } from '../services/BjzSessionService'
import { bjzPermitService } from '../services/BjzPermitService'
import { BjzRenewOutcome, bjzRenewService, BjzRenewResult } from '../services/BjzRenewService'
import { BJZ_LOGIN_URL } from '../config/BjzConfig'
import {
  BjzPermitRecord,
  BjzPermitType,
  BjzStateResult,
  BjzVehicle,
  daysUntilExpire,
  isActivePermit,
  permitTypeLabel
} from '../models/BjzModels'
import { extractSsoToken } from '../utils/BjzUrl'
import {
  COLOR_ACCENT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SPACE_CARD_PADDING,
  SPACE_PAGE_PADDING,
  SPACE_SECTION,
  TEXT_BODY,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

/** 卡片统一宽度：撑满减左右留白（width 100% 再加左右 margin 会溢出屏幕） */
const CARD_WIDTH: string = 'calc(100% - 32vp)'

@Entry
@Component
struct PermitApplyPage {
  /** 会话状态（none / active / expired） */
  @StorageProp('bjzSessionState') sessionState: string = BjzSessionState.NONE

  /** 是否展开官方登录页 */
  @State private showWeb: boolean = false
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
  @State private autoRenew: boolean = true

  private controller: webview.WebviewController = new webview.WebviewController()

  aboutToAppear(): void {
    this.autoRenew = bjzRenewService.isAutoRenewEnabled()
    if (bjzSessionService.hasSession()) {
      this.loadData()
    }
  }

  /** 拉车辆与证件 */
  private async loadData(): Promise<void> {
    this.loading = true
    const state: BjzStateResult = await bjzPermitService.fetchState()
    this.loading = false
    if (!state.ok) {
      this.tip = state.reason
      this.vehicles = []
      this.permits = []
      return
    }
    this.vehicles = state.vehicles
    this.permits = state.permits
    this.tip = state.vehicles.length === 0 ? '账号下还没有绑定车辆' : ''
  }

  /**
   * 从任何一次导航里捞 token。
   * 三个回调都要挂：302 跳转和页面内跳转的触发时机不同，只挂一个会漏。
   */
  private catchToken(url: string): void {
    const token: string = extractSsoToken(url)
    if (token === '') {
      return
    }
    bjzSessionService.setSsoToken(token)
    this.showWeb = false
    this.tip = '授权成功'
    this.loadData()
  }

  /** 手动触发一次检查（含提交） */
  private async runRenew(): Promise<void> {
    if (this.renewing) {
      return
    }
    this.renewing = true
    this.tip = '正在检查证件状态…'
    const result: BjzRenewResult = await bjzRenewService.autoRenewIfDue()
    this.renewing = false
    this.tip = this.describeRenew(result)
    if (result.outcome === BjzRenewOutcome.SUCCESS || result.outcome === BjzRenewOutcome.PENDING_VERIFY) {
      this.loadData()
    }
  }

  private describeRenew(result: BjzRenewResult): string {
    switch (result.outcome) {
      case BjzRenewOutcome.SUCCESS:
        return `${result.plate} 六环外证已提交，${result.effectiveDate} 生效`
      case BjzRenewOutcome.PENDING_VERIFY:
        return `${result.plate} 已提交，暂未查到记录，稍后自动复查`
      case BjzRenewOutcome.NOT_DUE:
        return '当前没有需要续办的证件'
      case BjzRenewOutcome.NEED_LOGIN:
        return '登录已过期，请重新授权'
      default:
        return result.reason !== '' ? result.reason : '续办失败，请稍后重试'
    }
  }

  /** 某辆车的六环外证（优先取生效中/最近一张） */
  private outerPermitOf(vId: string): BjzPermitRecord | undefined {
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
      if (isActivePermit(p) && !isActivePermit(latest)) {
        latest = p
      }
    }
    return latest
  }

  /** 证件状态一句话 */
  private permitSummary(record: BjzPermitRecord): string {
    const days: number = daysUntilExpire(record)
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
    if (days < 0) {
      return `已过期（${expireText}）`
    }
    return record.status !== '' ? record.status : '未办理'
  }

  private permitColor(record: BjzPermitRecord): Resource {
    if (isActivePermit(record)) {
      return COLOR_STATUS_SUCCESS
    }
    const days: number = daysUntilExpire(record)
    if (days <= 1) {
      return COLOR_STATUS_WARNING
    }
    return COLOR_TEXT_SECONDARY
  }

  build() {
    Column() {
      PageTopBar({ title: '进京证' })

      if (this.showWeb) {
        this.LoginWebView()
      } else {
        this.Content()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }

  /** 官方登录页（全屏占满剩余高度） */
  @Builder
  LoginWebView() {
    Column() {
      Row() {
        Text('登录北京通账号')
          .fontSize(TEXT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor(COLOR_TEXT_PRIMARY)
          .layoutWeight(1)
        Text('取消')
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_SECONDARY)
          .padding({ left: 12, top: 8, bottom: 8 })
          .onClick((): void => {
            this.showWeb = false
          })
      }
      .width('100%')
      .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 10, bottom: 10 })

      Divider().color(COLOR_DIVIDER)

      Web({ src: BJZ_LOGIN_URL, controller: this.controller })
        .layoutWeight(1)
        .width('100%')
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .onPageBegin((event: OnPageBeginEvent): void => {
          this.catchToken(event.url)
        })
        .onPageEnd((event: OnPageEndEvent): void => {
          this.catchToken(event.url)
        })
        .onLoadIntercept((event: OnLoadInterceptEvent): boolean => {
          this.catchToken(event.data.getRequestUrl())
          return false
        })
    }
    .width('100%')
    .layoutWeight(1)
  }

  @Builder
  Content() {
    Scroll() {
      Column() {
        if (this.sessionState === BjzSessionState.NONE || this.sessionState === BjzSessionState.EXPIRED) {
          this.AuthCard()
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
      // 卡片是 calc 宽度（比屏窄 32vp），父列必须居中，否则整列贴左
      .alignItems(HorizontalAlign.Center)
      .padding({ bottom: 24 })
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  /** 未授权态 */
  @Builder
  AuthCard() {
    Column() {
      Text(this.sessionState === BjzSessionState.EXPIRED ? '授权已过期' : '授权一次，之后自动续办')
        .fontSize(TEXT_BODY)
        .fontWeight(FontWeight.Medium)
        .fontColor(COLOR_TEXT_PRIMARY)
        .width('100%')

      Text('六环外进京证不限办理次数，每次 7 天。授权后，证件到期当天由本应用提交下一张，不需要你每天记着。')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .lineHeight(18)
        .width('100%')
        .margin({ top: 6 })

      Button('登录北京通账号')
        .fontSize(TEXT_CAPTION)
        .fontColor(Color.White)
        .backgroundColor(COLOR_ACCENT)
        .height(40)
        .width('100%')
        .borderRadius(SIZE_BUTTON_RADIUS)
        .margin({ top: 14 })
        .onClick((): void => {
          this.showWeb = true
        })

      Text('账号密码只输入在官方页面，应用不保存密码')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .width('100%')
        .margin({ top: 8 })
    }
    .width(CARD_WIDTH)
    .padding(SPACE_CARD_PADDING)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ top: SPACE_SECTION })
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
        Text('账号下还没有绑定车辆，请先在官方页面添加')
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
          Text('到期当天自动提交下一张，提前或过期都会补办')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
            .margin({ top: 2 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Toggle({ type: ToggleType.Switch, isOn: this.autoRenew })
          .selectedColor(COLOR_ACCENT)
          .onChange((isOn: boolean): void => {
            this.autoRenew = isOn
            bjzRenewService.setAutoRenew(isOn)
          })
      }
      .width(CARD_WIDTH)
      .padding(SPACE_CARD_PADDING)
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .borderRadius(SIZE_CARD_RADIUS)
      .margin({ top: 12 })

      // 立即检查
      Button(this.renewing ? '正在检查…' : '立即检查并续办')
        .fontSize(TEXT_CAPTION)
        .fontColor(COLOR_TEXT_PRIMARY)
        .backgroundColor(COLOR_BUTTON_BACKGROUND)
        .height(40)
        .width(CARD_WIDTH)
        .borderRadius(SIZE_BUTTON_RADIUS)
        .enabled(!this.renewing)
        .margin({ top: 12 })
        .onClick((): void => {
          this.runRenew()
        })

      // 退出授权
      Text('退出授权并清除本机凭证')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 14, bottom: 6 })
        .onClick((): void => {
          bjzSessionService.clear()
          this.vehicles = []
          this.permits = []
          this.tip = ''
        })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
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
        Text(this.outerPermitOf(vehicle.vId) === undefined
          ? '未办理'
          : this.permitSummary(this.outerPermitOf(vehicle.vId) as BjzPermitRecord))
          .fontSize(TEXT_CAPTION)
          .fontColor(this.outerPermitOf(vehicle.vId) === undefined
            ? COLOR_TEXT_MUTED
            : this.permitColor(this.outerPermitOf(vehicle.vId) as BjzPermitRecord))
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 10 })

      // 六环内只展示，不代办理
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
    }
    .width(CARD_WIDTH)
    .alignItems(HorizontalAlign.Start)
    .padding(SPACE_CARD_PADDING)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ top: 12 })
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
      Text('六环外证不限办理次数，每次 7 天；六环内证每年 12 次、提交即占用，'
        + '本应用只自动办理六环外，六环内请自行在官方渠道办理。')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .lineHeight(17)
        .width('100%')

      Text('本机仅保存登录凭证用于自动续办，不上传账号密码；可随时在页面底部退出授权。')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .lineHeight(17)
        .width('100%')
        .margin({ top: 6 })
    }
    .width('100%')
    .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 16 })
  }
}
