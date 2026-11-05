/**
 * 京行地图 - 我的
 *
 * 【视觉层级】页面按"我是谁 → 我有什么特权 → 我怎么用 → 其他"排序：
 *   1. 身份卡（头像 + 名称 + 身份标签 + 登录/退出操作）   —— 一眼看清当前是谁
 *   2. 路线规划模式（三档单选，仅登录后出现）            —— 唯一一个"经常要调"的偏好
 *   3. 管理员模式（口令）                                —— 低频，但开启后地图页入口全变
 *   4. 设置（单个入口，四项内容在 SettingsMenuPage 里逐级展开）
 *
 * 四块内容原来是四张同权重的大卡片竖着堆，卡片一样大、标题一样重，
 * 用户分不清哪块是"看状态"、哪块是"点操作"，也找不到要调的东西在哪。
 * 现在身份卡最重（头像大字），偏好项用分段控件压缩高度，低频管理项收进卡片，
 * 设置列表整体收进独立菜单页，这里只留一行入口。
 *
 * 管理员模式：本地口令开启（RoleService），开启后地图页显示
 * 加标记/违法短信解析/编辑与删除标记点等管理入口；角色为客户端
 * 本地认定，防误触不防破解。
 */

import { LoginWithHuaweiIDButton, loginComponentManager } from '@kit.AccountKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { PageHeader } from '../components/PageHeader'
import { SettingItem } from '../components/SettingItem'
import { ROLE_ADMIN, ROLE_USER, roleService } from '../services/RoleService'
import {
  describeHuaweiAuthError,
  huaweiAccountService,
  HuaweiAuthErrorCode,
  SilentLoginOutcome,
  SilentLoginResult
} from '../services/HuaweiAccountService'
import {
  MODE_NORMAL,
  ROUTE_MODE_SPECS,
  RouteModeSpec,
  routePlanModeService,
  routeModeSpec
} from '../services/RoutePlanModeService'
import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_SUCCESS,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  COLOR_USER_AVATAR,
  SIZE_AVATAR,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SPACE_CARD_PADDING,
  SPACE_PAGE_PADDING,
  SPACE_SECTION,
  TEXT_BODY,
  TEXT_BRAND_TITLE,
  TEXT_BUTTON,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL,
  TEXT_CARD_TITLE,
  TEXT_NAV
} from '../utils/AppTheme'

/** 卡片统一外边距：撑满减左右留白，底部留 16 */
const CARD_WIDTH: string = 'calc(100% - ' + (SPACE_PAGE_PADDING * 2) + 'vp)'

/** SectionTitle 参数（对象字面量形式，见 Builder 注释） */
interface SectionTitleParams {
  title: string
  trailing: string
}

@Component
export struct MinePage {
  /** 当前角色（RoleService 经 AppStorage 广播，设置页/地图页全局联动） */
  @StorageProp('userRole') userRole: string = ROLE_USER
  /** 当前路线规划模式（RoutePlanModeService 经 AppStorage 广播，地图页立即按新模式重算） */
  @StorageProp('routePlanMode') routePlanMode: string = MODE_NORMAL
  /** 华为账号登录状态（HuaweiAccountService 经 AppStorage 广播） */
  @StorageProp('hwAccountLoggedIn') hwAccountLoggedIn: boolean = false

  // 管理员口令输入区
  @State adminInputVisible: boolean = false
  @State adminPassword: string = ''
  @State adminError: string = ''

  /** 口令框展开后卡片变高，按钮可能落在视口外，用它主动滚到底 */
  private pageScroller: Scroller = new Scroller()

  /** 是否正在静默登录（防连点，也用于按钮文案） */
  @State silentLoggingIn: boolean = false
  /** 静默登录失败原因；空串表示没有需要提示的问题 */
  @State silentLoginHint: string = ''
  /** 静默登录失败是否属于配置错误（配置问题必须显眼提示，不能静默吞掉） */
  @State silentLoginConfigBroken: boolean = false

