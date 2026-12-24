/**
 * 京行 - 摄像头类别筛选 chips
 *
 * 【为什么单独成组件】选中态原来存在 MapPage 的 @State 里，点一下 chip
 * 就会把 MapPage 那棵四千多行的 build() 整棵重跑一遍（实测 JS 侧 19ms）。
 * 抽出来后选中态只属于这一行，点击只重建这四个 Text，MapPage 不动。
 *
 * 选中态由本组件自己持有：地图重建通过 onSelect 回调交给 MapPage，
 * 两者解耦后 chips 的高亮不再依赖地图侧状态。
 */

import { CAMERA_FILTERS, CameraFilterKind, cameraFilterLabel } from '../models/MapDataSource'
import {
  COLOR_ACCENT,
  COLOR_GLASS_BORDER,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  GLASS_FLOAT_SHADOW,
  SIZE_GLASS_BORDER_WIDTH,
  SIZE_ICON_TOUCH,
  TEXT_CHIP_TIGHT
} from '../utils/AppTheme'

@Component
export struct CameraFilterChips {
  @State private filter: CameraFilterKind = CameraFilterKind.ALL
  /** 选中项变化时回调，同值不重复触发 */
  onSelect: (filter: CameraFilterKind) => void = () => {}

  build() {
    // 整条合一的液态玻璃胶囊轨道（单层组件毛玻璃 + 镜面高光包边），
    // 每项维持 40vp 满高点击热区，选中项以主题色胶囊高亮
    Row() {
      ForEach(CAMERA_FILTERS, (filter: CameraFilterKind) => {
        Text(cameraFilterLabel(filter))
          .minFontSize('8vp')
          .maxFontSize(TEXT_CHIP_TIGHT)
          .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
          .fontWeight(this.filter === filter ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.filter === filter ? COLOR_TEXT_ON_COLOR : COLOR_TEXT_PRIMARY)
          .backgroundColor(this.filter === filter ? COLOR_ACCENT : Color.Transparent)
          .borderRadius(SIZE_ICON_TOUCH / 2)
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .height(SIZE_ICON_TOUCH)
          .maxLines(1)
          .padding({ left: 2, right: 2 })
          // 按压态：抬手即有可见变化，不等地图点位重建
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
          .onClick(() => {
            if (this.filter === filter) {
              return
            }
            this.filter = filter
            this.onSelect(filter)
          })
      }, (filter: CameraFilterKind) => filter)
    }
    .width('100%')
    .height(SIZE_ICON_TOUCH)
    .borderRadius(SIZE_ICON_TOUCH / 2)
    .backgroundColor(Color.Transparent)
    .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
    .border({ width: SIZE_GLASS_BORDER_WIDTH, color: COLOR_GLASS_BORDER })
    .shadow(GLASS_FLOAT_SHADOW)
    .clip(true)
  }
}
