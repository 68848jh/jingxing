/**
 * 京行地图 - 违法短信解析面板
 *
 * 从底部弹出，粘贴"北京交警"违法告知短信原文，
 * 由页面解析告知路段后在地图近似位置标注。
 * 面板只负责输入收集；解析与标注逻辑在 MapPage（见 onSmsSubmit）。
 */

import {
  COLOR_ACCENT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_MASK,
  COLOR_PANEL_BACKGROUND,
  COLOR_TEXT_BRAND_BUTTON,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_BUTTON,
  TEXT_CAPTION_SMALL,
  TEXT_PAGE_TITLE
} from '../utils/AppTheme'

@Component
export struct SmsParsePanel {
  /** 是否显示 */
  @Prop visible: boolean = false

  /** 关闭面板 */
  onClose: () => void = () => {}

  /** 提交短信原文（内容校验与解析在页面侧完成） */
  onSubmit: (text: string) => void = () => {}

  @State inputText: string = ''

  build() {
    if (this.visible) {
      Stack({ alignContent: Alignment.Bottom }) {
        // 遮罩
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(COLOR_MASK)
          .onClick(() => {
            this.onClose()
          })

        // 面板
        Column() {
          Row() {
            Text('违法短信解析')
              .fontSize(TEXT_PAGE_TITLE - 6)
              .fontWeight(FontWeight.Bold)
              .fontColor(COLOR_TEXT_PRIMARY)

            Blank()

            Text('✕')
              .fontSize(15)
              .fontColor(COLOR_TEXT_MUTED)
              .width(26)
              .height(26)
              .textAlign(TextAlign.Center)
              .onClick(() => {
                this.onClose()
              })
          }
          .width('100%')
          .padding({ bottom: 6 })

          Text('粘贴"北京交警"违法告知短信或分享点位文本，自动识别告知路段并在地图上近似标注。')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')

          TextArea({
            text: this.inputText,
            placeholder: '【北京交警】您的…于…在（告知路段）…被交通技术监控设备记录了『（违法行为）』…\n'
              + '或分享点位文本：回龙观西大街风雅园三区口 东向西---更新时间：2022/1/19 0:16:19'
          })
            .onChange((value: string) => {
              this.inputText = value
            })
            .height(130)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_PRIMARY)
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .padding(12)
            .margin({ top: 12 })

          Row() {
            Text('清空')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_TEXT_SECONDARY)
              .padding({ left: 18, right: 18, top: 9, bottom: 9 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .onClick(() => {
                this.inputText = ''
              })

            Text('解析并标注')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_TEXT_BRAND_BUTTON)
              .padding({ left: 18, right: 18, top: 9, bottom: 9 })
              .backgroundColor(COLOR_ACCENT)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .margin({ left: 12 })
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .onClick(() => {
                this.onSubmit(this.inputText)
              })
          }
          .width('100%')
          .margin({ top: 14 })

          Text('位置按内置地标库或地点检索（尽量贴合道路）近似解析，仅作参考，以实际违法地点为准。')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 12 })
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
