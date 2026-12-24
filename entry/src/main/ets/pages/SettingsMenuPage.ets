/**
 * 京行 - 设置页
 *
 * 应用卡与显示设置常驻，其余入口按配置分组展示。
 * 进京证授权管理单独成组：退出前确认，关闭自动续办并清除本机凭证与固定行程。
 *
 * 【隐私政策也是本地正文】与用户协议共用 SettingPage，不再依赖 AGC 协议服务，
 * 也不再走 WebView——离线可看，改条款改代码即可。
 */

import { bundleManager, common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import {
  REMOTE_CONFIG_VERSION_KEY,
  RemoteAppConfig,
  remoteConfigService
} from '../services/RemoteConfigService'
import { SETTING_ENTRIES, SettingEntry } from '../config/Settings'
import { FixedConfig } from '../config/FixedConfig'
import { cameraDataUpdater, CameraUpdateResult, describeAddedPoints } from '../services/CameraDataUpdater'
import { HdsNavigation, HdsNavigationTitleMode } from '@kit.UIDesignKit'
import { SettingItem } from '../components/SettingItem'
import { bjzSessionService, BjzSessionState } from '../services/BjzSessionService'
import { fontScaleService } from '../services/FontScaleService'
import { usageAnalytics, UsageAction } from '../services/UsageAnalytics'
import { bjzRenewService } from '../services/BjzRenewService'
import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  HDS_GLASS_TITLE_BAR_STYLE,
  SIZE_BOTTOM_GESTURE_SAFE_AREA,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_HDS_MINI_TITLE_BAR,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  SPACE_SECTION,
  TEXT_BODY,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

const TAG: string = 'SettingsMenuPage'
const DOMAIN: number = 0x0800

/** 分组定义：组内按 key 取 SETTING_ENTRIES 里的条目 */
interface SettingGroup {
  heading: string
  keys: string[]
}

/** 解析后的分组：entries 已剔掉配置缺失的 key，空组不会出现在页面上 */
interface ResolvedGroup {
  heading: string
  entries: SettingEntry[]
}

const SETTING_GROUPS: SettingGroup[] = [
  { heading: '数据', keys: ['checkupdate'] },
  { heading: '支持', keys: ['feedback', 'reward'] },
  { heading: '关于', keys: ['about', 'agreement', 'privacy'] }
]

/** 分割线左缩进：与标题文字左缘对齐（行内边距 14 + 徽章 34 + 间距 12） */
const DIVIDER_INDENT: number = 60

/**
 * 把更新器的内部原因翻成用户能看懂的一句话。
 * 有新增点位时点名列出——"已更新"三个字等于什么都没说，
 * 用户真正想知道的是"这次多了哪几个"。
 */
function updateMessage(result: CameraUpdateResult): string {
  if (result.updated) {
    const added: string = describeAddedPoints(result)
    return added.length > 0 ? '点位已更新：' + added : '已更新到最新点位数据'
  }
  const reason: string = result.reason
  if (reason === '已是最新版本') {
    return '已是最新点位数据'
  }
  if (reason === '数据服务地址未配置') {
    return '当前版本未配置数据服务'
  }
  if (reason === '拉取版本清单失败' || reason === '下载数据失败') {
    return '网络不可用，请稍后重试'
  }
  if (reason === '写入失败') {
    return '保存失败，请检查存储空间'
  }
  if (reason === '大小校验失败' || reason === '摘要校验失败'
    || reason === '条数校验失败' || reason === '数据解析失败') {
    return '数据校验未通过，请稍后重试'
  }
  return '检查完成，暂无可用的新数据'
}

@Entry
@Component
struct SettingsMenuPage {
  @State private largeFont: boolean = fontScaleService.enabled

  private changeFont(enabled: boolean): void {
    if (enabled === this.largeFont) {
      return
    }
    this.largeFont = enabled
    if (!fontScaleService.setEnabled(enabled)) {
      this.largeFont = fontScaleService.enabled
      this.toast('字号设置失败，请重试')
    } else if (enabled) {
      usageAnalytics.record(UsageAction.LARGE_FONT)
    }
  }

  @Builder
  DisplaySettings() {
    Text('显示')
      .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_MUTED).letterSpacing(1)
      .width('100%').padding({ left: 4 }).margin({ bottom: 8 })
    Row({ space: 12 }) {
      Text('Aa')
        .fontSize('18vp').fontWeight(FontWeight.Medium).fontColor(COLOR_ACCENT)
        .width(SIZE_ICON_TOUCH).height(SIZE_ICON_TOUCH).textAlign(TextAlign.Center)
        .backgroundColor(COLOR_ACCENT_FILL).borderRadius(SIZE_BUTTON_RADIUS)
      Text('大字体模式')
        .fontSize(TEXT_BODY).fontColor(COLOR_TEXT_PRIMARY).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.largeFont })
        .accessibilityText('大字体模式')
        .selectedColor(COLOR_ACCENT)
        .onChange((enabled: boolean): void => { this.changeFont(enabled) })
    }
    .width('100%').padding({ left: 14, right: 12, top: 8, bottom: 8 })
    .backgroundColor(COLOR_CARD_BACKGROUND).borderRadius(SIZE_CARD_RADIUS)
    .margin({ bottom: SPACE_SECTION })
    .onClick((): void => { this.changeFont(!this.largeFont) })
  }

  /** 解析后的分组缓存，随远程配置版本变化重建 */
  private groupCache: ResolvedGroup[] = []
  private groupCacheVersion: number = -1
  /** 手动检查进行中，防止连点重复请求 */
  private checking: boolean = false
  /** 版本号（只显示 versionName） */
  @State private versionText: string = ''
  @StorageProp('bjzSessionState') private permitSessionState: string = BjzSessionState.NONE
  @StorageProp('bjzServicesReady') private permitServicesReady: boolean = false
  @State private clearingPermit: boolean = false
  @State private permitClearFailed: boolean = false

  private confirmRevokePermit(): void {
    if (this.clearingPermit || !this.permitServicesReady) {
      return
    }
    this.getUIContext().getPromptAction().showDialog({
      title: '退出进京证授权？',
      message: '将关闭自动续办，清除本机登录凭证与固定行程。已提交的申请和已办理的证件不受影响。申请待核实记录会保留，避免重复提交。',
      buttons: [
        { text: '取消', color: COLOR_TEXT_SECONDARY },
        { text: '退出授权', color: COLOR_ACCENT }
      ]
    }).then((result): void => {
      if (result.index === 1) {
        this.revokePermitAuthorization()
      }
    }).catch((): void => { this.toast('暂时无法打开确认窗口，请重试') })
  }

  private async revokePermitAuthorization(): Promise<void> {
    if (this.clearingPermit || !this.permitServicesReady) {
      return
    }
    this.clearingPermit = true
    try {
      const cleared = await Promise.all([bjzSessionService.clear(), bjzRenewService.resetAuthorization(false)])
      this.permitClearFailed = !cleared[0] || !cleared[1]
      this.toast(this.permitClearFailed ? '清除未完成，请重试' : '已退出进京证授权，凭证和固定行程已清除')
    } catch (err) {
      this.permitClearFailed = true
      this.toast('清除未完成，请重试')
    } finally {
      this.clearingPermit = false
    }
  }

  @StorageProp(REMOTE_CONFIG_VERSION_KEY)
  private remoteConfigVersion: number = 0

  private appCfg(): RemoteAppConfig {
    // 应用信息已挪到编译期常量（见 FixedConfig），不再随远程配置变化
    return {
      displayName: FixedConfig.APP_NAME,
      tagline: FixedConfig.APP_TAGLINE,
      copyrightYear: FixedConfig.COPYRIGHT_YEAR,
      icpLicense: FixedConfig.ICP_LICENSE,
      icpLicenseUrl: FixedConfig.ICP_LICENSE_URL
    }
  }

  aboutToAppear(): void {
    this.loadVersion()
  }

  /** 读取版本名；失败留空，应用卡右侧不显示版本（宁缺勿错）
   * 异步读：getBundleInfoForSelfSync 是主线程同步 IPC，不该挡在页面首帧前 */
  private loadVersion(): void {
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      .then((info: bundleManager.BundleInfo) => {
        this.versionText = info.versionName
      })
      .catch((err: BusinessError) => {
        hilog.error(DOMAIN, TAG, 'read bundle version failed: %{public}s', String(err.code))
      })
  }

  /** 进入具体设置项 */
  private openDetail(entry: SettingEntry): void {
    // 检查更新是一次动作，没有内容页
    if (entry.key === 'checkupdate') {
      this.checkDataUpdate()
      return
    }

    // 反馈与交流是表单 + 群入口，不是纯文字容器
    if (entry.key === 'feedback') {
      this.push('pages/FeedbackPage')
      return
    }

    if (entry.key === 'reward') {
      this.push('pages/RewardPage')
      return
    }

    // 关于我们 / 用户协议共用通用文字容器
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/SettingPage',
      params: {
        key: entry.key,
        title: entry.pageTitle,
        sections: entry.sections,
        footer: entry.footer
      }
    }).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'open detail failed: %{public}s', JSON.stringify(err))
    })
  }

  private push(url: string): void {
    this.getUIContext().getRouter().pushUrl({ url: url })
      .catch((err: BusinessError) => {
        hilog.error(DOMAIN, TAG, 'push %{public}s failed: %{public}s', url, JSON.stringify(err))
      })
  }

  /**
   * 手动触发一次点位数据检查。
   *
   * force 语义由 cameraDataUpdater.check() 内部决定：日常靠每天首次启动自动检查，
   * 这一项给刚订正完想立刻看效果、以及排查更新链路时用。
   * 换成新数据后写 cameraDataVersion，与 Index 的自动检查走同一条重画信号。
   */
  private checkDataUpdate(): void {
    if (this.checking) {
      return
    }
    this.checking = true
    this.toast('正在检查…')
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    remoteConfigService.init(ctx)
      .then((): Promise<boolean> => remoteConfigService.refresh(true))
      .catch((): boolean => false)
      .then((): Promise<CameraUpdateResult> => {
        cameraDataUpdater.init(ctx)
        return cameraDataUpdater.check()
      })
      .then((result: CameraUpdateResult): void => {
        this.checking = false
        if (result.updated) {
          AppStorage.setOrCreate('cameraDataVersion', result.version)
        }
        hilog.info(DOMAIN, TAG, 'manual check: updated=%{public}s reason=%{public}s',
          String(result.updated), result.reason)
        this.toast(updateMessage(result))
      })
      .catch((err: Object): void => {
        this.checking = false
        hilog.error(DOMAIN, TAG, 'manual check failed: %{public}s', String(err))
        this.toast('检查失败，请稍后重试')
      })
  }

  private toast(message: string): void {
    // showToast 声明了异常，弹窗失败不该影响检查结果
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2200 })
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'toast failed: %{public}s', String(err))
    }
  }

  /** 点备案号跳工信部备案查询 */
  private openIcp(): void {
    const context: common.UIAbilityContext | undefined =
      this.getUIContext().getHostContext() as common.UIAbilityContext
    if (context === undefined) {
      return
    }
    context.openLink(this.appCfg().icpLicenseUrl).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'open icp link failed: %{public}s', JSON.stringify(err))
    })
  }

  /** 按 key 取设置项配置，找不到时跳过该行（不渲染空白项） */
  private entryOf(key: string): SettingEntry | undefined {
    return SETTING_ENTRIES.find((item: SettingEntry) => item.key === key)
  }

  /** 分组内的有效条目（找不到配置的 key 直接跳过） */
  private groupEntries(group: SettingGroup): SettingEntry[] {
    const result: SettingEntry[] = []
    for (let i = 0; i < group.keys.length; i++) {
      if (group.keys[i] === 'reward' && !remoteConfigService.isRewardEnabled()) {
        continue
      }
      const entry: SettingEntry | undefined = this.entryOf(group.keys[i])
      if (entry !== undefined) {
        result.push(entry)
      }
    }
    return result
  }

  /**
   * 一次性解析出要渲染的分组（空组剔除）。
   * 配置是静态的，解析结果只取决于 SETTING_GROUPS，缓存到字段上即可，
   * 不在 build 里反复 find 建临时数组。
   */
  private resolvedGroups(): ResolvedGroup[] {
    if (this.groupCacheVersion === this.remoteConfigVersion) {
      return this.groupCache
    }
    const result: ResolvedGroup[] = []
    for (let i = 0; i < SETTING_GROUPS.length; i++) {
      const group: SettingGroup = SETTING_GROUPS[i]
      const entries: SettingEntry[] = this.groupEntries(group)
      if (entries.length > 0) {
        result.push({ heading: group.heading, entries: entries })
      }
    }
    this.groupCache = result
    this.groupCacheVersion = this.remoteConfigVersion
    return result
  }

  /** 应用卡：图标块 + 名称 + 一句话定位 + 版本 */
  @Builder
  AppCard() {
    Row() {
      Row() {
        Text(this.appCfg().displayName.substring(0, 1))
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
      }
      .width(56)
      .height(56)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .backgroundColor(COLOR_ACCENT)
      .borderRadius(16)

      Column() {
        Text(this.appCfg().displayName)
          .fontSize(19)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT_PRIMARY)

        Text(this.appCfg().tagline)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_SECONDARY)
          .margin({ top: 4 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 14 })

      if (this.versionText.length > 0) {
        Text('v' + this.versionText)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding(SPACE_PAGE_PADDING)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ bottom: SPACE_SECTION })
  }


  private pageInfos: NavPathStack = new NavPathStack()
  private pageScroller: Scroller = new Scroller()

  build() {
    HdsNavigation(this.pageInfos) {
      Column() {

        Scroll(this.pageScroller) {
          Column() {
            this.AppCard()
            this.DisplaySettings()

            // 分组渲染：小标题 + 一张卡片。分组数据在 resolvedGroups 里一次算好。
            ForEach(this.resolvedGroups(), (group: ResolvedGroup) => {
              Text(group.heading)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_MUTED)
                .letterSpacing(1)
                .width('100%')
                .padding({ left: 4 })
                .margin({ bottom: 8 })

              Column() {
                ForEach(group.entries, (entry: SettingEntry, index: number) => {
                  Column() {
                    SettingItem({
                      title: entry.title,
                      icon: entry.icon,
                      onItemClick: () => {
                        this.openDetail(entry)
                      }
                    })
                    if (index < group.entries.length - 1) {
                      Divider()
                        .strokeWidth(1)
                        .color(COLOR_DIVIDER)
                        .margin({ left: DIVIDER_INDENT })
                    }
                  }
                  .width('100%')
                }, (entry: SettingEntry) => entry.key)
              }
              .width('100%')
              .backgroundColor(COLOR_CARD_BACKGROUND)
              .borderRadius(SIZE_CARD_RADIUS)
              .margin({ bottom: SPACE_SECTION })
            }, (group: ResolvedGroup) => group.heading)

            if (this.permitSessionState !== BjzSessionState.NONE || this.permitClearFailed || this.clearingPermit) {
              Text('进京证授权')
                .fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_TEXT_MUTED)
                .width('100%').padding({ left: 4 }).margin({ bottom: 8 })
              Column() {
                SettingItem({
                  title: this.clearingPermit ? '正在清除…' : (this.permitClearFailed ? '重试清除进京证授权' : '退出进京证授权'),
                  description: '关闭自动续办，清除本机凭证和固定行程',
                  icon: $r('sys.symbol.car'),
                  onItemClick: (): void => { this.confirmRevokePermit() }
                })
              }.width('100%').backgroundColor(COLOR_CARD_BACKGROUND).borderRadius(SIZE_CARD_RADIUS)
              .enabled(this.permitServicesReady && !this.clearingPermit).margin({ bottom: SPACE_SECTION })
            }

            // 页脚：备案号（未取得时不渲染）+ 版权
            Column() {
              if (this.appCfg().icpLicense.length > 0) {
                // 备案号可点（跳工信部备案系统），热区按 40vp 下限给，
                // 不能让一行 11fp 的文字充当点击目标
                Text(this.appCfg().icpLicense)
                  .fontSize(TEXT_CAPTION_SMALL - 1)
                  .fontColor(COLOR_TEXT_MUTED)
                  .height(SIZE_ICON_TOUCH)
                  .textAlign(TextAlign.Center)
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                  .onClick(() => {
                    this.openIcp()
                  })
              }

              Text('© ' + this.appCfg().copyrightYear + ' ' + this.appCfg().displayName)
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
            .margin({ top: 4, bottom: 24 })
          }
          .width('100%')
          .padding({
            left: SPACE_PAGE_PADDING,
            right: SPACE_PAGE_PADDING,
            top: SIZE_HDS_MINI_TITLE_BAR + 8,
            bottom: SIZE_BOTTOM_GESTURE_SAFE_AREA
          })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      .backgroundColor(COLOR_PAGE_BACKGROUND)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .titleBar({
      style: HDS_GLASS_TITLE_BAR_STYLE,
      content: {
        title: { mainTitle: '设置' },
        backIcon: {
          label: '返回',
          action: (): void => {
            this.getUIContext().getRouter().back()
          }
        }
      },
      avoidLayoutSafeArea: false
    })
    .titleMode(HdsNavigationTitleMode.MINI)
    .bindToScrollable([this.pageScroller])
    .backgroundColor(COLOR_PAGE_BACKGROUND)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.BOTTOM])
  }
}
