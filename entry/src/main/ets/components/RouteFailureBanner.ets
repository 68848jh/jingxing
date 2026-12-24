import {
  COLOR_BUTTON_BACKGROUND,
  COLOR_STATUS_WARNING,
  SIZE_BUTTON_RADIUS,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

/** 路线规避失败/降级提示。只负责展示，不持有规划状态。 */
@Component
export struct RouteFailureBanner {
  @Prop text: string = ''

  build() {
    if (this.text !== '') {
      Row() {
        Divider()
          .vertical(true)
          .strokeWidth(3)
          .height(16)
          .color(COLOR_STATUS_WARNING)
          .margin({ right: 8 })

        Text(this.text)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_STATUS_WARNING)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
          // 失败原因可能包含“剩余点位 + 尝试基准数 + 搜索状态”三段信息。
          // 不设 maxLines，避免头部固定为三行后把最后的“规避路线”裁掉。
          .textOverflow({ overflow: TextOverflow.Clip })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .backgroundColor(COLOR_BUTTON_BACKGROUND)
      .borderRadius(SIZE_BUTTON_RADIUS)
      .margin({ top: 8 })
    }
  }
}
