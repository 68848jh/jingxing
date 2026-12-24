import { LengthMetrics } from '@kit.ArkUI'
import {
  COLOR_ACCENT,
  COLOR_BORDER_TEXT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  TEXT_CAPTION_SMALL,
  TEXT_PAGE_TITLE
} from '../utils/AppTheme'
import { RoutePlanItem } from '../services/RouteService'

function formatDistanceM(m: number): string {
  return m < 1000 ? Math.round(m) + '米' : (m / 1000).toFixed(1) + '公里'
}

function formatDurationS(s: number): string {
  const totalMin: number = Math.round(s / 60)
  if (totalMin < 60) {
    return totalMin + '分钟'
  }
  const h: number = Math.floor(totalMin / 60)
  const m: number = totalMin % 60
  return m > 0 ? h + '小时' + m + '分' : h + '小时'
}

/** 路线方案卡：只负责展示和点击回调，不持有规划状态。 */
@Component
export struct RouteOptionCard {
  @Prop route: RoutePlanItem = {
    distanceMeters: 0,
    durationSeconds: 0,
    polyline: [],
    trafficLightCount: -1,
    destinationRestricted: false,
    cameraCount: -1,
    isAvoiding: false,
    avoidFailed: false,
    avoidedCount: 0,
    remainingActiveCameras: -1
  }
  @Prop index: number = 0
  @Prop selected: boolean = false
  @Prop routeName: string = ''
  @Prop cameraCount: number = -1
  @Prop routeFavorited: boolean = false
  @Prop compact: boolean = false
  onSelectRoute: (index: number) => void = (_index: number) => {}
  onFavoriteRoute: () => void = () => {}

  private detourText(): string {
    const baseM: number | undefined = this.route.baselineDistanceMeters
    if (!this.route.isAvoiding || baseM === undefined) {
      return ''
    }
    const extraM: number = this.route.distanceMeters - baseM
    const baseS: number | undefined = this.route.baselineDurationSeconds
    const extraS: number = baseS === undefined ? 0 : this.route.durationSeconds - baseS
    if (extraM <= 0 && extraS <= 0) {
      return ''
    }
    return '为避开拍摄点：' + (extraM > 0 ? '多绕 ' + formatDistanceM(extraM) : '未增加距离')
      + (extraS > 0 ? ' · 多花 ' + (extraS < 60 ? '不到1分钟' : formatDurationS(extraS)) : '')
  }

  @Builder
  TagChip(labelText: string, chipColor: ResourceColor) {
    Text(labelText)
      .fontSize(TEXT_CAPTION_SMALL - 3)
      .fontColor(chipColor)
      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
      .backgroundColor(COLOR_BUTTON_BACKGROUND)
      .borderRadius(4)
  }

  @Builder
  CompactContent() {
    Row() {
      Text(formatDurationS(this.route.durationSeconds))
        .fontSize(TEXT_PAGE_TITLE - 6)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.selected ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      this.SelectedMark()
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)

    Text(formatDistanceM(this.route.distanceMeters))
      .fontSize(TEXT_CAPTION_SMALL)
      .fontColor(COLOR_TEXT_SECONDARY)
      .width('100%')
      .maxLines(1)
      .margin({ top: 3 })

    Row({ space: 4 }) {
      if (this.cameraCount === 0) {
        this.TagChip(this.route.isAvoiding ? '规避·无拍摄点' : '无拍摄点', COLOR_STATUS_SUCCESS)
      } else if (this.cameraCount > 0) {
        this.TagChip('拍摄点 ' + this.cameraCount, COLOR_STATUS_WARNING)
      } else if (this.route.isAvoiding) {
        this.TagChip('规避', COLOR_STATUS_SUCCESS)
      }
      Blank()
    }
    .width('100%')
    .margin({ top: 5 })
  }

  @Builder
  SelectedMark() {
    Row() {
      if (this.selected) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor([COLOR_TEXT_ON_COLOR])
      }
    }
    .width(SIZE_ICON)
    .height(SIZE_ICON)
    .borderRadius(SIZE_ICON / 2)
    .backgroundColor(this.selected ? COLOR_ACCENT : Color.Transparent)
    .border({ width: 1, color: this.selected ? COLOR_ACCENT : COLOR_BORDER_TEXT })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .flexShrink(0)
  }

  build() {
    Column() {
      if (this.compact) {
        this.CompactContent()
      } else {
        Row() {
          Text(formatDurationS(this.route.durationSeconds))
            .constraintSize({ maxWidth: '45%' })
            .fontSize(TEXT_PAGE_TITLE - 3)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.selected ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)

          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(5), cross: LengthMetrics.vp(3) } }) {
            if (this.index === 0 && !this.route.isAvoiding) {
              this.TagChip('最快', COLOR_ACCENT)
            }
            if (this.route.isAvoiding) {
              this.TagChip('规避路线', COLOR_STATUS_SUCCESS)
            }
            if (this.cameraCount === 0) {
              this.TagChip('无拍摄点', COLOR_STATUS_SUCCESS)
            } else if (this.cameraCount > 0) {
              this.TagChip('拍摄点 ' + this.cameraCount, COLOR_STATUS_WARNING)
            }
          }
          .layoutWeight(1)
          .margin({ left: 8 })
          Row() {
            Text(this.routeFavorited ? '★' : '☆')
              .fontSize(SIZE_ICON)
              .fontColor(this.routeFavorited ? COLOR_STATUS_SUCCESS : COLOR_TEXT_MUTED)
          }
          .width(SIZE_ICON_TOUCH)
          .height(SIZE_ICON_TOUCH)
          .justifyContent(FlexAlign.Center)
          .margin({ right: 2 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            if (!this.routeFavorited) {
              this.onFavoriteRoute()
            }
          })
          this.SelectedMark()
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(4) } }) {
          Text(formatDistanceM(this.route.distanceMeters))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
          Text('红绿灯 ' + (this.route.trafficLightCount >= 0
            ? this.route.trafficLightCount : '未知'))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
          if (this.route.destinationRestricted) {
            Text('目的地限行').fontSize(TEXT_CAPTION_SMALL).fontColor(COLOR_STATUS_WARNING)
          }
          Text(this.routeName)
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_TEXT_MUTED)
        }
        .width('100%')
        .margin({ top: 5 })
      }

      if (this.detourText() !== '') {
        Text(this.detourText())
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_STATUS_SUCCESS)
          .width('100%')
          .margin({ top: 4 })
      }
    }
    .padding({
      left: this.compact ? 10 : 12, right: this.compact ? 10 : 12,
      top: this.compact ? 9 : 10, bottom: this.compact ? 9 : 10
    })
    .width('100%')
    .borderRadius(SIZE_BUTTON_RADIUS + 2)
    .backgroundColor(this.selected ? COLOR_BUTTON_BACKGROUND : Color.Transparent)
    .border({
      width: {
        left: 3,
        top: this.selected ? 1 : 0.5,
        right: this.selected ? 1 : 0.5,
        bottom: this.selected ? 1 : 0.5
      },
      color: {
        left: this.selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        top: this.selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        right: this.selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        bottom: this.selected ? COLOR_ACCENT : COLOR_BORDER_TEXT
      },
      radius: SIZE_BUTTON_RADIUS + 2
    })
    .margin({ top: !this.compact && this.index === 0 ? 2 : 0, bottom: this.compact ? 0 : 8 })
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
    .onClick(() => {
      if (!this.selected) {
        this.onSelectRoute(this.index)
      }
    })
  }
}
