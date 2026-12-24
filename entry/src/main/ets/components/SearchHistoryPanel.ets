import { SearchHistoryItem } from '../services/SearchHistoryService'
import {
  COLOR_DIVIDER, COLOR_TEXT_MUTED, COLOR_TEXT_PRIMARY, COLOR_TEXT_SEARCH_ICON,
  COLOR_TEXT_SECONDARY, SIZE_ICON, SIZE_ICON_TOUCH, TEXT_CAPTION_SMALL, TEXT_INPUT
} from '../utils/AppTheme'

/**
 * 放大镜图标。
 *
 * 【为什么不用 "⌕" 字形】它是文字字形，不是图标：字形中心比同一行的
 * 中文文字中心低 5~6px，容器居中、padding-bottom、offset 都试过，
 * 每次都是"看着调好、换个字号又歪"，因为偏的是字形内部的绘制位置，
 * 不在布局盒子上。这里改成两个几何图形叠出来：一个圆环 + 一根斜柄，
 * 纯几何图形没有基线概念，跟任何高度的文字并排都能真居中。
 */
@Builder
export function SearchGlyph(size: number) {
  Stack() {
    // 镜头圆环：略向左上偏，给右下角的柄让出位置
    Circle()
      .width(size * 0.62)
      .height(size * 0.62)
      .fill(Color.Transparent)
      .stroke(COLOR_TEXT_SEARCH_ICON)
      .strokeWidth(size * 0.1)
      .offset({ x: -size * 0.1, y: -size * 0.05 })

    // 镜柄：45° 斜线，从圆环右下缘伸出。
    // 粗细与圆环同宽，太细会让放大镜看着像"圆圈带个小尾巴"。
    Line()
      .width(size * 0.34)
      .height(size * 0.34)
      .startPoint([0, size * 0.34])
      .endPoint([size * 0.34, 0])
      .stroke(COLOR_TEXT_SEARCH_ICON)
      .strokeWidth(size * 0.1)
      .offset({ x: size * 0.18, y: size * 0.21 })
  }
  .width(size)
  .height(size)
}

const HISTORY_VISIBLE_MAX: number = 8

@Component
export struct SearchHistoryPanel {
  @Prop historyItems: SearchHistoryItem[] = []
  onPickHistory: (item: SearchHistoryItem) => void = () => {}
  onRemoveHistory: (key: string) => void = () => {}
  onClearHistory: () => void = () => {}

  build() {
    Column() {
      Row() {
        Text('搜索历史')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)

        Blank()

        Text('清空')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_SECONDARY)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .onClick(() => {
            this.onClearHistory()
          })
      }
      .width('100%')
      .padding({ left: 14, right: 10, top: 10, bottom: 6 })

      Divider()
        .strokeWidth(0.5)
        .color(COLOR_DIVIDER)

      ForEach(this.historyItems.slice(0, HISTORY_VISIBLE_MAX), (item: SearchHistoryItem) => {
        Row() {
          // 历史条目前缀与上方输入框保持同样的功能图标尺寸。
          SearchGlyph(SIZE_ICON)

          Text(item.text)
            .fontSize(TEXT_INPUT)
            .fontColor(COLOR_TEXT_PRIMARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .margin({ left: 8 })

          Text('✕')
            .fontSize(SIZE_ICON)
            .fontColor(COLOR_TEXT_MUTED)
            .width(SIZE_ICON_TOUCH)
            .height(SIZE_ICON_TOUCH)
            .textAlign(TextAlign.Center)
            .borderRadius(SIZE_ICON_TOUCH / 2)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              this.onRemoveHistory(item.key)
            })
        }
        .width('100%')
        .constraintSize({ minHeight: 48 })
        .padding({ left: 14, right: 8 })
        .alignItems(VerticalAlign.Center)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
        .onClick(() => {
          this.onPickHistory(item)
        })
      }, (item: SearchHistoryItem) => item.key)

      // 超出上限时提示还有几条，避免用户以为历史丢了
      if (this.historyItems.length > HISTORY_VISIBLE_MAX) {
        Text('还有 ' + (this.historyItems.length - HISTORY_VISIBLE_MAX) + ' 条历史，继续输入可筛选')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .width('100%')
          .padding({ left: 14, top: 6, bottom: 10 })
      } else {
        Blank().height(6)
      }
    }
    .width('100%')
  }
}
