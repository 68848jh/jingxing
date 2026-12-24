import {
  COLOR_CAMERA_STOPPED,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'
import { CameraPointStatus } from '../models/MapDataSource'

/** 路线命中的单个摄像头条目。 */
@Component
export struct RouteCameraListRow {
  @Prop title: string = ''
  @Prop typeText: string = ''
  @Prop distanceMeters: number = 0
  @Prop pointStatus: CameraPointStatus = CameraPointStatus.ACTIVE
  onSelect: () => void = () => {}

  build() {
    Column({ space: 4 }) {
      Text(this.title)
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_PRIMARY)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Row({ space: 8 }) {
        Text(this.typeText + (this.pointStatus === CameraPointStatus.INACTIVE ? '（停拍）'
          : (this.pointStatus === CameraPointStatus.UNCERTAIN ? '（待确认）' : '')))
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(this.pointStatus === CameraPointStatus.INACTIVE
            ? COLOR_CAMERA_STOPPED : COLOR_STATUS_WARNING)
          .layoutWeight(1)

        Text('距路线 ' + Math.round(this.distanceMeters) + '米')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
          .constraintSize({ maxWidth: '48%' })
          .textAlign(TextAlign.End)
      }.width('100%')
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ top: 6, bottom: 6 })
    .accessibilityGroup(true)
    .accessibilityDescription('点击在地图上查看此点位')
    .onClick(() => this.onSelect())
  }
}
