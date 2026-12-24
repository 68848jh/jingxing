/**
 * 京行 - 我的
 *
 * 【视觉层级】页面按"我是谁 → 我有什么特权 → 我怎么用 → 其他"排序：
 *   1. 身份卡（头像 + 名称 + 身份标签 + 登录操作）        —— 一眼看清当前是谁
 *   2. 路线规划模式（三档单选，仅登录后出现）            —— 唯一一个"经常要调"的偏好
 *   3. 设置（单个入口，各项内容在 SettingsMenuPage 里逐级展开）
 *
 * 四块内容原来是四张同权重的大卡片竖着堆，卡片一样大、标题一样重，
 * 用户分不清哪块是"看状态"、哪块是"点操作"，也找不到要调的东西在哪。
 * 现在身份卡最重（头像大字），偏好项用分段控件压缩高度，
 * 设置列表整体收进独立菜单页，这里只留一行入口。
 *
 * 点位订正、实景图维护已全部移到云端后台，应用内不再有管理员模式。
 */

import { LoginWithHuaweiIDButton, loginComponentManager } from '@kit.AccountKit'
import { common } from '@kit.AbilityKit'
import { BusinessError, pasteboard } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { PageHeader } from '../components/PageHeader'
import { usageAnalytics, UsageAction } from '../services/UsageAnalytics'
import { SettingItem } from '../components/SettingItem'
import { REMOTE_CONFIG_VERSION_KEY, remoteConfigService } from '../services/RemoteConfigService'
import {
  describeHuaweiAuthError,
  huaweiAccountService,
  HuaweiAuthErrorCode,
  loginTipForMinePage,
  ProfileOutcome,
  SilentLoginOutcome,
  SilentLoginResult,
  STORAGE_KEY_LOGIN_TIP
} from '../services/HuaweiAccountService'
import { accountTagOf, avatarColorOf, avatarInitial } from '../utils/IdentityAvatar'
import { findSettingEntry, SettingEntry } from '../config/Settings'
import {
  MODE_AGGRESSIVE,
  MODE_NORMAL,
  MODE_SAFE,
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
  COLOR_STATUS_WARNING,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_AVATAR,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_FLOATING_NAV_RESERVED,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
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

/**
 * 路线模式分段控件的高度（vp）。
 * 三行内容（定位词 11 + 档位名 13 + 距离 11）加行距约 52，取 56 留出上下呼吸，
 * 也比卡片里其它 32vp 高的按钮高一档，点按不容易误触相邻档位。
 */
const MODE_TAB_HEIGHT: number = 56

/** 《华为账号用户认证协议》官方统一协议页：浅色/深色模式各一个链接（官方要求深色模式跳 bgmode=black 变体） */
const HUAWEI_AUTH_AGREEMENT_URL_LIGHT: string =
  'https://privacy.consumer.huawei.com/legal/id/authentication-terms.htm?code=CN&language=zh-CN'
const HUAWEI_AUTH_AGREEMENT_URL_DARK: string =
  'https://privacy.consumer.huawei.com/legal/id/authentication-terms.htm?code=CN&language=zh-CN&bgmode=black'

/** SectionTitle 参数（对象字面量形式，见 Builder 注释） */
interface SectionTitleParams {
  title: string
  trailing: string
}

@Component
export struct MinePage {
  /** 当前角色（RoleService 经 AppStorage 广播，设置页/地图页全局联动） */
  /** 当前路线规划模式（RoutePlanModeService 经 AppStorage 广播，地图页立即按新模式重算） */
  @StorageProp('routePlanMode') routePlanMode: string = MODE_NORMAL
  /** 华为账号登录状态（HuaweiAccountService 经 AppStorage 广播） */
  @StorageProp('hwAccountLoggedIn') hwAccountLoggedIn: boolean = false

  /**
   * 账号标识与资料。
   * 键名与 services/HuaweiAccountService 的 STORAGE_KEY_* 常量一一对应，
   * @StorageProp 只接受字符串字面量，所以这里不能直接引用常量——改名时两边一起改。
   */
  @StorageProp('hwAccountUnionId') hwUnionId: string = ''
  @StorageProp('hwAccountNickName') hwNickName: string = ''
  @StorageProp('hwAccountAvatarUrl') hwAvatarUrl: string = ''
  /** 进京证会话状态（none/active/expired，BjzSessionService 广播）：入口描述随它变 */
  @StorageProp('bjzSessionState') bjzSessionState: string = 'none'
  @StorageProp(REMOTE_CONFIG_VERSION_KEY)
  @Watch('onRemoteConfigChanged')
  remoteConfigVersion: number = 0
  /** 是否展示进京证菜单（受远程配置 permit.enabled 与版本区间控制） */
  @State private permitMenuVisible: boolean = remoteConfigService.isPermitEnabled()

  /** 头像网络加载失败：回退到色块头像，不显示破图 */
  @State private avatarLoadFailed: boolean = false
  /** 路线规划模式卡是否展开（默认收起，只显示当前档位） */
  @State private modeExpanded: boolean = false

  /** 「完善头像昵称」授权进行中，防连点 */
  @State private profileLoading: boolean = false
  /**
   * 别处拦下来的"需要登录"提示（未登录时点路线规划/导航会写进来）。
   * 用常驻卡片而不是 toast：提示要指向"在这里登录"，必须活到用户看到按钮。
   *
   * 【@StorageProp + 显式清除，不用 @StorageLink】本页只是这个槽位的消费者，
   * 不该有能力把它写回全局；清除动作走 clearLoginTip()，由"看到并处理过"触发。
   */
  @StorageProp('loginRequiredTip')
  @Watch('onLoginTipChanged')
  loginRequiredTip: string = ''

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

  aboutToAppear(): void {
    this.permitMenuVisible = remoteConfigService.isPermitEnabled()
  }

  private onRemoteConfigChanged(): void {
    this.permitMenuVisible = remoteConfigService.isPermitEnabled()
  }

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
    // 【回调给了空 credential 也要拦住】此前只在 unionID 为空时提示"凭证为空"，
    // 而 saveLoginCredential 会把空串判为失败——但界面已经切到"已登录"的样子
    // （登录态广播在 saveLoginCredential 成功分支里，理论上不会），
    // 这里显式判空是为了让失败原因明确，而不是让用户看到一句笼统的重试。
    if (credential === undefined || credential.unionID === undefined
      || credential.unionID.length === 0) {
      this.authLoginError = '未获取到华为账号身份，请确认本机已登录华为账号后重试'
      return
    }
    if (huaweiAccountService.saveLoginCredential(credential.unionID)) {
      // 登录态经 AppStorage 广播，卡片会自动切到"已登录"形态，错误提示顺手清掉
      this.authLoginError = ''
      this.silentLoginHint = ''
      this.silentLoginConfigBroken = false
      // 登录成功即消费"需要登录"提示：用户已经照做了，这条提示再留着就是噪音
      this.clearLoginTip()
      hilog.info(0x0001, 'MinePage', 'auth login succeeded')
    } else {
      this.authLoginError = '登录凭证为空，请重试'
    }
  }

  /**
   * 清掉跨页遗留的"需要登录"提示。
   *
   * 【为什么要显式清】这个槽位存在 AppStorage 里，用户看到提示、没登录就切走了，
   * 下次再进「我的」页时它还在——用户会以为又发生了一次拦截。
   * 所以清除时机是"用户已看到并作出选择"：登录成功、或主动关掉提示。
   */
  private clearLoginTip(): void {
    if (this.loginRequiredTip.length === 0) {
      return
    }
    AppStorage.setOrCreate<string>(STORAGE_KEY_LOGIN_TIP, '')
    hilog.info(0x0001, 'MinePage', 'login tip consumed')
  }

  /**
   * 提示刚写进来时把页面滚到顶部：用户多半是从地图/收藏页被送过来的，
   * 提示与登录按钮都在首屏，不滚一下他看到的可能是底部设置项。
   */
  private onLoginTipChanged(): void {
    if (this.loginRequiredTip.length === 0) {
      return
    }
    this.pageScroller.scrollEdge(Edge.Top)
    hilog.info(0x0001, 'MinePage', 'login tip shown')
  }

  /** 勾选/取消协议：必须同步给按钮控制器，否则点按钮会收到 1005300001 */
  private toggleAgreement(accepted: boolean): void {
    this.agreementAccepted = accepted
    this.authController.setAgreementStatus(accepted
      ? loginComponentManager.AgreementStatus.ACCEPTED
      : loginComponentManager.AgreementStatus.NOT_ACCEPTED)
  }

  /** 经系统跳转浏览器打开外部协议页 */
  private openExternalLink(url: string): void {
    const context: common.UIAbilityContext | undefined =
      this.getUIContext().getHostContext() as common.UIAbilityContext
    if (context === undefined) {
      return
    }
    context.openLink(url).catch((err: BusinessError) => {
      hilog.error(0x0001, 'MinePage', 'open external link failed: %{public}s', JSON.stringify(err))
    })
  }

  /** 打开《华为账号用户认证协议》官方协议页，按当前深浅色选对应变体 */
  private openHuaweiAuthAgreement(): void {
    const darkMode: boolean =
      this.getUIContext().getMediaQuery().matchMediaSync('(prefers-color-scheme: dark)').matches
    this.openExternalLink(darkMode ? HUAWEI_AUTH_AGREEMENT_URL_DARK : HUAWEI_AUTH_AGREEMENT_URL_LIGHT)
  }

  /** 打开应用内隐私政策页（本地正文，与用户协议共用 SettingPage） */
  private openPrivacyPolicy(): void {
    const entry: SettingEntry | undefined = findSettingEntry('privacy')
    if (entry === undefined) {
      return
    }
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/SettingPage',
      params: {
        key: entry.key,
        title: entry.pageTitle,
        sections: entry.sections,
        footer: entry.footer
      }
    }).catch((err: BusinessError) => {
      hilog.error(0x0001, 'MinePage', 'open privacy policy failed: %{public}s',
        JSON.stringify(err))
    })
  }

  /** 当前模式一句话说明（卡片右上角展示） */
  private currentModeLabel(): string {
    return routeModeSpec(this.routePlanMode).label
  }

  /**
   * 模式定位（左侧一列）：三档在"绕不绕远"这条轴上各站一头。
   * 单看"安全 / 常规 / 激进"三个词，用户分不出激进到底激进在哪，
   * 补一个定位词，竖排读下来就是一条从"宁可绕远"到"尽量照原路"的连续轴。
   */
  private modePosition(mode: string): string {
    if (mode === MODE_SAFE) {
      return '稳'
    }
    if (mode === MODE_AGGRESSIVE) {
      return '快'
    }
    return '衡'
  }

  /** 切换模式：Service 立即广播到 AppStorage，地图页 @StorageProp 收到后重算当前路线 */
  private selectMode(mode: string): void {
    if (mode === this.routePlanMode) {
      return
    }
    routePlanModeService.setMode(mode)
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
          this.silentLoginHint = '账号服务配置有误，登录暂不可用' + this.describeErrorDetail(outcome)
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

  /**
   * 头像文字：有昵称取首字，没有就返回空串（改为显示图标）。
   * 不再用"华"——那是华为的品牌字，不是用户形象，两个人看起来完全一样。
   */
  private initialText(): string {
    return this.hwAccountLoggedIn ? avatarInitial(this.hwNickName) : ''
  }

  /** 头像底色：由 unionID 派生，同一账号在任何设备都是同一个色 */
  private avatarColor(): string {
    return avatarColorOf(this.hwUnionId)
  }

  /**
   * 身份名称。
   * 有昵称就显示昵称（用户能确认"是我"），没昵称才退回"已登录"。
   * 未登录直说"未登录"，不叫"游客"——本应用没有游客身份这回事。
   */
  private userTitle(): string {
    if (!this.hwAccountLoggedIn) {
      return '未登录'
    }
    return this.hwNickName.length > 0 ? this.hwNickName : '已登录'
  }

  /**
   * 身份补充说明。
   *
   * 【为什么不再写"本机华为账号一键授权登录"】那句话是给第一次用的人解释
   * 授权机制的，但它长期占着副标题，用户每次进来都读一遍"我为什么叫这个名字"。
   * 现在副标题只说"这个账号能做什么"，机制说明放在登录按钮旁边（未登录时才出现）。
   */
  private userSubtitle(): string {
    if (this.hwAccountLoggedIn) {
      return '路线规划与收藏已开通'
    }
    return '登录后可使用路线规划与导航'
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2200 })
    } catch (err) {
      hilog.warn(0x0001, 'MinePage', 'toast failed: %{public}s', String(err))
    }
  }

  /**
   * 申请头像与昵称（scope = profile）。
   *
   * 会弹系统授权页，所以必须由用户点「完善资料」触发，不能自动跑。
   * 用户取消属正常交互，不提示失败；只有真出错才给一句原因。
   */
  private requestProfile(): void {
    if (this.profileLoading) {
      return
    }
    this.profileLoading = true
    huaweiAccountService.requestProfile()
      .then((outcome: ProfileOutcome): void => {
        this.profileLoading = false
        if (outcome.ok) {
          this.avatarLoadFailed = false
          this.toast('已更新头像与昵称')
          return
        }
        if (outcome.cancelled) {
          return
        }
        this.toast(outcome.message.length > 0 ? outcome.message : '未获得账号资料')
      })
      .catch((err: BusinessError): void => {
        this.profileLoading = false
        hilog.error(0x0001, 'MinePage', 'request profile failed: %{public}s', String(err.code))
        this.toast('授权失败，请稍后重试')
      })
  }

  /**
   * 长按头像复制账号标识（unionID 后 8 位）。
   *
   * 【为什么只给后 8 位】完整 unionID 又长又是内部标识，用户抄不下来，
   * 也不该出现在剪贴板里被随手粘贴到别处。后 8 位足够在一批反馈里认出是谁。
   */
  private copyAccountTag(): void {
    const tag: string = accountTagOf(this.hwUnionId)
    if (tag.length === 0) {
      return
    }
    try {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, tag)
      // 异步写剪贴板：setDataSync 是主线程同步 IPC，长按响应不该为它排队
      pasteboard.getSystemPasteboard().setData(data)
        .then(() => {
          this.toast('账号标识已复制：' + tag)
        })
        .catch((err: BusinessError) => {
          hilog.warn(0x0001, 'MinePage', 'copy account tag failed: %{public}s', String(err.code))
          this.toast('复制失败')
        })
    } catch (err) {
      hilog.warn(0x0001, 'MinePage', 'copy account tag create failed: %{public}s', String(err))
      this.toast('复制失败')
    }
  }

  /** 进入「设置」菜单页，具体设置项在菜单页里逐级展开 */
  private openSettingsMenu(): void {
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/SettingsMenuPage'
    }).catch((err: BusinessError) => {
      hilog.error(0x0001, 'MinePage', 'Failed to open settings menu: %{public}s', JSON.stringify(err))
    })
  }

  private openPermit(): void {
    if (!remoteConfigService.isPermitEnabled()) {
      return
    }
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/PermitApplyPage'
    }).then((): void => {
      usageAnalytics.record(UsageAction.PERMIT)
    }).catch((err: BusinessError) => {
      hilog.error(0x0001, 'MinePage', 'Failed to open permit page: %{public}s', JSON.stringify(err))
    })
  }

  /**
   * 头像：三态。
   *   1. 已登录 + 有头像 URL → 网络头像（加载失败自动回退到第 2 态）
   *   2. 已登录 + 无头像 → unionID 派生色块 + 昵称首字（没昵称则用人像图标）
   *   3. 未登录 → 描边空心头像，同时充当登录入口的视觉锚点
   *
   * 色块不是"真实头像"，但它能区分账号：同一账号在任何设备都是同一个颜色。
   * 长按复制账号标识，用户反馈时能指认"我是哪个账号"。
   */
  @Builder
  AvatarBadge() {
    Stack() {
      if (this.hwAccountLoggedIn && this.hwAvatarUrl.length > 0 && !this.avatarLoadFailed) {
        Image(this.hwAvatarUrl)
          .width(SIZE_AVATAR)
          .height(SIZE_AVATAR)
          .borderRadius(SIZE_AVATAR / 2)
          .objectFit(ImageFit.Cover)
          .draggable(false)
          .onError(() => {
            // 网络头像拉不到就退回色块：破图比没有头像更难看
            this.avatarLoadFailed = true
          })
      } else if (this.hwAccountLoggedIn) {
        Column() {
          if (this.initialText().length > 0) {
            Text(this.initialText())
              .fontSize(TEXT_BRAND_TITLE)
              .fontColor(Color.White)
              .fontWeight(FontWeight.Bold)
          } else {
            SymbolGlyph($r('sys.symbol.person_crop_circle_fill_1'))
              .fontSize(26)
              .fontColor([Color.White])
          }
        }
        .width(SIZE_AVATAR)
        .height(SIZE_AVATAR)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor(this.avatarColor())
        .borderRadius(SIZE_AVATAR / 2)
      } else {
        Column() {
          SymbolGlyph($r('sys.symbol.person_crop_circle_fill_1'))
            .fontSize(26)
            .fontColor([COLOR_TEXT_MUTED])
        }
        .width(SIZE_AVATAR)
        .height(SIZE_AVATAR)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor(Color.Transparent)
        .borderRadius(SIZE_AVATAR / 2)
        .border({ width: 1.5, color: COLOR_DIVIDER })
      }
    }
    .width(SIZE_AVATAR)
    .height(SIZE_AVATAR)
    // 长按时长取 500ms：《应用 UX 体验标准》2.1.3.2 规定长按接触时长应为 500ms
    //（400~650 可调）。之前写 600，虽然还在区间内，但自检工具按 500ms 标准去按，
    // 短了就不触发，"应用使用的典型手势时长合理"因此报警告。
    .gesture(LongPressGesture({ duration: 500 }).onAction(() => {
      this.copyAccountTag()
    }))
  }

  /**
   * 身份标签：一行小胶囊，比在标题栏里写"已登录/未登录"更好扫。
   * 未登录时不给标签——标题已经是"未登录"，再挂一个"游客"标签等于同一个信息说两遍。
   */
  @Builder
  IdentityBadge(label: string, color: ResourceColor, filled: boolean) {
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
   * 只有对象字面量形式的参数才能让 trailing 跟着状态一起变。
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

  /** 小号次要按钮 */
  @Builder
  GhostButton(label: string, color: ResourceColor, onTap: () => void) {
    Text(label)
      .fontSize(TEXT_BUTTON)
      .fontColor(color)
      // 可点按钮热区不得小于 40vp
      .height(SIZE_ICON_TOUCH)
      .padding({ left: 14, right: 14 })
      .textAlign(TextAlign.Center)
      .backgroundColor(COLOR_BUTTON_BACKGROUND)
      .borderRadius(SIZE_BUTTON_RADIUS)
      // 卡片内按钮都在"标题 + 说明"之下，统一留上间距；
      // 写在 Builder 里而不是逐个调用点补，省得有的地方补了有的地方忘。
      .margin({ top: 12 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(onTap)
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
            this.AvatarBadge()

            Column() {
              // 名称行：昵称 + 身份标签
              Row({ space: 8 }) {
                Text(this.userTitle())
                  .fontSize(TEXT_CARD_TITLE + 2)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)

                if (this.hwAccountLoggedIn) {
                  this.IdentityBadge('华为账号', COLOR_ACCENT, true)
                }
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              // 没拿到头像时才给「完善」入口：已有头像的用户不需要再看到这个按钮
              if (this.hwAccountLoggedIn && this.hwAvatarUrl.length === 0) {
                Text(this.profileLoading ? '授权中…' : '完善资料')
                  .fontSize(TEXT_NAV)
                  .fontColor(COLOR_ACCENT)
                  .padding({ left: 0, right: 6, top: 4, bottom: 4 })
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                  .onClick(() => {
                    this.requestProfile()
                  })
              }

              Text(this.userSubtitle())
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_SECONDARY)
                .margin({ top: 6 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            .margin({ left: SPACE_CARD_PADDING - 2 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          // 被别处拦下来的"需要登录"提示：紧贴登录入口上方，
          // 才不会出现"提示说去登录、按钮却在几屏之外"的情况。
          // 措辞走 loginTipForMinePage：别处那句"请先到我的页登录"在这一页是废话。
          // 带 ✕：用户可能只是路过看看，不给关闭入口这条提示就得一直挂到重新登录。
          if (!this.hwAccountLoggedIn && this.loginRequiredTip.length > 0) {
            Row() {
              Text(loginTipForMinePage(this.loginRequiredTip))
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_STATUS_WARNING)
                .layoutWeight(1)

              Text('✕')
                .fontSize(SIZE_ICON)
                .fontColor(COLOR_TEXT_MUTED)
                .width(SIZE_ICON_TOUCH)
                .height(SIZE_ICON_TOUCH)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.clearLoginTip()
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .padding({ left: 10, right: 4, top: 8, bottom: 8 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .margin({ top: 12 })
          }

          // 账号操作区：仅未登录时给华为账号登录一个入口。
          // 已登录时这里什么都不放：
          //   - "重新校验登录"（静默登录）是启动时自动跑的兜底能力，
          //     和主登录按钮并排只会让人犹豫"该点哪个"，两者拿到的是同一个 UnionID；
          //   - 不提供"退出登录"，原因见页面底部注释（退出等于没退）。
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
              // 【为什么自绘而不用 Checkbox】系统 Checkbox 的可点区域就是它自己的
              // 24vp 方框，外面包一层 40vp 容器改不了无障碍树里的 clickable 边界，
              // 上架检测仍按 24vp 判"点击热区不足"。这里自己画 24vp 圆框，
              // 热区交给外层 40vp 容器，视觉与原来的 Checkbox 一致。
              Row() {
                Row() {
                  if (this.agreementAccepted) {
                    // 字符 ✓ 的基线偏移会把它挤出 24vp 圆框（与 RoutePanel 同一教训），
                    // 用系统符号 checkmark，居中由容器保证
                    SymbolGlyph($r('sys.symbol.checkmark'))
                      .fontSize(12)
                      .fontWeight(FontWeight.Bold)
                      .fontColor([COLOR_TEXT_ON_COLOR])
                  }
                }
                .width(SIZE_ICON)
                .height(SIZE_ICON)
                .borderRadius(SIZE_ICON / 2)
                .border({
                  width: 1.5,
                  color: this.agreementAccepted ? COLOR_ACCENT : COLOR_DIVIDER
                })
                .backgroundColor(this.agreementAccepted ? COLOR_ACCENT : Color.Transparent)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                // 纯展示：点击由外层 40vp 容器接
                .hitTestBehavior(HitTestMode.None)
              }
              .width(SIZE_ICON_TOUCH)
              .height(SIZE_ICON_TOUCH)
              .justifyContent(FlexAlign.Center)
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.toggleAgreement(!this.agreementAccepted)
              })

              // 协议文案拆成 Span：两个书名号是可点链接，各自跳转对应协议页；
              // 其余文字点击等价于勾选/取消，避免"点链接变成打勾"的误导。
              Text() {
                Span('已阅读并同意')
                  .onClick(() => {
                    this.toggleAgreement(!this.agreementAccepted)
                  })
                Span('《华为账号用户认证协议》')
                  .fontColor(COLOR_ACCENT)
                  .onClick(() => {
                    this.openHuaweiAuthAgreement()
                  })
                Span('与')
                  .onClick(() => {
                    this.toggleAgreement(!this.agreementAccepted)
                  })
                Span('《京行隐私政策》')
                  .fontColor(COLOR_ACCENT)
                  .onClick(() => {
                    this.openPrivacyPolicy()
                  })
              }
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_SECONDARY)
                .margin({ left: 4 })
                // 文案块高度按热区下限给：书名号链接是行内片段，
                // 块高不足 40 会被判成"可点控件偏小"
                .height(SIZE_ICON_TOUCH)
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
            .margin({ top: 10 })

            // 【一键登录说明】必须写在按钮旁边，不能只藏在登录后的身份栏里：
            // 用户点下去之前就该知道"这一下会用哪个账号、会不会弹框"。
            // Account Kit 的语义是——本机华为账号已登录、且该账号之前授权过本应用，
            // 点击即返回凭证，系统不弹确认框；而且这份授权由系统按应用记着，
            // 卸载重装也不会让系统重新问一次。不写清这句，用户点完会怀疑登错了账号。
            Text('一键授权登录，不再弹确认框，本应用不获取账号密码；换账号请到系统设置。')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 8 })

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
          // 【为什么不再逐条写"模式在登录后""不拿密码"】副标题已经说了"登录后可使用
          // 路线规划与导航"，按钮旁的一行合并说明覆盖了授权机制与隐私底线；
          // 三四条灰字堆在卡片底部只会稀释真正要读的那一句。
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
            // 折叠头：整行可点（40vp 热区），右侧显示当前档位 + 箭头。
            // 收起时卡片只有一行，把位置让给更常看的进京证/设置入口。
            Row() {
              Rect()
                .width(3)
                .height(14)
                .fill(COLOR_ACCENT)
                .radius(2)
                .margin({ right: 8 })
              Text('路线规划模式')
                .fontSize(TEXT_CARD_TITLE)
                .fontWeight(FontWeight.Bold)
                .fontColor(COLOR_TEXT_PRIMARY)
              Blank()
              Text(this.currentModeLabel())
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_ACCENT)
              // 用系统符号而不是字符箭头：⌄ 字形基线与文字不一致，视觉上偏下
              SymbolGlyph($r(this.modeExpanded
                ? 'sys.symbol.chevron_up'
                : 'sys.symbol.chevron_down'))
                .fontSize(12)
                .fontColor([COLOR_TEXT_MUTED])
                .margin({ left: 6 })
            }
            .width('100%')
            .height(SIZE_ICON_TOUCH)
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
            .onClick(() => {
              this.modeExpanded = !this.modeExpanded
            })

            if (this.modeExpanded) {

              Text('三档都避开在拍点位，区别只在绕多远；切换后立即重算。')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_SECONDARY)
                .margin({ top: 8 })
                .width('100%')

              // 三档并排分段控件：同一屏里横向比较，比竖排三行"标题+说明"省一半高度，
              // 也不用读三遍几乎一样的句子。
              Row({ space: 6 }) {
                ForEach(ROUTE_MODE_SPECS, (spec: RouteModeSpec) => {
                  Column() {
                    // 档位定位词（稳 / 衡 / 快）：竖排读不出三档的关系，它负责把轴画出来
                    Text(this.modePosition(spec.value))
                      .fontSize(TEXT_NAV)
                      .fontColor(spec.value === this.routePlanMode ? COLOR_ACCENT : COLOR_TEXT_MUTED)
                      .opacity(spec.value === this.routePlanMode ? 0.9 : 0.7)

                    Text(spec.label)
                      .fontSize(TEXT_CAPTION)
                      .fontColor(spec.value === this.routePlanMode ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)
                      .fontWeight(spec.value === this.routePlanMode ? FontWeight.Bold : FontWeight.Normal)
                      .maxLines(1)
                      .margin({ top: 1 })

                    // 距离用"≈"：minClearM 是"愿意绕多远"的偏好而非失败门槛（见 Service 注释）
                    Text('≈' + spec.minClearM + 'm')
                      .fontSize(TEXT_NAV)
                      .fontColor(spec.value === this.routePlanMode ? COLOR_ACCENT : COLOR_TEXT_MUTED)
                      .maxLines(1)
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .height(MODE_TAB_HEIGHT)
                  .justifyContent(FlexAlign.Center)
                  .borderRadius(SIZE_BUTTON_RADIUS)
                  .backgroundColor(spec.value === this.routePlanMode ? COLOR_ACCENT_FILL : COLOR_BUTTON_BACKGROUND)
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                  .onClick(() => {
                    this.selectMode(spec.value)
                  })
                }, (spec: RouteModeSpec) => spec.value)
              }
              .width('100%')
              .margin({ top: 12 })

              // 选中档单独一段说明：竖排时它挂在条目底下，现在收到下面成一张"当前选择"卡，
              // 切换时内容原地换，用户不用来回扫三行找自己选中的是哪条。
              Column() {
                Text(routeModeSpec(this.routePlanMode).summary)
                  .fontSize(TEXT_CAPTION)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  .fontWeight(FontWeight.Medium)
                  .width('100%')

                // 详细说明沿用 spec.detail：讲清"会得到什么样的路线"，比自拟文案更准
                Text(routeModeSpec(this.routePlanMode).detail)
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .lineHeight(18)
                  .margin({ top: 4 })
                  .width('100%')
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .margin({ top: 10 })
              .borderRadius(SIZE_BUTTON_RADIUS - 2)
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
            }
          }
          .width(CARD_WIDTH)
          .padding(SPACE_CARD_PADDING)
          .alignItems(HorizontalAlign.Start)
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_CARD_RADIUS)
          .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: SPACE_SECTION })
        }

        // ==================== 4. 进京证 + 设置入口 ====================
        // 只放入口，内容都在各自的页面里：
        // 关于我们 / 隐私政策 / 意见反馈 / 诊断日志 都是"一年点一次"的内容，
        // 平铺在这里会跟上面的身份、偏好抢注意力，还让页面变得很长。
        //
        // 【进京证为什么和设置同卡】它同样是一年点几次的配置型入口，
        // 单独占一张卡会和身份卡抢权重；放设置页里又不对——设置页三组都是
        // "配置说明"，进京证是"授权 + 自动续办"，性质不同。
        Column() {
          if (this.permitMenuVisible) {
            SettingItem({
              title: '进京证',
              description: this.bjzSessionState === 'active'
                ? '已授权 · 六环外首次申请与自动续办'
                : '六环外首次申请与自动续办',
              icon: $r('sys.symbol.car'),
              onItemClick: (): void => {
                this.openPermit()
              }
            })

            Divider()
              .color(COLOR_DIVIDER)
              .margin({ left: 60 })
          }

          SettingItem({
            title: '设置',
            description: '显示、数据、反馈与关于',
            icon: $r('sys.symbol.gearshape'),
            onItemClick: (): void => {
              this.openSettingsMenu()
            }
          })
        }
        .width(CARD_WIDTH)
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_CARD_RADIUS)
        .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: SPACE_SECTION })

        // ==================== 5. 已删除「退出登录」 ====================
        // 【为什么不提供退出】身份来自本机华为账号，退出只清本地记录，
        // 下次启动 init() 会再问系统要当前账号，系统原样返回同一个 unionID，
        // 于是又变成已登录——按钮实际是个假动作，反而让用户以为"退不掉"。
        //
        // 【也不能改做成"切换账号"】forceLogin 只控制"未登录华为账号时是否弹登录页"，
        // 已登录状态下无论 true/false 都不会弹账号选择页，应用层无法切换
        // （见 HuaweiAccountService 里 forceLogin 的说明）。
        //
        // 换账号的正确路径在系统侧：设置 → 华为账号。页面底部的说明文案已指向那里，
        // 这里不再放任何看似能登出的入口。
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      // 内容列底部留白：让开悬浮液态玻璃导航栏，内容不满一屏或滚动到底时都能和胶囊拉开距离。
      .padding({ bottom: 16 + SIZE_FLOATING_NAV_RESERVED })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    // 始终带阻尼回弹：内容不满一屏时也能拉动，满屏时是正常惯性滚动。
    // alwaysEnabled 必须显式开：默认只在可滚动时才回弹，而"我的"页内容常常不满一屏。
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }
}
