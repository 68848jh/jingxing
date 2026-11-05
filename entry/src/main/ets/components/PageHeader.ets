/**
 * 京行地图 - 页面头部
 *
 * 统一页面大标题 + 副标题的版式与间距。
 */

import {
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SPACE_PAGE_PADDING,
  SPACE_SMALL,
  TEXT_CAPTION,
  TEXT_PAGE_TITLE
} from '../utils/AppTheme'

@Component
export struct PageHeader {
  @Prop title: string = ''
  @Prop subtitle: string = ''

  build() {
    Column() {
      Text(this.title)
        .fontSize(TEXT_PAGE_TITLE)
        .fontWeight(FontWeight.Bold)
        .fontColor(COLOR_TEXT_PRIMARY)

      if (this.subtitle.length > 0) {
        Text(this.subtitle)
          .fontSize(TEXT_CAPTION)
          .fontColor(COLOR_TEXT_SECONDARY)
          .margin({ top: SPACE_SMALL - 2 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: SPACE_PAGE_PADDING + 4, top: 22, bottom: 22 })
  }
}
