/**
 * 京行 - 设置行组件
 *
 * 一行 = 图标徽章 + 标题（+ 可选副标题）+ 可选右侧值 + 箭头。
 * 点击行为由父页面负责。
 *
 * 【为什么加图标】原来七行纯文字堆在一起，行与行之间没有视觉锚点，
 * 用户只能逐行读字才知道哪行是什么。左侧统一徽章后，扫一眼形状就能定位。
 *
 * 【为什么默认不显示副标题】设置行带一句描述等于给每行写小作文，
 * 七行加起来比正文还长。功能解释统一收到「关于我们」，这里只在必要处保留。
 */

import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_ICON_MUTED,
  COLOR_PRESSED,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  SIZE_BUTTON_RADIUS,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  TEXT_BODY,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

/** 图标徽章同时提供不小于 40vp 的点击区域。 */
const BADGE_SIZE: number = SIZE_ICON_TOUCH

/** 行最小高度：保证无副标题时也有足够的点按面积 */
const ROW_MIN_HEIGHT: number = 56

@Component
export struct SettingItem {
  /** 设置项标题 */
  @Prop title: string = ''

  /** 副标题，空串不渲染 */
  @Prop description: string = ''

  /** 左侧图标（系统符号） */
  @Prop icon: Resource = $r('sys.symbol.gearshape')

  /** 是否显示左侧图标徽章 */
  @Prop showIcon: boolean = true

  /** 右侧文字值（如"已是最新"），空串不渲染 */
  @Prop trailing: string = ''

  /** 是否显示右箭头 */
  @Prop showArrow: boolean = true

  /** 点击回调 */
  onItemClick: () => void = () => {}

  /**
   * 按压态：整行按下时轻微变暗。
   * 不改字体与间距，只叠一层极淡的黑色，避免"点了没反应"的错觉。
   */
  @State private pressed: boolean = false

  build() {
    Row() {
      if (this.showIcon) {
        Row() {
          SymbolGlyph(this.icon)
            .fontSize(SIZE_ICON)
            .fontColor([COLOR_ACCENT])
        }
        .width(BADGE_SIZE)
        .height(BADGE_SIZE)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .backgroundColor(COLOR_ACCENT_FILL)
        .borderRadius(SIZE_BUTTON_RADIUS)
        .margin({ right: 12 })
      }

      Column() {
        Text(this.title)
          .fontSize(TEXT_BODY)
          .fontColor(COLOR_TEXT_PRIMARY)

        if (this.description.length > 0) {
          Text(this.description)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .margin({ top: 4 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.trailing.length > 0) {
        Text(this.trailing)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .margin({ left: 8 })
      }

      if (this.showArrow) {
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(SIZE_ICON)
          .fontColor([COLOR_ICON_MUTED])
          .margin({ left: 4 })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: ROW_MIN_HEIGHT })
    .alignItems(VerticalAlign.Center)
    .padding({
      left: 14,
      right: 12,
      top: this.description.length > 0 ? 12 : 8,
      bottom: this.description.length > 0 ? 12 : 8
    })
    .backgroundColor(this.pressed ? COLOR_PRESSED : Color.Transparent)
    .animation({ duration: 90, curve: Curve.EaseOut })
    // no-feedback: 下面 onTouch 自己维护 pressed 态（按下变色、抬手复原），
    // 已经满足"抬手即有可见变化"，再叠 clickEffect 会双重反馈
    .onClick(() => {
      this.onItemClick()
    })
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.pressed = true
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.pressed = false
      }
    })
  }
}
