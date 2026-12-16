/**
 * 京行 - 反馈与交流
 *
 * 【为什么合并】原来「意见反馈」和「交流」是两个并列入口，用户想反映问题
 * 得先判断"该走邮件还是走群"，两个入口点进去发现都能说事，只是渠道不同。
 * 现在一页两段：想写清楚的走表单（能带点位坐标、能附运行信息），
 * 想直接问的走群。分段切换，互不干扰。
 *
 * 【没有后端】表单不做"提交"，只把问题整理成结构化文本 → 复制到剪贴板 →
 * 尝试拉起邮件应用。应用本身不上传任何内容，只有用户在自己邮箱里点发送才离开手机。
 *
 * 两种进入方式：
 *   - 设置 → 反馈与交流：默认落在表单段，没有点位；
 *   - 点位卡底部「信息有误？反馈」：同样落在表单段，自动带入点位名称与坐标，
 *     用户不用手抄路名——这是反馈能被处理的前提。
 */

import { bundleManager, common, Want } from '@kit.AbilityKit'
import { BusinessError, deviceInfo, pasteboard } from '@kit.BasicServicesKit'
import {
  FeedbackPointContext,
  FeedbackType
} from '../config/FeedbackConfig'
import { WECHAT_GROUP_QR_READY } from '../config/CommunityConfig'
import {
  REMOTE_CONFIG_VERSION_KEY,
  RemoteCommunityConfig,
  RemoteFeedbackConfig,
  remoteConfigService
} from '../services/RemoteConfigService'
import { DIAG_SUMMARY_LINES } from '../config/DiagnosticConfig'
import { diagSnapshot } from '../utils/DiagnosticLog'
import { makeLogger } from '../utils/AppLog'
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit'
import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_BORDER_TEXT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  HDS_GLASS_TITLE_BAR_STYLE,
  SIZE_BOTTOM_GESTURE_SAFE_AREA,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_HDS_MINI_TITLE_BAR,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BUTTON,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

const log = makeLogger('FeedbackPage')

/** 二维码显示边长（vp） */
const QR_SIZE: number = 200

/** 顶部两个分段 */
interface FeedbackTab {
  key: string
  label: string
}

const TABS: FeedbackTab[] = [
  { key: 'feedback', label: '反馈问题' },
  { key: 'community', label: '加入交流群' }
]

/**
 * 把路由参数解析成点位上下文，形状不对就返回 null（按通用反馈处理）。
 *
 * 【为什么必须逐字段校验】路由参数在运行时是无类型的。从设置页进入时
 * 传过来的是设置项字段，直接 as 成 FeedbackPointContext 会让 lng / lat 是 undefined，
 * 渲染时 lng.toFixed(6) 抛 TypeError，整页闪退。
 * 校验放在页面里而不是只靠调用方：路由是公开入口，谁都能 push 上来。
 */
function parsePointContext(raw: object | undefined): FeedbackPointContext | null {
  if (raw === undefined || raw === null) {
    return null
  }
  const bag: Record<string, Object> = raw as Record<string, Object>
  const name: Object = bag.name
  const pointId: Object = bag.pointId
  const lng: Object = bag.lng
  const lat: Object = bag.lat
  const note: Object = bag.note

  // 名称和坐标是必须的：缺了就没法定位是哪个点位，宁可不带上下文
  if (typeof name !== 'string' || typeof lng !== 'number' || typeof lat !== 'number') {
    return null
  }
  if (!Number.isFinite(lng as number) || !Number.isFinite(lat as number)) {
    return null
  }

  return {
    name: name as string,
    pointId: typeof pointId === 'string' ? pointId as string : '',
    lng: lng as number,
    lat: lat as number,
    note: typeof note === 'string' ? note as string : ''
  }
}

@Entry
@Component
struct FeedbackPage {
  /** 当前分段：feedback / community */
  @State private tab: string = 'feedback'

  /** 选中的反馈类型 key，空串表示未选 */
  @State private selectedType: string = ''

