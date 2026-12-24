/**
 * 京行 - 首次启动隐私政策同意弹窗
 *
 * 【为什么必须是全屏模态】应用市场审核 7.5：用户同意隐私政策前，应用不得
 * 申请权限、不得获取个人信息。光靠"后端代码里查一下状态"不够——用户得先
 * 看到说明、做出选择，这段流程本身也要求挡住下层交互，否则用户可以在没
 * 表态的情况下操作地图（进而触发定位）。
 *
 * 【按钮语义】
 *   - 「同意并继续」→ 写同意状态，地图页收到信号后恢复定位与首用提示；
 *   - 「不同意」    → 直接退出应用。国内合规实践普遍如此：不同意则无法提供
 *                     依赖位置的核心功能，不做"部分可用"的降级界面。
 */

import { BusinessError } from '@kit.BasicServicesKit'
import { findSettingEntry, SettingEntry } from '../config/Settings'
import {
  COLOR_ACCENT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION,
  TEXT_CARD_TITLE
} from '../utils/AppTheme'

/** 遮罩色：半透明黑，深浅主题下都能压住底图 */
const SCRIM_COLOR: string = '#99000000'

@Component
export struct PrivacyConsentDialog {
  onAgree: () => void = () => {}
  onReject: () => void = () => {}

  /** 打开应用内隐私政策全文（与「我的 → 设置」里同一个页面） */
  private openPolicy(): void {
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
      console.error('open privacy policy failed: ' + JSON.stringify(err))
    })
  }

  build() {
    Stack() {
      // 遮罩：吃掉所有触摸，下层地图不可操作
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(SCRIM_COLOR)

      Column({ space: 10 }) {
        Text('隐私保护提示')
          .fontSize(TEXT_CARD_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT_PRIMARY)

        Text('为了在地图上标出你的位置、规划路线并提示沿途点位，京行需要获取你的位置信息' +
          '（大致位置与精确位置）。在你点击「同意并继续」之前，应用不会获取任何位置信息，' +
          '也不会申请定位权限。')
          .fontSize(TEXT_BODY)
          .fontColor(COLOR_TEXT_SECONDARY)
          .lineHeight(22)

        // 退出后果写在正文里而不是按钮上：用户点「不同意」前就知道会退出，不会误以为
        // 闪退；审核看交互时也能直接看到预期行为说明，不必靠猜。
        Text('同意后，统计功能开启时，京行会发送随机安装标识、日期、应用版本和功能使用次数，' +
          '用于分析活跃情况。统计数据不含账号、位置或搜索内容。如不同意本隐私政策，应用将退出。')
          .fontSize(TEXT_BODY)
          .fontColor(COLOR_TEXT_SECONDARY)
          .lineHeight(22)

        // 协议入口：整行 40vp 热区（上架检测要求点击热区不小于 40vp×40vp）
        Row() {
          Text('《京行隐私政策》')
            .fontSize(TEXT_BODY)
            .fontColor(COLOR_ACCENT)
        }
        .height(SIZE_ICON_TOUCH)
        .alignItems(VerticalAlign.Center)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.openPolicy()
        })

        Row({ space: 10 }) {
          Button('不同意')
            .layoutWeight(1)
            .height(44)
            .fontSize(TEXT_BODY)
            .fontColor(COLOR_TEXT_SECONDARY)
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .onClick(() => {
              this.onReject()
            })

          Button('同意并继续')
            .layoutWeight(1)
            .height(44)
            .fontSize(TEXT_BODY)
            .fontColor(COLOR_TEXT_ON_COLOR)
            .backgroundColor(COLOR_ACCENT)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .onClick(() => {
              this.onAgree()
            })
        }
        .width('100%')
        .margin({ top: 6 })
      }
      .width('86%')
      .padding(SPACE_PAGE_PADDING + 4)
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .borderRadius(SIZE_CARD_RADIUS)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}
