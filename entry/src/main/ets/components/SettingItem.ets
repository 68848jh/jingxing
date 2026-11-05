/**
 * 京行地图 - 设置项公共组件
 *
 * 可点击的设置行，点击后由父页面负责跳转。
 */

import {
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION_SMALL,
  TEXT_ICON_ARROW
} from '../utils/AppTheme'

@Component
export struct SettingItem {
  // 设置项标题
  @Prop title: string = ''

  // 设置项描述
  @Prop description: string = ''

  // 是否显示右箭头（有跳转才显示）
  @Prop showArrow: boolean = true

  // 点击回调
  onItemClick: () => void = () => {}

  build() {
    Row() {
      Column() {
        Text(this.title)
          .fontSize(TEXT_BODY)
          .fontColor(COLOR_TEXT_PRIMARY)

        if (this.description.length > 0) {
          Text(this.description)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .margin({ top: 5 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.showArrow) {
        Text('›')
          .fontSize(TEXT_ICON_ARROW)
          .fontColor(COLOR_TEXT_MUTED)
      }
    }
    .width('100%')
    .padding({
      left: SPACE_PAGE_PADDING,
      right: SPACE_PAGE_PADDING,
      top: 17,
      bottom: 17
    })
    .onClick(() => {
      this.onItemClick()
    })
  }
}