  /** 问题描述 */
  @State private desc: string = ''

  /** 联系方式（选填） */
  @State private contact: string = ''

  /**
   * 是否附带版本、设备与运行记录。
   * 原来是"版本信息"和"诊断日志"两个开关——多数人分不清两者区别，
   * 只会在两个框之间犹豫。合并成一个，默认开，说明里讲清带的是什么。
   */
  @State private attachEnv: boolean = true

  /** 关联点位，null 表示通用反馈 */
  @State private point: FeedbackPointContext | null = null

  /** 复制群号后的提示 */
  @State private copiedHint: string = ''

  /** 发送中标志：防双击重入（复制是 await、拉邮件是异步 IPC，期间无视觉反馈） */
  private sending: boolean = false

  /** 版本与设备信息，页面打开时读一次 */
  private versionText: string = ''
  private deviceText: string = ''

  @StorageProp(REMOTE_CONFIG_VERSION_KEY)
  private remoteConfigVersion: number = 0

  private feedbackCfg(): RemoteFeedbackConfig {
    return remoteConfigService.get().feedback
  }

  private communityCfg(): RemoteCommunityConfig {
    return remoteConfigService.get().community
  }

  aboutToAppear(): void {
    this.point = parsePointContext(this.getUIContext().getRouter().getParams())
    this.loadEnvInfo()
  }