  /** 是否已勾选华为账号认证协议 */
  @State agreementAccepted: boolean = false
  /** 授权登录失败的就地提示（与静默登录提示分开：一个是"点按钮"的结果，一个是"自动恢复"的结果） */
  @State authLoginError: string = ''

  /**
   * 华为账号登录按钮控制器：注册回调 + 协议状态。
   * 原来这套逻辑放在独立的 LoginPage 里，用户点「我的」页的登录按钮后
   * 要跳到一层几乎一样的页面再点一次同名的按钮，中间这层没有任何新信息，
   * 所以直接内嵌到本页，点一次就拉起系统华为账号授权。
   */
  authController: loginComponentManager.LoginWithHuaweiIDButtonController =
    new loginComponentManager.LoginWithHuaweiIDButtonController()
      .setAgreementStatus(loginComponentManager.AgreementStatus.NOT_ACCEPTED)
      .onClickLoginWithHuaweiIDButton((error: BusinessError | undefined,
        credential: loginComponentManager.HuaweiIDCredential) => {
        this.handleLoginResult(error, credential)
      })

  /** 处理授权登录回调：成功保存登录态，失败按错误码就地提示 */
  private handleLoginResult(error: BusinessError | undefined,
    credential: loginComponentManager.HuaweiIDCredential): void {
    if (error !== undefined) {
      hilog.error(0x0001, 'MinePage', 'auth login failed, code: %{public}d', error.code)
      // 用户主动取消属于正常交互，不必报错打扰
      if (error.code !== HuaweiAuthErrorCode.ERROR_CODE_USER_CANCEL) {
        this.authLoginError = describeHuaweiAuthError(error)
      }
      return
    }
    if (huaweiAccountService.saveLoginCredential(credential.unionID)) {
      // 登录态经 AppStorage 广播，卡片会自动切到"已登录"形态，错误提示顺手清掉
      this.authLoginError = ''
      this.silentLoginHint = ''
      this.silentLoginConfigBroken = false
      hilog.info(0x0001, 'MinePage', 'auth login succeeded')
    } else {
      this.authLoginError = '登录凭证为空，请重试'
    }
  }

  /** 勾选/取消协议：必须同步给按钮控制器，否则点按钮会收到 1005300001 */
  private toggleAgreement(accepted: boolean): void {
    this.agreementAccepted = accepted
    this.authController.setAgreementStatus(accepted
      ? loginComponentManager.AgreementStatus.ACCEPTED
      : loginComponentManager.AgreementStatus.NOT_ACCEPTED)
  }

  /** 当前是否管理员 */
  private isAdmin(): boolean {
    return this.userRole === ROLE_ADMIN
  }

  /** 当前模式一句话说明（卡片右上角展示） */
  private currentModeLabel(): string {
    return routeModeSpec(this.routePlanMode).label
  }

  /** 切换模式：Service 立即广播到 AppStorage，地图页 @StorageProp 收到后重算当前路线 */
  private selectMode(mode: string): void {
    if (mode === this.routePlanMode) {
      return
    }
    routePlanModeService.setMode(mode)
  }

  /** 口令核验：成功即收起输入区，失败就地提示。提交按钮与键盘 Done 共用。 */
  private verifyAdminPassword(): void {
    if (roleService.becomeAdmin(this.adminPassword)) {
      this.adminInputVisible = false
      this.adminPassword = ''
      this.adminError = ''
    } else {
      this.adminError = '口令不正确，请重试'
    }
  }

