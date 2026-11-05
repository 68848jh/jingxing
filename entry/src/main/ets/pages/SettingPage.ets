/**
 * 京行地图 - 设置详情页（通用容器）
 *
 * 四个设置项共用一个路由页，通过参数区分内容，避免四份重复模板。
 * 返回按钮同时支持标题栏点击与系统返回手势。
 */

import { SettingSection } from '../config/Settings'
import {
  COLOR_CARD_BACKGROUND,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_CARD_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL,
  TEXT_SECTION_TITLE
} from '../utils/AppTheme'

/** 设置页路由参数 */
export interface SettingPageParams {
  /** 页面标识 */
  key: string
  /** 页面标题 */
  title: string
  /** 页面说明 */
  description: string
  /** 内容区块 */
  sections: SettingSection[]
  /** 底部备注 */
  footer: string
}

@Entry
@Component
struct SettingPage {
  @State params: SettingPageParams = {
    key: '',
    title: '',
    description: '',
    sections: [],
    footer: ''
  }

  aboutToAppear(): void {
    const raw: object | undefined = this.getUIContext().getRouter().getParams()
    if (raw !== undefined && raw !== null) {
      this.params = raw as SettingPageParams
    }
  }

  build() {
    Column() {
      // 标题栏
      Row() {
        Text('‹')
          .fontSize(26)
          .fontColor(COLOR_TEXT_PRIMARY)
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.getUIContext().getRouter().back()
          })

        Text(this.params.title)
          .fontSize(TEXT_SECTION_TITLE - 3)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT_PRIMARY)
          .margin({ left: 4 })

        Blank()
      }
      .width('100%')
      .padding({ left: 8, right: SPACE_PAGE_PADDING, top: 8, bottom: 8 })

      Scroll() {
        Column() {
          Text(this.params.description)
            .fontSize(TEXT_CAPTION)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
            .margin({ bottom: 18 })

          ForEach(this.params.sections, (section: SettingSection) => {
            Column() {
              Text(section.heading)
                .fontSize(TEXT_BODY)
                .fontWeight(FontWeight.Bold)
                .fontColor(COLOR_TEXT_PRIMARY)
                .width('100%')
                .margin({ bottom: 8 })

              ForEach(section.paragraphs, (line: string) => {
                Text(line)
                  .fontSize(TEXT_CAPTION_SMALL + 1)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .lineHeight(21)
                  .width('100%')
                  .margin({ bottom: 8 })
              }, (line: string) => line)

              ForEach(section.items, (entry: string) => {
                Row() {
                  Text('·')
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_MUTED)
                    .margin({ right: 6 })

                  Text(entry)
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .lineHeight(21)
                    .layoutWeight(1)
                }
                .width('100%')
                .alignItems(VerticalAlign.Top)
                .margin({ bottom: 6 })
              }, (entry: string) => entry)
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })
          }, (section: SettingSection) => section.heading)

          if (this.params.footer.length > 0) {
            Text(this.params.footer)
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: 4, bottom: 24 })
          }
        }
        .width('100%')
        .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 8 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }
}