  /** 读取版本与设备信息；失败留空，附带信息里就不出现这一行（宁缺勿错） */
  private loadEnvInfo(): void {
    // 异步读：getBundleInfoForSelfSync 是主线程同步 IPC，不该挡在页面首帧前
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      .then((info: bundleManager.BundleInfo) => {
        this.versionText = info.versionName + '（' + info.versionCode + '）'
      })
      .catch((err: BusinessError) => {
        log.e('read bundle version failed: ' + err.code + ' ' + err.message)
      })
    try {
      this.deviceText = deviceInfo.productModel + ' / ' + deviceInfo.osFullName
    } catch (err) {
      const e = err as BusinessError
      log.e('read device info failed: ' + e.code + ' ' + e.message)
    }
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message, duration: 2200 })
  }

  /** 邮件主题：类型 + 路名，收件箱列表里就能看出是哪个点位 */
  private buildSubject(): string {
    const cfg: RemoteFeedbackConfig = this.feedbackCfg()
    const typeLabel: string = remoteConfigService.feedbackTypeLabel(this.selectedType)
    if (this.point !== null) {
      return cfg.subjectPrefix + ' ' + typeLabel + ' · ' + this.point.name
    }
    return cfg.subjectPrefix + ' ' + typeLabel
  }

  /**
   * 邮件正文。
   * 顺序是刻意的：点位名、ID、坐标放最前面，打开邮件第一屏就能看到
   * "是哪个点位、什么问题"，不用去地图里反查 ID 对应哪条路。
   */
  private buildBody(): string {
    const lines: string[] = []
    lines.push('反馈类型：' + remoteConfigService.feedbackTypeLabel(this.selectedType))

    if (this.point !== null) {
      lines.push('点位：' + this.point.name)
      lines.push('点位 ID：' + this.point.pointId)
      lines.push('坐标：' + this.point.lng.toFixed(6) + ', ' + this.point.lat.toFixed(6))
      if (this.point.note.length > 0) {
        lines.push('说明：' + this.point.note)
      }
    }

    lines.push('')
    lines.push('问题描述：')
    lines.push(this.desc.trim())

    if (this.contact.trim().length > 0) {
      lines.push('')
      lines.push('联系方式：')
      lines.push(this.contact.trim())
    }

    if (this.attachEnv) {
      lines.push('')
      lines.push('---')
      if (this.versionText.length > 0) {
        lines.push('应用版本：' + this.versionText)
      }
      if (this.deviceText.length > 0) {
        lines.push('设备：' + this.deviceText)
      }
      const tail: string = diagSnapshot(DIAG_SUMMARY_LINES)
      lines.push('诊断日志（最近 ' + String(DIAG_SUMMARY_LINES) + ' 条，仅本机生成）：')
      lines.push(tail.length > 0 ? tail : '（本次运行无日志）')
    }

    return lines.join('\n')
  }

  /** 复制到剪贴板；返回是否成功，失败时页面会给手动记录提示。
   * 异步写剪贴板（setDataSync 是主线程同步 IPC），复制结果经 Promise 回传 */
  private async copyToClipboard(text: string): Promise<boolean> {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text)
      await pasteboard.getSystemPasteboard().setData(data)
      return true
    } catch (err) {
      const e = err as BusinessError
      log.e('copy feedback failed: ' + e.code + ' ' + e.message)
      return false
    }
  }

  /** 校验必填项，通过返回 true */
  private validate(): boolean {
    if (this.selectedType.length === 0) {
      this.toast('请先选择反馈类型')
      return false
    }
    if (this.desc.trim().length === 0) {
      this.toast('请填写问题描述')
      return false
    }
    return true
  }

  /**
   * 发送反馈。
   *
   * 【为什么先复制再拉邮件】不同机型预装应用不一样，部分设备没有邮件客户端，
   * startAbility 会直接失败；而且 mailto 的正文预填各家支持程度不一。
   * 先复制能保证内容一定不丢。
   *
   * 【in-flight 防抖】复制是 await、拉邮件是异步 IPC，点击后有一段无反馈窗口，
   * 双击会把剪贴板写两次、邮件应用拉起两次；sending 锁挡住重入。
   */
  private async sendFeedback(): Promise<void> {
    if (this.sending) {
      return
    }
    if (!this.validate()) {
      return
    }
    this.sending = true
    try {
      const body: string = this.buildBody()
      const copied: boolean = await this.copyToClipboard(body)

      const mailEmail: string = this.feedbackCfg().email
      const want: Want = {
        action: 'ohos.want.action.sendToData',
        uri: 'mailto:' + mailEmail,
        type: 'text/plain'
      }

      try {
        const ctx: common.UIAbilityContext =
          this.getUIContext().getHostContext() as common.UIAbilityContext
        ctx.startAbility(want).then(() => {
          this.toast(copied ? '反馈内容已复制，粘贴到邮件正文后发送' : '请在邮件中填写反馈内容')
        }).catch((err: BusinessError) => {
          log.e('start mail ability failed: ' + err.code + ' ' + err.message)
          this.toast(copied
            ? '未找到邮件应用，内容已复制，请发送至 ' + mailEmail
            : '未找到邮件应用，请手动记录后发送至 ' + mailEmail)
        })
      } catch (err) {
        const e = err as BusinessError
        log.e('start mail ability threw: ' + e.code + ' ' + e.message)
        this.toast(copied
          ? '内容已复制，请发送至 ' + mailEmail
          : '请手动记录后发送至 ' + mailEmail)
      }
    } finally {
      this.sending = false
    }
  }

  /** 只复制不发送：没有邮件应用、或用户想直接把内容发到群里时用 */
  private async copyOnly(): Promise<void> {
    if (!this.validate()) {
      return
    }
    const ok: boolean = await this.copyToClipboard(this.buildBody())
    this.toast(ok ? '反馈内容已复制' : '复制失败，请手动记录')
  }

  /** 复制群号 */
  private copyGroupNumber(): void {
    const qq: string = this.communityCfg().qqGroupNumber
    if (qq === '') {
      return
    }
    try {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, qq)
      // 异步写剪贴板：setDataSync 是主线程同步 IPC，点击响应不该为它排队
      pasteboard.getSystemPasteboard().setData(data)
        .then(() => {
          this.copiedHint = '群号已复制'
        })
        .catch((err: BusinessError) => {
          log.e('copy group number failed: ' + err.code + ' ' + err.message)
          this.copiedHint = '复制失败，请手动记下群号'
        })
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.e('copy group number create failed: ' + e.message)
      this.copiedHint = '复制失败，请手动记下群号'
    }
    setTimeout(() => {
      this.copiedHint = ''
    }, 2000)
  }

  /** 分段控件：两个 pill 并排，选中项浮起 */
  @Builder
  TabBar() {
    Row() {
      ForEach(TABS, (item: FeedbackTab) => {
        Text(item.label)
          .fontSize(TEXT_CAPTION)
          .fontWeight(this.tab === item.key ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.tab === item.key ? COLOR_ACCENT : COLOR_TEXT_SECONDARY)
          .textAlign(TextAlign.Center)
          // 分段控件可点，热区不得小于 40vp
          .height(SIZE_ICON_TOUCH)
          .layoutWeight(1)
          .borderRadius(SIZE_BUTTON_RADIUS - 3)
          .backgroundColor(this.tab === item.key ? COLOR_CARD_BACKGROUND : Color.Transparent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.tab = item.key
          })
      }, (item: FeedbackTab) => item.key)
    }
    .width('100%')
    .padding(3)
    .backgroundColor(COLOR_BUTTON_BACKGROUND)
    .borderRadius(SIZE_BUTTON_RADIUS)
    .margin({ bottom: 16 })
  }

  /** 小标签（反馈类型 / 表单段落标题） */
  @Builder
  FieldLabel(text: string) {
    Text(text)
      .fontSize(TEXT_CAPTION_SMALL)
      .fontColor(COLOR_TEXT_MUTED)
      .width('100%')
      .margin({ bottom: 8 })
  }

  /** 交流段：群号 + 二维码 + 群规 */
  @Builder
  CommunityPanel() {
    Column() {
      Column() {
        Text('QQ 群')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .width('100%')

        if (this.communityCfg().qqGroupNumber !== '') {
          Text(this.communityCfg().qqGroupNumber)
            .fontSize(28)
            .fontWeight(FontWeight.Bold)
            .fontColor(COLOR_TEXT_PRIMARY)
            .letterSpacing(1)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 12, bottom: 14 })

          Text(this.copiedHint !== '' ? this.copiedHint : '复制群号')
            .fontSize(TEXT_CAPTION)
            .fontColor(this.copiedHint !== '' ? COLOR_TEXT_MUTED : COLOR_TEXT_PRIMARY)
            .padding({ left: 20, right: 20 })
            // 可点按钮：热区按 40vp 下限
            .height(SIZE_ICON_TOUCH)
            .textAlign(TextAlign.Center)
            .borderRadius(SIZE_BUTTON_RADIUS - 4)
            .border({ width: 0.5, color: COLOR_DIVIDER })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.copyGroupNumber()
            })

          Text('在 QQ 里搜索群号即可加入')
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_TEXT_MUTED)
            .margin({ top: 10 })
        } else {
          Text('群号待公布')
            .fontSize(TEXT_CAPTION)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ top: 16, bottom: 16 })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 16, bottom: 18 })
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .borderRadius(SIZE_CARD_RADIUS)
      .margin({ bottom: 14 })

      // 二维码就位才渲染整块。没图时不给占位框——
      // 一个"待补充"的虚线框只会让用户以为应用坏了。
      if (WECHAT_GROUP_QR_READY) {
        Column() {
          Text('微信群')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')

          // 【白底是硬要求】二维码是白底黑块，容器跟着深色模式变深会在码四周
          // 出现一圈深色边框，扫码时容易被算进图形里。这里固定纯白。
          Image($r('app.media.qr_wechat_group'))
            .width(QR_SIZE)
            .height(QR_SIZE)
            .objectFit(ImageFit.Contain)
            .interpolation(ImageInterpolation.High)
            .borderRadius(6)
            .backgroundColor(Color.White)
            .draggable(false)
            .margin({ top: 12 })

          Text('打开微信「扫一扫」')
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_TEXT_MUTED)
            .margin({ top: 10 })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
        .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 16, bottom: 18 })
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_CARD_RADIUS)
        .margin({ bottom: 14 })
      }

      Column() {
        ForEach(this.communityCfg().notes, (note: string) => {
          Row() {
            Text('·')
              .fontSize(TEXT_CAPTION_SMALL + 1)
              .fontColor(COLOR_TEXT_MUTED)
              .margin({ right: 6 })

            Text(note)
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_SECONDARY)
              .lineHeight(20)
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
          .margin({ bottom: 6 })
        }, (note: string) => note)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding(SPACE_PAGE_PADDING)
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .borderRadius(SIZE_CARD_RADIUS)
      .margin({ bottom: 24 })
    }
    .width('100%')
  }

  private pageScroller: Scroller = new Scroller()

  build() {
    HdsNavDestination() {
      Column() {

        Scroll(this.pageScroller) {
          Column() {
            this.TabBar()

            if (this.tab === 'community') {
              this.CommunityPanel()
            } else {
              // ==================== 反馈类型 ====================
              this.FieldLabel('反馈类型')

              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(this.feedbackCfg().types, (item: FeedbackType) => {
                  Text(item.label)
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(this.selectedType === item.key ? COLOR_TEXT_ON_COLOR : COLOR_TEXT_PRIMARY)
                    .fontWeight(this.selectedType === item.key ? FontWeight.Medium : FontWeight.Normal)
                    .padding({ left: 14, right: 14 })
                    // 可点分类项：热区按 40vp 下限，不再用上下 7 的 padding 凑
                    .height(SIZE_ICON_TOUCH)
                    .textAlign(TextAlign.Center)
                    .backgroundColor(this.selectedType === item.key ? COLOR_ACCENT : COLOR_CARD_BACKGROUND)
                    .borderRadius(SIZE_BUTTON_RADIUS)
                    .margin({ right: 8, bottom: 8 })
                    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                    .onClick(() => {
                      this.selectedType = item.key
                    })
                }, (item: FeedbackType) => item.key + '-' + item.label)
              }
              .width('100%')
              .margin({ bottom: 8 })

              // ==================== 关联点位 ====================
              if (this.point !== null) {
                Column() {
                  Row() {
                    Text('关联点位')
                      .fontSize(TEXT_CAPTION_SMALL)
                      .fontColor(COLOR_TEXT_MUTED)

                    Blank()

                    Text('移除')
                      .fontSize(TEXT_CAPTION_SMALL)
                      .fontColor(COLOR_ACCENT)
                      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                      .onClick(() => {
                        this.point = null
                      })
                  }
                  .width('100%')
                  .margin({ bottom: 6 })

                  Text(this.point.name)
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_PRIMARY)
                    .width('100%')
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Text('ID ' + this.point.pointId + ' · '
                    + this.point.lng.toFixed(6) + ', ' + this.point.lat.toFixed(6))
                    .fontSize(TEXT_CAPTION_SMALL - 1)
                    .fontColor(COLOR_TEXT_MUTED)
                    .width('100%')
                    .margin({ top: 4 })
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding(SPACE_PAGE_PADDING)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_CARD_RADIUS)
                .margin({ bottom: 16 })
              }

              // ==================== 问题描述 ====================
              this.FieldLabel('问题描述')

              TextArea({
                placeholder: this.point !== null
                  ? '例如：这个路口东向西方向没有摄像头，点位标在对面'
                  : '请描述你遇到的问题或建议'
              })
                .fontSize(TEXT_CAPTION_SMALL + 1)
                .fontColor(COLOR_TEXT_PRIMARY)
                .placeholderColor(COLOR_TEXT_MUTED)
                .height(130)
                .width('100%')
                .padding(12)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_CARD_RADIUS)
                .maxLength(this.feedbackCfg().descMax)
                .onChange((value: string) => {
                  this.desc = value
                })

              Text(String(this.desc.length) + ' / ' + String(this.feedbackCfg().descMax))
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
                .textAlign(TextAlign.End)
                .margin({ top: 4, bottom: 16 })

              // ==================== 联系方式 ====================
              this.FieldLabel('联系方式（选填）')

              TextInput({ placeholder: '邮箱或微信' })
                .fontSize(TEXT_CAPTION_SMALL + 1)
                .fontColor(COLOR_TEXT_PRIMARY)
                .placeholderColor(COLOR_TEXT_MUTED)
                .height(44)
                .width('100%')
                .padding({ left: 12, right: 12 })
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_CARD_RADIUS)
                .onChange((value: string) => {
                  this.contact = value
                })

              Text('便于核实后回复你')
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
                .margin({ top: 4, bottom: 16 })

              // ==================== 附带信息 ====================
              Row() {
                Column() {
                  Text('附带版本与运行信息')
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_PRIMARY)
                    .width('100%')

                  Text(this.attachEnv
                    ? '版本、设备型号与最近运行记录，不含地址与完整坐标'
                    : '只发送你填写的内容')
                    .fontSize(TEXT_CAPTION_SMALL - 1)
                    .fontColor(COLOR_TEXT_MUTED)
                    .width('100%')
                    .margin({ top: 4 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                // 开关本体是系统默认尺寸（36×20），热区按 40vp 给：
                // 外面包一层 40 高的容器接点击，开关自己不参与命中测试。
                Row() {
                  Toggle({ type: ToggleType.Switch, isOn: this.attachEnv })
                    .selectedColor(COLOR_ACCENT)
                    .hitTestBehavior(HitTestMode.None)
                }
                .width(SIZE_ICON_TOUCH)
                .height(SIZE_ICON_TOUCH)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .onClick(() => {
                  this.attachEnv = !this.attachEnv
                })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
              .padding(SPACE_PAGE_PADDING)
              .backgroundColor(COLOR_CARD_BACKGROUND)
              .borderRadius(SIZE_CARD_RADIUS)
              .margin({ bottom: 8 })

              Text('收件邮箱 ' + this.feedbackCfg().email)
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
                .margin({ bottom: 20 })
            }
          }
          .width('100%')
          .padding({
            left: SPACE_PAGE_PADDING,
            right: SPACE_PAGE_PADDING,
            top: SIZE_HDS_MINI_TITLE_BAR + 8,
            bottom: this.tab === 'community' ? SIZE_BOTTOM_GESTURE_SAFE_AREA : 0
          })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

        // ==================== 底部操作（仅反馈段） ====================
        // 固定在底部：描述写长了也要能一眼看到主按钮，不用滚到最底下找
        if (this.tab === 'feedback') {
          Column() {
            Divider()
              .strokeWidth(1)
              .color(COLOR_DIVIDER)

            Row({ space: 10 }) {
              Text('复制内容')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_BORDER_TEXT)
                .fontWeight(FontWeight.Medium)
                // 主/次按钮统一 40vp 高：既是热区下限，两个按钮也才等高
                .height(SIZE_ICON_TOUCH)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.copyOnly()
                })

              Text('发送反馈')
                .fontSize(TEXT_BUTTON)
                .fontColor(this.selectedType.length > 0 && this.desc.trim().length > 0
                  ? COLOR_TEXT_ON_COLOR : COLOR_TEXT_MUTED)
                .fontWeight(FontWeight.Medium)
                .height(SIZE_ICON_TOUCH)
                .backgroundColor(this.selectedType.length > 0 && this.desc.trim().length > 0
                  ? COLOR_ACCENT : COLOR_ACCENT_FILL)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.sendFeedback()
                })
            }
            .width('100%')
            .padding({
              left: SPACE_PAGE_PADDING,
              right: SPACE_PAGE_PADDING,
              top: 10,
              bottom: 10 + SIZE_BOTTOM_GESTURE_SAFE_AREA
            })
          }
          .width('100%')
          .backgroundColor(COLOR_PAGE_BACKGROUND)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(COLOR_PAGE_BACKGROUND)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .titleBar({
      style: HDS_GLASS_TITLE_BAR_STYLE,
      content: {
        title: { mainTitle: '反馈与交流' },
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
}
