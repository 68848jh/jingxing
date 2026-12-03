/**
 * 京行 - 二级页标题栏
 *
 * 【为什么抽出来】设置、反馈、诊断、隐私协议等页面原来各写一份标题栏，
 * 返回箭头是手打的「‹」字符，字号靠调，六个页面六种观感。
 * 这里统一成"圆形返回钮 + 粗体标题"，新页面直接复用，不再各调各的。
 *
 * 右侧 trailing 只在需要时出现（如隐私政策的"浏览器打开"兜底）。
 */

import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import {
  COLOR_CARD_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  SPACE_PAGE_PADDING,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

const TAG: string = 'PageTopBar'
const DOMAIN: number = 0x0800

@Component
export struct PageTopBar {
  @Prop title: string = ''

  /** 右侧文字操作，空串则不渲染 */
  @Prop trailing: string = ''

  onTrailingClick: () => void = () => {}

  build() {
    Row() {
      // 返回钮做成浅底圆形：比裸字符更好点，也和卡片体系一致。
      // 底色用卡片色而不是按钮色——按钮色与页面底色几乎同值，圆会看不见。
      Row() {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(SIZE_ICON)
          .fontColor([COLOR_TEXT_PRIMARY])
      }
      .width(SIZE_ICON_TOUCH)
      .height(SIZE_ICON_TOUCH)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .borderRadius(SIZE_ICON_TOUCH / 2)
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(() => {
        this.goBack()
      })

      Text(this.title)
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(COLOR_TEXT_PRIMARY)
        .margin({ left: 12 })
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      if (this.trailing.length > 0) {
        Text(this.trailing)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .padding({ left: 8, right: 4, top: 6, bottom: 6 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.onTrailingClick()
          })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ left: 12, right: SPACE_PAGE_PADDING, top: 8, bottom: 8 })
  }

  /**
   * 返回上一页。
   * 直接 pop 时路由栈为空会抛错（例如页面被当作首页拉起），
   * 这里兜住异常只记日志，不让一个返回动作把应用带崩。
   */
  private goBack(): void {
    try {
      this.getUIContext().getRouter().back()
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.warn(DOMAIN, TAG, 'router back failed: %{public}s', String(e.message))
    }
  }
}