  /**
   * 手动触发一次静默登录。
   * 成功/失败都就地写进 silentLoginHint，不再用 toast ——
   * toast 两秒就散，配置错误这种"必须去改 AGC"的提示一闪而过等于没提示。
   */
  private trySilentLogin(): void {
    if (this.silentLoggingIn) {
      return
    }
    this.silentLoggingIn = true
    this.silentLoginHint = ''
    this.silentLoginConfigBroken = false
    huaweiAccountService.silentLogin()
      .then((outcome: SilentLoginOutcome): void => {
        this.silentLoggingIn = false
        if (outcome.result === SilentLoginResult.LOGGED_IN) {
          this.silentLoginHint = ''
          return
        }
        if (outcome.result === SilentLoginResult.ACCOUNT_NOT_LOGIN) {
          this.silentLoginHint = '本机尚未登录华为账号，请先在系统设置中登录后再试'
          return
        }
        if (outcome.result === SilentLoginResult.CONFIG_INVALID) {
          this.silentLoginConfigBroken = true
          this.silentLoginHint = '华为账号服务配置有误（Client ID 或签名指纹未在 AGC 配置），'
            + '静默登录与账号登录都无法使用'
            + this.describeErrorDetail(outcome)
          return
        }
        if (outcome.result === SilentLoginResult.NETWORK_ERROR) {
          this.silentLoginHint = '网络异常，请检查网络后重试' + this.describeErrorDetail(outcome)
          return
        }
        this.silentLoginHint = '静默登录未成功，可尝试用华为账号登录' + this.describeErrorDetail(outcome)
      })
      .catch((err: BusinessError): void => {
        this.silentLoggingIn = false
        hilog.error(0x0001, 'MinePage', 'silent login unexpected: %{public}s', JSON.stringify(err))
        this.silentLoginHint = '静默登录失败，请稍后重试'
      })
  }

  /**
   * 拼上原始错误码与消息。
   * 只给一句"配置有误"没法定位——同一个码可能是 client_id 没配，也可能是签名指纹没配，
   * 原始 message 里通常直接点名（如 Invalid appId parameter），照抄给用户最省事。
   */
  private describeErrorDetail(outcome: SilentLoginOutcome): string {
    if (outcome.code === 0 && outcome.message.length === 0) {
      return ''
    }
    const parts: string[] = []
    if (outcome.code !== 0) {
      parts.push('错误码 ' + outcome.code)
    }
    if (outcome.message.length > 0) {
      parts.push(outcome.message)
    }
    return '（' + parts.join(' · ') + '）'
  }

  /** 退出华为账号登录（仅清空应用内登录态） */
  private logoutHuaweiAccount(): void {
    huaweiAccountService.logout()
    this.silentLoginHint = ''
    this.silentLoginConfigBroken = false
  }

  /** 头像字：未登录统一显示"访"（未注册，只代表本机访客），登录后显示"华"，管理员显示"管" */
  private avatarChar(): string {
    if (this.hwAccountLoggedIn) {
      return '华'
    }
    return this.isAdmin() ? '管' : '访'
  }

  /** 身份名称：未登录就说"未登录"，不叫"游客"——本应用没有游客身份这回事 */
  private userTitle(): string {
    if (this.hwAccountLoggedIn) {
      return '华为账号用户'
    }
    return this.isAdmin() ? '管理员' : '未登录'
  }

  /** 身份补充说明（位置紧跟名称，用来说明"为什么是这个名字"） */
  private userSubtitle(): string {
    if (this.hwAccountLoggedIn) {
      // 不展示 UnionID：它是一串内部标识，对用户没有任何可读意义，
      // 手机号又拿不到（凭证里只有 unionID/openID/authorizationCode/idToken，
      // 换手机号必须由服务端调华为接口，本应用无后端），所以直说登录状态即可。
      return '已通过华为账号授权，登录状态已同步到本机'
    }
    if (this.isAdmin()) {
      return '管理员模式已开启，地图页可见管理入口'
    }
    return '登录后可跨设备保持账号状态'
  }

