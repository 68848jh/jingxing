/**
 * 京行地图 - 空状态
 *
 * 居中展示：占位图标 + 主文案 + 说明文案。
 */

import {
  COLOR_ICON_MUTED,
  COLOR_TEXT_LIGHT,
  COLOR_TEXT_MUTED,
  SPACE_SMALL,
  TEXT_CAPTION_SMALL,
  TEXT_EMPTY_TITLE,
  TEXT_ICON_EMPTY
} from '../utils/AppTheme'

@Component
export struct EmptyState {
  /** 占位图标，可用字符：⌕ ☆ ⌖ */
  @Prop icon: string = '☆'
  @Prop title: string = ''
  @Prop description: string = ''

  build() {
    Column() {
      Text(this.icon)
        .fontSize(TEXT_ICON_EMPTY)
        .fontColor(COLOR_ICON_MUTED)

      Text(this.title)
        .fontSize(TEXT_EMPTY_TITLE)
        .fontColor(COLOR_TEXT_LIGHT)
        .margin({ top: SPACE_SMALL * 2 })

      if (this.description.length > 0) {
        Text(this.description)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .margin({ top: SPACE_SMALL })
          .textAlign(TextAlign.Center)
      }
    }
    .layoutWeight(1)
    .width('100%')
    .padding({ left: 32, right: 32 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}
