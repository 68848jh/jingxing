/**
 * 京行 - 轻提示
 *
 * 用于定位失败等一次性反馈，不走系统 Toast，保持视觉一致。
 * 由父页面控制 visible，3 秒后自动消失。
 */

import {
  COLOR_ACCENT_LIGHT,
  COLOR_STATUS_ERROR,
  COLOR_TEXT_PRIMARY,
  COLOR_TOAST_BACKGROUND,
  SIZE_INPUT_RADIUS,
  TEXT_CAPTION
} from '../utils/AppTheme'

@Component
export struct ToastTip {
  @Prop message: string = ''
  @Prop visible: boolean = false
  /** 是否为错误提示（错误用红色左边框） */
  @Prop isError: boolean = false

  build() {
    Row() {
      Row()
        .width(3)
        .height(16)
        .borderRadius(2)
        .backgroundColor(this.isError ? COLOR_STATUS_ERROR : COLOR_ACCENT_LIGHT)
        .margin({ right: 10 })

      Text(this.message)
        .fontSize(TEXT_CAPTION)
        .fontColor(COLOR_TEXT_PRIMARY)
        .layoutWeight(1)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('calc(100% - 48vp)')
    .padding({ left: 14, right: 14, top: 11, bottom: 11 })
    .backgroundColor(COLOR_TOAST_BACKGROUND)
    .borderRadius(SIZE_INPUT_RADIUS)
    .margin({ left: 24, right: 24 })
    .opacity(this.visible ? 1 : 0)
    .hitTestBehavior(HitTestMode.None)
  }
}
