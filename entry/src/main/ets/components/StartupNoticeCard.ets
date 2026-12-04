/**
 * 京行 - 启动提示卡
 *
 * 承载两类"打开应用时该告诉你一次"的信息，合并成一张卡：
 *   1. 点位数据更新（新增了哪些点位）——原来是一条 3 秒 toast，一闪就没了，
 *      用户根本来不及看清新增了什么；而且它和下面的首用提示同时出现，
 *      两条浮层叠在一起，谁压谁全看时序。
 *   2. 首次使用提示（路线规划失败时可以自己加途经点）——只弹一次。
 *
 * 【为什么合并】两者都在"地图刚就绪"这一刻出现，分开展示必然打架；
 * 合并后一次看全，一个「知道了」关掉，也不会出现"关掉一个还剩一个"。
 *
 * 【为什么仍然不用遮罩】卡片浮在底部色标之上，空白处照常拖图、点图。
 * 遮罩会把地图整个压暗，用户第一眼看到的不是地图而是灰屏。
 */

import {
  COLOR_ACCENT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

/** 卡片里最多列出几条新增点位，再多就截断成"还有 N 个" */
const NAMES_VISIBLE_MAX: number = 5

@Component
export struct StartupNoticeCard {
  /** 新增点位数；0 表示本次没有更新，不渲染更新区块 */
  @Prop addedCount: number = 0
  /** 移除点位数，只在新增大区块的副行里提一句 */
  @Prop removedCount: number = 0
  /** 新增点位路名（最多展示 NAMES_VISIBLE_MAX 条） */
  @Prop addedNames: string[] = []
  /** 是否展示首用提示区块（OnboardingTipService 决定） */
  @Prop showOnboarding: boolean = true

  onDismiss: () => void = () => {}

  private visibleNames(): string[] {
    return this.addedNames.length > NAMES_VISIBLE_MAX
      ? this.addedNames.slice(0, NAMES_VISIBLE_MAX)
      : this.addedNames
  }

  @Builder
  UpdateBlock() {
    Text('点位数据已更新')
      .fontSize(TEXT_CAPTION + 1)
      .fontColor(COLOR_TEXT_PRIMARY)
      .fontWeight(FontWeight.Medium)
      .width('100%')

    Text(this.removedCount > 0
      ? '新增 ' + this.addedCount + ' 个，移除 ' + this.removedCount + ' 个'
      : '新增 ' + this.addedCount + ' 个')
      .fontSize(TEXT_CAPTION_SMALL)
      .fontColor(COLOR_TEXT_SECONDARY)
      .margin({ top: 6 })
      .width('100%')

    Column({ space: 4 }) {
      ForEach(this.visibleNames(), (name: string) => {
        Text('· ' + name)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_SECONDARY)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }, (name: string, index: number) => name + index)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 8 })

    if (this.addedCount > this.visibleNames().length) {
      Text('还有 ' + (this.addedCount - this.visibleNames().length) + ' 个，已在地图上标出')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .margin({ top: 4 })
        .width('100%')
    }
  }

  @Builder
  OnboardingBlock() {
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
  }

  build() {
    Column() {
      if (this.addedCount > 0) {
        this.UpdateBlock()
      }

      // 两块都显示时才需要分隔线；只有一块时留白就够了
      if (this.addedCount > 0 && this.showOnboarding) {
        Divider()
          .strokeWidth(0.5)
          .color(COLOR_DIVIDER)
          .margin({ top: 14, bottom: 14 })
      }

      if (this.showOnboarding) {
        this.OnboardingBlock()
      }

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
