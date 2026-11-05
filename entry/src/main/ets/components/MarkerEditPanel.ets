/**
 * 京行地图 - 标记点编辑面板（管理员）
 *
 * 从底部弹出，编辑已有标记点的名称与备注描述。
 * 面板只负责输入收集；保存与上图逻辑在 MapPage（见 onEditMarkerSave）。
 * 仅管理员可见（入口由 MapPage 按角色控制）。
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
export struct MarkerEditPanel {
  /** 是否显示 */
  @Prop @Watch('onVisibleChange') visible: boolean = false

  /** 打开面板时的初始名称 */
  @Prop initialTitle: string = ''

  /** 打开面板时的初始备注描述 */
  @Prop initialDescription: string = ''

  /** 关闭面板（不保存） */
  onClose: () => void = () => {}

  /** 保存编辑（名称、备注；名称校验在页面侧完成） */
  onSave: (title: string, description: string) => void = () => {}

  @State titleText: string = ''
  @State descText: string = ''

  /** 面板每次打开时用最新初始值重置输入，避免残留上一次内容 */
  private onVisibleChange(): void {
    if (this.visible) {
      this.titleText = this.initialTitle
      this.descText = this.initialDescription
    }
  }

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
            Text('编辑标记点')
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

          Text('修改标记名称或备注描述，保存后立即更新地图上的标记点。')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')

          TextInput({ text: this.titleText, placeholder: '标记名称' })
            .onChange((value: string) => {
              this.titleText = value
            })
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_PRIMARY)
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .padding(12)
            .margin({ top: 12 })

          TextArea({
            text: this.descText,
            placeholder: '备注描述（可留空）'
          })
            .onChange((value: string) => {
              this.descText = value
            })
            .height(110)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_PRIMARY)
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .padding(12)
            .margin({ top: 10 })

          Row() {
            Text('取消')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_TEXT_SECONDARY)
              .padding({ left: 18, right: 18, top: 9, bottom: 9 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .onClick(() => {
                this.onClose()
              })

            Text('保存修改')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_TEXT_BRAND_BUTTON)
              .padding({ left: 18, right: 18, top: 9, bottom: 9 })
              .backgroundColor(COLOR_ACCENT)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .margin({ left: 12 })
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .onClick(() => {
                this.onSave(this.titleText, this.descText)
              })
          }
          .width('100%')
          .margin({ top: 14 })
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
