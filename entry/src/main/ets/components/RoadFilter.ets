/**
 * 京行地图 - 道路筛选面板
 *
 * 从底部弹起的分类筛选。分类结构来自 RoadModel，
 * 实际选项需结合后续真实道路数据确定，不在这里编造。
 */

import {
  COLOR_ACCENT,
  COLOR_ACCENT_FILL,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_MASK,
  COLOR_PANEL_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  SIZE_CARD_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION_SMALL,
  TEXT_CHIP,
  TEXT_PAGE_TITLE
} from '../utils/AppTheme'
import { ROAD_CATEGORY_OPTIONS, RoadCategory, RoadCategoryOption } from '../models/RoadModel'

@Component
export struct RoadFilter {
  @Prop visible: boolean = false
  @Prop selected: RoadCategory = RoadCategory.ALL

  onClose: () => void = () => {}
  onSelect: (value: RoadCategory) => void = () => {}
  onClear: () => void = () => {}

  build() {
    if (this.visible) {
      Stack({ alignContent: Alignment.Bottom }) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(COLOR_MASK)
          .onClick(() => {
            this.onClose()
          })

        Column() {
          Row() {
            Text('筛选')
              .fontSize(TEXT_PAGE_TITLE - 6)
              .fontWeight(FontWeight.Bold)
              .fontColor(COLOR_TEXT_PRIMARY)

            Blank()

            Text('清除筛选')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(this.selected === RoadCategory.ALL ? COLOR_TEXT_MUTED : COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .onClick(() => {
                this.onClear()
              })

            Text('✕')
              .fontSize(15)
              .fontColor(COLOR_TEXT_MUTED)
              .width(26)
              .height(26)
              .textAlign(TextAlign.Center)
              .margin({ left: 4 })
              .onClick(() => {
                this.onClose()
              })
          }
          .width('100%')
          .padding({ bottom: 14 })

          Text('道路分类')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ bottom: 10 })

          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(ROAD_CATEGORY_OPTIONS, (option: RoadCategoryOption) => {
              Text(option.label)
                .fontSize(TEXT_CHIP)
                .fontColor(this.selected === option.value ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)
                .padding({ left: 14, right: 14, top: 8, bottom: 8 })
                .backgroundColor(this.selected === option.value ? COLOR_ACCENT_FILL : COLOR_CARD_BACKGROUND)
                .borderRadius(999)
                .border({
                  width: 0.5,
                  color: this.selected === option.value ? COLOR_ACCENT : COLOR_DIVIDER
                })
                .margin({ right: 8, bottom: 8 })
                .onClick(() => {
                  this.onSelect(option.value)
                })
            }, (option: RoadCategoryOption) => option.value)
          }
          .width('100%')

          Text('分类选项将结合真实道路数据最终确定。')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 6 })
        }
        .width('100%')
        .padding({
          left: SPACE_PAGE_PADDING + 4,
          right: SPACE_PAGE_PADDING + 4,
          top: 18,
          bottom: 26
        })
        .backgroundColor(COLOR_PANEL_BACKGROUND)
        .borderRadius({ topLeft: SIZE_CARD_RADIUS + 6, topRight: SIZE_CARD_RADIUS + 6 })
      }
      .width('100%')
      .height('100%')
    }
  }
}
