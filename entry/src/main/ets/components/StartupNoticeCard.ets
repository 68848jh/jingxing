import { CameraAddedPoint } from '../services/CameraDataUpdater'
/**
 * 京行 - 启动提示卡
 *
 * 承载两类"打开应用时该告诉你一次"的信息，合并成一张卡：
 *   1. 点位数据更新（新增了哪些点位）——原来是一条 3 秒 toast，一闪就没了，
 *      用户根本来不及看清新增了什么；而且它和下面的首用提示同时出现，
 *      两条浮层叠在一起，谁压谁全看时序。
 *   2. 首次使用提示（路线规划失败时可以自己加途经点）——只弹一次。
 *
 * 【只在有更新时才弹】这张卡由"点位数据确实变了"触发。没有更新就不弹，
 * 首用提示也不单独出现——两张卡拆开弹过一版，用户反馈"没更新还弹一下"更烦。
 * 首用提示的"已看过"标记因此只在真正弹出来时才写，不会因为没更新被白白消耗。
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

/** 折叠时列出几条，其余走「查看全部」 */
const NAMES_COLLAPSED_MAX: number = 5
/** 展开后列表的最大高度（vp）：超过就内部滚动，不把整张卡撑到屏幕外 */
const LIST_MAX_HEIGHT: number = 240

@Component
export struct StartupNoticeCard {
  /** 新增点位数；0 表示本次没有更新，不渲染更新区块 */
  @Prop addedCount: number = 0
  /** 移除点位数，只在新增大区块的副行里提一句 */
  @Prop removedCount: number = 0
  /** 新增点位路名全量（上游封顶 200 条），折叠时只显示前几条 */
  @Prop addedNames: string[] = []
  @Prop addedPoints: CameraAddedPoint[] = []
  onPointSelect: (point: CameraAddedPoint) => void = () => {}
  /** 是否展示首用提示区块（OnboardingTipService 决定） */
  @Prop showOnboarding: boolean = true

  /** 是否展开完整名单 */
  @State private expanded: boolean = false

  onDismiss: () => void = () => {}

  private collapsedNames(): string[] {
    return this.addedNames.length > NAMES_COLLAPSED_MAX
      ? this.addedNames.slice(0, NAMES_COLLAPSED_MAX)
      : this.addedNames
  }

  private pointFor(index: number): CameraAddedPoint | undefined {
    const point: CameraAddedPoint | undefined = this.addedPoints[index]
    return point !== undefined && point.name === this.addedNames[index] ? point : undefined
  }

  private selectPoint(index: number): void {
    const point: CameraAddedPoint | undefined = this.pointFor(index)
    if (point !== undefined) { this.onPointSelect(point) }
  }

  @Builder
  NameRow(name: string, index: number) {
    Row({ space: 8 }) {
      Text(name)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      if (this.pointFor(index) !== undefined) {
        Text('定位 ›')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_ACCENT)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 40 })
    .onClick((): void => { this.selectPoint(index) })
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

    if (this.expanded) {
      // 展开态：完整名单，超出高度就在卡片内部滚，不动外面
      List({ space: 4 }) {
        ForEach(this.addedNames, (name: string, index: number) => {
          ListItem() {
            this.NameRow(name, index)
          }
        }, (name: string, index: number) => name + index)
      }
      .width('100%')
      .constraintSize({ maxHeight: LIST_MAX_HEIGHT })
      .margin({ top: 8 })
      .scrollBar(BarState.Auto)

      Text('收起')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_ACCENT)
        .padding({ top: 6, bottom: 2 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick((): void => {
          this.expanded = false
        })
    } else {
      Column({ space: 4 }) {
        ForEach(this.collapsedNames(), (name: string, index: number) => {
          this.NameRow(name, index)
        }, (name: string, index: number) => name + index)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .margin({ top: 8 })

      // 只在确实还有更多时才给入口；名单没取全（超过上限）时说清是"前 N 条"
      if (this.addedCount > this.collapsedNames().length) {
        Text(this.addedNames.length < this.addedCount
          ? '查看前 ' + this.addedNames.length + ' 个 ›'
          : '查看全部 ' + this.addedCount + ' 个 ›')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_ACCENT)
          .padding({ top: 6, bottom: 2 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick((): void => {
            this.expanded = true
          })
      }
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

      // 仅当有其他内容且也有首用提示时才画分隔线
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