  /** 进入「设置」菜单页，具体设置项在菜单页里逐级展开 */
  private openSettingsMenu(): void {
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/SettingsMenuPage'
    }).catch((err: BusinessError) => {
      hilog.error(0x0001, 'MinePage', 'Failed to open settings menu: %{public}s', JSON.stringify(err))
    })
  }

  /**
   * 身份标签：一行小胶囊，比在标题栏里写"已登录/未登录"更好扫。
   * 华为账号 > 管理员，只展示最高优先级的那个身份；未登录时不给标签，
   * 标题已经是"未登录"，再挂一个"游客"标签等于同一个信息说两遍。
   */
  @Builder
  IdentityBadge(label: string, color: string, filled: boolean) {
    Text(label)
      .fontSize(TEXT_NAV)
      .fontColor(color)
      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      .borderRadius(SIZE_BUTTON_RADIUS - 4)
      .backgroundColor(filled ? COLOR_ACCENT_FILL : COLOR_BUTTON_BACKGROUND)
      .margin({ right: 6 })
  }

  /** 卡片小标题（左侧竖条 + 文字） */
  /**
   * 卡片标题。
   * 参数必须是对象字面量：@Builder 按值传参时内部不会随状态刷新重建，
   * 只有对象字面量形式的参数才能让 trailing 跟着 userRole 一起变。
   */
  @Builder
  SectionTitle($$: SectionTitleParams) {
    Row() {
      Rect()
        .width(3)
        .height(14)
        .fill(COLOR_ACCENT)
        .radius(2)
        .margin({ right: 8 })

      Text($$.title)
        .fontSize(TEXT_CARD_TITLE)
        .fontWeight(FontWeight.Bold)
        .fontColor(COLOR_TEXT_PRIMARY)

      Blank()

      if ($$.trailing.length > 0) {
        Text($$.trailing)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_ACCENT)
      }
    }
    .width('100%')
  }

  /** 小号次要按钮（取消 / 退出登录这类） */
  @Builder
  GhostButton(label: string, color: string, onTap: () => void) {
    Text(label)
      .fontSize(TEXT_BUTTON)
      .fontColor(color)
      .height(36)
      .padding({ left: 14, right: 14 })
      .textAlign(TextAlign.Center)
      .backgroundColor(COLOR_BUTTON_BACKGROUND)
      .borderRadius(SIZE_BUTTON_RADIUS)
      // 卡片内按钮都在"标题 + 说明"之下，统一留上间距；
      // 写在 Builder 里而不是逐个调用点补，省得有的地方补了有的地方忘。
      .margin({ top: 12 })
      .onClick(onTap)
  }

  /** 路线模式档位标签：把"离点位多远"做成右侧小胶囊，一眼能比较 */
  @Builder
  ModeDistanceChip(text: string, active: boolean) {
    Text(text)
      .fontSize(TEXT_NAV)
      .fontColor(active ? COLOR_ACCENT : COLOR_TEXT_MUTED)
      .padding({ left: 8, right: 8, top: 2, bottom: 2 })
      .borderRadius(SIZE_BUTTON_RADIUS - 4)
      .backgroundColor(active ? COLOR_ACCENT_FILL : COLOR_BUTTON_BACKGROUND)
  }

  build() {
    // 整页可滚动：内容远超一屏。不能用 Blank() 撑底部，它在 Scroll 里不参与测量。
    Scroll(this.pageScroller) {
      Column() {
        PageHeader({
          title: '我的',
          subtitle: '账号、偏好与应用设置'
        })

        // ==================== 1. 身份卡 / 登录卡 ====================
        Column() {
          Row() {
            // 头像：只在登录后出现。未登录时没有"身份"可看，
            // 顶一个空白圆头像只会让人以为自己的头像是没加载出来。
            if (this.hwAccountLoggedIn) {
              Column() {
                Text(this.avatarChar())
                  .fontSize(TEXT_BRAND_TITLE)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  .fontWeight(FontWeight.Bold)
              }
              .width(SIZE_AVATAR)
              .height(SIZE_AVATAR)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
              .backgroundColor(COLOR_USER_AVATAR)
              .borderRadius(SIZE_AVATAR / 2)
              .border({ width: 2, color: COLOR_ACCENT })
            }

            Column() {
              // 名称行：名字 + 当前身份标签同排，标签紧跟名字说明"这个人是哪种身份"
              Row({ space: 8 }) {
                Text(this.userTitle())
                  .fontSize(TEXT_CARD_TITLE + 2)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })

                if (this.hwAccountLoggedIn) {
                  this.IdentityBadge('华为账号', COLOR_ACCENT, true)
                } else if (this.isAdmin()) {
                  this.IdentityBadge('管理员', COLOR_STATUS_SUCCESS, true)
                }
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Text(this.userSubtitle())
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_SECONDARY)
                .margin({ top: 6 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            .margin({ left: this.hwAccountLoggedIn ? SPACE_CARD_PADDING - 2 : 0 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          // 账号操作区：仅未登录时给华为账号登录一个入口。
          // 已登录时这里什么都不放：
          //   - "重新校验登录"（静默登录）是启动时自动跑的兜底能力，
          //     和主登录按钮并排只会让人犹豫"该点哪个"，两者拿到的是同一个 UnionID；
          //   - "退出登录"是低频破坏性操作，紧贴头像容易被误触，
          //     已挪到页面最底部单独一块。
          if (!this.hwAccountLoggedIn) {
            // 直接内嵌 Account Kit 官方按钮：点一次就拉起系统华为账号授权，
            // 不再经 LoginPage 中转。
            Column() {
              LoginWithHuaweiIDButton({
                params: {
                  style: loginComponentManager.Style.BUTTON_RED,
                  borderRadius: SIZE_BUTTON_RADIUS + 6,
                  loginType: loginComponentManager.LoginType.ID,
                  supportDarkMode: true
                },
                controller: this.authController
              })
            }
            .width('100%')
            .height(44)
            .margin({ top: 16 })

            // 协议勾选：必须勾了才能完成授权，未勾直接点按钮会收到 1005300001
            Row() {
              Checkbox()
                .width(20)
                .height(20)
                .select(this.agreementAccepted)
                .selectedColor(COLOR_ACCENT)
                .onChange((value: boolean) => {
                  this.toggleAgreement(value)
                })

              Text('已阅读并同意《华为账号用户认证协议》与《京行地图隐私政策》')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_SECONDARY)
                .margin({ left: 8 })
                .layoutWeight(1)
                .onClick(() => {
                  this.toggleAgreement(!this.agreementAccepted)
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
            .margin({ top: 10 })

            // 授权失败就地提示（用户取消不提示）
            if (this.authLoginError.length > 0) {
              Text(this.authLoginError)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_STATUS_ERROR)
                .width('100%')
                .margin({ top: 8 })
            }
          }

          // 静默登录结果就地提示。配置类错误用红色并加边框强调：
          // 这类问题用户改不了应用，必须让他知道"不是网络抖，是配置没配"。
          if (this.silentLoginHint.length > 0) {
            Text(this.silentLoginHint)
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.silentLoginConfigBroken ? COLOR_STATUS_ERROR : COLOR_TEXT_MUTED)
              .width('100%')
              .padding({
                left: 10,
                right: 10,
                top: 8,
                bottom: 8
              })
              .margin({ top: 10 })
              .borderRadius(SIZE_BUTTON_RADIUS - 2)
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .border({
                width: this.silentLoginConfigBroken ? 1 : 0,
                color: this.silentLoginConfigBroken ? COLOR_STATUS_ERROR : Color.Transparent
              })
          }
          // 未登录时路线模式不显示，这里补一句说明它的去向，
          // 免得用户以为"模式选择不见了"。
          if (!this.hwAccountLoggedIn) {
            Text('登录后可设置路线规划模式，切换安全 / 常规 / 激进三档避拍距离。')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 12 })
          }
          // 未登录时补一条：登录走的是华为账号授权，本应用拿不到你的密码
          if (!this.hwAccountLoggedIn) {
            Text('使用华为账号登录，本应用不会获取你的账号密码。')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 6 })
          }
        }
        .width(CARD_WIDTH)
        .padding(SPACE_CARD_PADDING)
        .alignItems(HorizontalAlign.Start)
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_CARD_RADIUS)
        .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: SPACE_SECTION })

        // ==================== 2. 路线规划模式 ====================
        // 仅在登录后出现：未登录时先让用户看清"我是谁、能做什么"，
        // 不拿一整块偏好设置挡住登录入口。
        if (this.hwAccountLoggedIn) {
          Column() {
            this.SectionTitle({ title: '路线规划模式', trailing: this.currentModeLabel() })

            Text('三种模式都要求路线避开在拍点位，区别只在"离点位有多远"。切换后当前路线立即重算。')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_SECONDARY)
              .margin({ top: 8 })
              .width('100%')

            // 三档做成竖排条目：每行 标题 + 距离胶囊 + 一句说明，
            // 选中项才展开详细描述。比原来"每档一张带边框的大块"紧凑一半。
            Column() {
              ForEach(ROUTE_MODE_SPECS, (spec: RouteModeSpec, index: number) => {
                Column() {
                  Row() {
                    // 单选框：选中实心圆点，未选中空心圆环
                    Stack() {
                      Circle()
                        .width(18)
                        .height(18)
                        .fill(Color.Transparent)
                        .stroke(spec.value === this.routePlanMode ? COLOR_ACCENT : COLOR_TEXT_MUTED)
                        .strokeWidth(1.5)
                      if (spec.value === this.routePlanMode) {
                        Circle()
                          .width(9)
                          .height(9)
                          .fill(COLOR_ACCENT)
                      }
                    }
                    .width(18)
                    .height(18)

                    Text(spec.label)
                      .fontSize(TEXT_BODY)
                      .fontColor(spec.value === this.routePlanMode ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)
                      .fontWeight(spec.value === this.routePlanMode ? FontWeight.Bold : FontWeight.Normal)
                      .margin({ left: 10 })

                    Blank()

                    this.ModeDistanceChip('≥' + spec.minClearM + 'm', spec.value === this.routePlanMode)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Text(spec.summary)
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .margin({ top: 4, left: 28 })
                    .width('100%')

                  // 选中档才展开长说明，未选中不占高度
                  if (spec.value === this.routePlanMode) {
                    Text(spec.detail)
                      .fontSize(TEXT_CAPTION_SMALL)
                      .fontColor(COLOR_TEXT_MUTED)
                      .margin({ top: 8, left: 28 })
                      .width('100%')
                      .lineHeight(19)
                  }
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
                .padding({ top: 12, bottom: 12 })
                .onClick(() => {
                  this.selectMode(spec.value)
                })
                .border(index < ROUTE_MODE_SPECS.length - 1 ? {
                  width: { bottom: 1 },
                  color: COLOR_DIVIDER
                } : {
                  width: { bottom: 0 },
                  color: Color.Transparent
                })
              }, (spec: RouteModeSpec) => spec.value)
            }
            .width('100%')
            .margin({ top: 6 })
          }
          .width(CARD_WIDTH)
          .padding(SPACE_CARD_PADDING)
          .alignItems(HorizontalAlign.Start)
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_CARD_RADIUS)
          .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: SPACE_SECTION })
        }

        // ==================== 3. 管理员模式 ====================
        // 同样仅在登录后出现：管理员口令是给"本人设备"用的提权开关，
        // 未登录时先把登录做完，不给未验证身份的人一个口令输入框去试。
        if (this.hwAccountLoggedIn) {
          Column() {
            this.SectionTitle({ title: '管理员模式', trailing: this.isAdmin() ? '已开启' : '未开启' })

            Text('开启后地图页显示"加标记、短信解析、编辑与删除标记点"等管理入口，普通用户不可见。')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_SECONDARY)
              .margin({ top: 8 })
              .width('100%')

            if (!this.isAdmin()) {
              if (!this.adminInputVisible) {
                this.GhostButton('开启管理员模式', COLOR_ACCENT, (): void => {
                  this.adminPassword = ''
                  this.adminError = ''
                  this.adminInputVisible = true
                  // 展开后卡片多出一行输入框 + 一行按钮，卡片底部会被视口切掉，
                  // 滚到底让「验证并开启」直接可见，不用用户自己蹭。
                  this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
                    this.pageScroller.scrollEdge(Edge.Bottom)
                  })
                })
              } else {
                  TextInput({ text: this.adminPassword, placeholder: '请输入管理员口令' })
                  .type(InputType.Password)
                  .onChange((value: string) => {
                    this.adminPassword = value
                  })
                  .fontSize(TEXT_CAPTION)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  // 深色卡上主题默认占位符几乎看不见，显式压暗一档
                  .placeholderColor(COLOR_TEXT_MUTED)
                  // 展开即聚焦；键盘 Done 直接提交，不必去够按钮
                  .defaultFocus(true)
                  .enterKeyType(EnterKeyType.Done)
                  .onSubmit(() => {
                    this.verifyAdminPassword()
                  })
                  .height(40)
                  .backgroundColor(COLOR_BUTTON_BACKGROUND)
                  .borderRadius(SIZE_BUTTON_RADIUS)
                  .margin({ top: 12 })

                // 口令框展开后卡片高度骤增，键盘一压键盘，这行按钮会被压成 0 高直接消失。
                // 固定行高 + flexShrink(0)，保证「验证并开启」永远点得到。
                Row({ space: 10 }) {
                  this.GhostButton('取消', COLOR_TEXT_SECONDARY, (): void => {
                    this.adminInputVisible = false
                    this.adminPassword = ''
                    this.adminError = ''
                  })
                  Button('验证并开启')
                    .fontSize(TEXT_BUTTON)
                    .fontColor(COLOR_TEXT_PRIMARY)
                    .height(36)
                    .layoutWeight(1)
                    .flexShrink(0)
                    .backgroundColor(COLOR_ACCENT)
                    .borderRadius(SIZE_BUTTON_RADIUS)
                    .onClick(() => {
                      this.verifyAdminPassword()
                    })
                }
                .width('100%')
                .height(36)
                .flexShrink(0)
                .margin({ top: 10 })

                if (this.adminError !== '') {
                  Text(this.adminError)
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(COLOR_STATUS_ERROR)
                    .margin({ top: 8 })
                }
              }
            } else {
              this.GhostButton('退出管理员模式', COLOR_STATUS_ERROR, (): void => {
                roleService.exitAdmin()
              })
            }
          }
          .width(CARD_WIDTH)
          .padding(SPACE_CARD_PADDING)
          .alignItems(HorizontalAlign.Start)
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_CARD_RADIUS)
          .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: SPACE_SECTION })
        }

        // ==================== 4. 设置入口 ====================
        // 「我的」页只放一个入口，四个设置项收进独立的「设置」页：
        // 信息说明 / 意见反馈 / 隐私政策 / 关于我们 都是"一年点一次"的内容，
        // 平铺在这里会跟上面的身份、偏好抢注意力，还让页面变得很长。
        Column() {
          SettingItem({
            title: '设置',
            description: '信息说明、意见反馈、隐私政策、关于我们',
            onItemClick: (): void => {
              this.openSettingsMenu()
            }
          })
        }
        .width(CARD_WIDTH)
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_CARD_RADIUS)
        .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: SPACE_SECTION })

        // ==================== 5. 退出登录（页面最底部） ====================
        // 破坏性操作放到最后，和上面的身份基本信息拉开距离，避免误触；
        // 只在已登录时出现，未登录时页面到「设置」为止。
        //
        // 尺寸跟上面的卡片对齐：同为 CARD_WIDTH、同圆角、同高 48，
        // 文字水平居中。原来是一个贴着内容宽度的小按钮被 Blank 夹在中间，
        // 宽度只有百来 vp，和上下两张通栏卡片对不上，看着像没做完的一块。
        if (this.hwAccountLoggedIn) {
          Text('退出登录')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_STATUS_ERROR)
            .height(48)
            .width(CARD_WIDTH)
            .textAlign(TextAlign.Center)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: 24 })
            .onClick((): void => {
              this.logoutHuaweiAccount()
            })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      // 内容列底部留白。
      // 【为什么列上留、不靠最后一张卡片的 margin】未登录时页面到「设置」
      // 为止，那张卡片只有 SPACE_SECTION 的间距，滚动到底会紧贴导航栏上沿，
      // 看着像被切了一半；已登录时「退出登录」卡片自带 bottom 24，也不会被
      // 这里重复撑高多少。统一在列上留一段，两种情况都能拉开距离。
      .padding({ bottom: 16 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    // 始终带阻尼回弹：内容不满一屏时也能拉动，满屏时是正常惯性滚动
    .edgeEffect(EdgeEffect.Spring)
  }
}
