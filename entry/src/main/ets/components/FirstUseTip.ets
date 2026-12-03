/**
 * 京行 - 首次使用提示卡
 *
 * 只在第一次打开应用时出现一次：讲清"规划失败时还能自己加途经点，
 * 成功走出的路线下次会被参考"。点「知道了」后永不再出现。
 *
 * 【为什么是卡片而不是 Toast】Toast 上限 18 字、2 秒就消失，
 * 装不下"怎么办 + 会怎样"两句话。而这条提示是用户第一次撞上规避失败时的
 * 唯一出路，必须让他看清再自己关掉。
 *
 * 【为什么不加遮罩】遮罩会挡住地图，用户第一眼看到的是灰屏而不是地图。
 * 卡片浮在底部色标之上，空白处仍然可以拖图、点图。
 */

import {
  COLOR_ACCENT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

@Component
export struct FirstUseTip {
  onDismiss: () => void = () => {}

  build() {
    Column() {
      Text('路线规划失败时')
        .fontSize(TEXT_CAPTION + 1)
        .fontColor(COLOR_TEXT_PRIMARY)
        .fontWeight(FontWeight.Medium)
        .width('100%')

      Text('长按地图上的小路，把它设为途经点，再算一次。'
        + '走通的路线会被记住，下次从附近出发规划时会作为参考。')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .lineHeight(19)
        .margin({ top: 8 })
        .width('100%')

      Row() {
        Text('知道了')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_ACCENT)
          .padding({ left: 16, right: 16, top: 7, bottom: 7 })
          .backgroundColor(COLOR_BUTTON_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick((): void => {
            this.onDismiss()
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .margin({ top: 14 })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 16, bottom: 14 })
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
  }
}
