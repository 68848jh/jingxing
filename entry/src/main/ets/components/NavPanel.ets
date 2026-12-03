/**
 * 京行 - 应用内导航面板
 *
 * 点"开始导航"后从底部弹出，替代路线面板展示实时进度：
 *   - 剩余距离 / 剩余时长（按时长占比折算，如实标"约"）
 *   - 下一个途经拍摄点（本应用相对花瓣地图的增量价值）
 *   - 偏航 / 定位丢失提示
 *   - "结束导航"回到路线面板；"用花瓣地图导航"拉起花瓣地图做真导航
 *
 * 【能力边界】本面板不做 turn-by-turn 引导、不播语音、不自动重算路线，
 * 只跟踪"沿已规划路线走到哪了"。真导航请点底部按钮交给花瓣地图。
 */

import {
  COLOR_ACCENT,
  COLOR_BORDER_TEXT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_PANEL_BACKGROUND,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING,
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
import { CameraPointStatus, EnforcementType, enforcementTypeLabel } from '../models/MapDataSource'
import { MatchedCamera } from '../services/RouteService'

/** 距离格式化：850米 / 12.5公里 */
function formatDistanceM(m: number): string {
  if (m < 1000) {
    return Math.round(m) + '米'
  }
  return (m / 1000).toFixed(1) + '公里'
}

/** 时长格式化：35分钟 / 1小时5分 */
function formatDurationS(s: number): string {
  const totalMin: number = Math.round(s / 60)
  if (totalMin < 60) {
    return totalMin + '分钟'
  }
  const h: number = Math.floor(totalMin / 60)
  const m: number = totalMin % 60
  return m > 0 ? h + '小时' + m + '分' : h + '小时'
}

@Component
export struct NavPanel {
  /** 是否显示 */
  @Prop visible: boolean = false

  /** 是否已到达终点 */
  @Prop arrived: boolean = false

  /** 剩余距离（米） */
  @Prop remainM: number = 0

  /** 剩余时长（秒，按里程占比折算） */
  @Prop remainS: number = 0

  /** 已行驶距离（米） */
  @Prop traveledM: number = 0

  /** 全程距离（米） */
  @Prop totalM: number = 0

  /** 是否偏离路线 */
  @Prop offRoute: boolean = false

  /** 是否正在获取定位（进度暂时无法更新） */
  @Prop locating: boolean = false

  /** 跟踪失败说明（空 = 正常） */
  @Prop warnMessage: string = ''

  /** 终点名称 */
  @Prop destinationName: string = ''

  /** 下一批途经拍摄点里最近的一个（空 = 前方已无拍摄点） */
  @Prop nextCamera: MatchedCamera | null = null

  /** 结束导航（回到路线面板） */
  onStop: () => void = () => {}

  /** 拉起花瓣地图做真导航 */
  onPetalNavi: () => void = () => {}

  /** 前方拍摄点文案：点位名 + 该点距路线的垂直距离（不是前方距离，避免误导） */
  private nextCameraText(): string {
    const cam: MatchedCamera | null = this.nextCamera
    if (cam === null) {
      return '前方路线内无拍摄点'
    }
    return cam.data.title + '（距路线 ' + Math.round(cam.distanceMeters) + ' 米）'
  }

  /** 单个途经点位的执法类型串（如"六环内进京证 + 高峰期限行"），无标签时为"拍摄点" */
  private cameraTypeText(item: MatchedCamera): string {
    const types: EnforcementType[] | undefined = item.data.enforcementTypes
    if (types === undefined || types.length === 0) {
      return '拍摄点'
    }
    const labels: string[] = []
    for (let i = 0; i < types.length; i++) {
      labels.push(enforcementTypeLabel(types[i]))
    }
    return labels.join(' + ')
  }

  private progressRatio(): number {
    if (this.totalM <= 0) {
      return 0
    }
    const r: number = this.traveledM / this.totalM
    return r > 1 ? 1 : r
  }

  build() {
    if (this.visible) {
      Stack({ alignContent: Alignment.Bottom }) {
        Column() {
          // 顶部：状态标题 + 结束导航
          Row() {
            Text(this.arrived ? '已到达' : '应用内导航')
              .fontSize(TEXT_PAGE_TITLE - 6)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.arrived ? COLOR_STATUS_SUCCESS : COLOR_TEXT_PRIMARY)

            Blank()

            Text('结束导航')
              .fontSize(TEXT_BUTTON - 1)
              .fontColor(COLOR_TEXT_MUTED)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(6)
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.onStop()
              })
          }
          .width('100%')

          Text('前往：' + this.destinationName)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 4 })

          // 主信息：剩余距离 + 剩余时长
          Row() {
            Column() {
              Text(formatDistanceM(this.remainM))
                .fontSize(30)
                .fontWeight(FontWeight.Bold)
                .fontColor(COLOR_TEXT_PRIMARY)
              Text('剩余距离')
                .fontSize(TEXT_CAPTION_SMALL - 2)
                .fontColor(COLOR_TEXT_MUTED)
                .margin({ top: 2 })
            }
            .alignItems(HorizontalAlign.Start)

            Column() {
              Text('约 ' + formatDurationS(this.remainS))
                .fontSize(TEXT_PAGE_TITLE - 8)
                .fontWeight(FontWeight.Medium)
                .fontColor(COLOR_TEXT_PRIMARY)
              Text('剩余时长')
                .fontSize(TEXT_CAPTION_SMALL - 2)
                .fontColor(COLOR_TEXT_MUTED)
                .margin({ top: 2 })
            }
            .alignItems(HorizontalAlign.Start)
            .margin({ left: 28 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Bottom)
          .margin({ top: 14 })

          // 全程进度条
          Row() {
            Row()
              .width((this.progressRatio() * 100) + '%')
              .height(6)
              .backgroundColor(this.arrived ? COLOR_STATUS_SUCCESS : COLOR_ACCENT)
              .borderRadius(3)
          }
          .width('100%')
          .height(6)
          .backgroundColor(COLOR_BUTTON_BACKGROUND)
          .borderRadius(3)
          .margin({ top: 12 })

          Text('全程 ' + formatDistanceM(this.totalM) + '　已行驶 ' + formatDistanceM(this.traveledM))
            .fontSize(TEXT_CAPTION_SMALL - 2)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 6 })

          // 下一个拍摄点：本应用相对花瓣地图的增量信息
          Column() {
            Row() {
              Text('下一拍摄点')
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
                .width(76)

              if (this.nextCamera !== null) {
                Text(this.cameraTypeText(this.nextCamera))
                  .fontSize(TEXT_CAPTION_SMALL - 2)
                  .fontColor(COLOR_STATUS_WARNING)
                  .layoutWeight(1)
                  .maxLines(2)

                Text(this.nextCamera.data.pointStatus === CameraPointStatus.INACTIVE ? '停拍'
                  : (this.nextCamera.data.pointStatus === CameraPointStatus.UNCERTAIN ? '待确认' : ''))
                  .fontSize(TEXT_CAPTION_SMALL - 2)
                  .fontColor(COLOR_TEXT_MUTED)
              } else {
                Text('无')
                  .fontSize(TEXT_CAPTION_SMALL - 2)
                  .fontColor(COLOR_STATUS_SUCCESS)
                  .layoutWeight(1)
              }
            }
            .width('100%')

            Text(this.nextCameraText())
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_TEXT_PRIMARY)
              .width('100%')
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 4 })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
          .backgroundColor(COLOR_BUTTON_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .margin({ top: 12 })

          // 偏航 / 定位中 / 失败提示
          if (this.offRoute) {
            Text('已偏离规划路线，不会自动重算。可换方案或用花瓣地图。')
              .fontSize(TEXT_CAPTION_SMALL - 2)
              .fontColor(COLOR_STATUS_ERROR)
              .width('100%')
              .margin({ top: 8 })
          } else if (this.locating) {
            Text('正在获取定位…')
              .fontSize(TEXT_CAPTION_SMALL - 2)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 8 })
          }

          if (this.warnMessage !== '') {
            Text(this.warnMessage)
              .fontSize(TEXT_CAPTION_SMALL - 2)
              .fontColor(COLOR_STATUS_ERROR)
              .width('100%')
              .margin({ top: 8 })
          }

          Text('应用内只跟踪进度，无语音播报与路口放大；完整引导请用花瓣地图。')
            .fontSize(TEXT_CAPTION_SMALL - 2)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 8 })

          // 底部操作：用花瓣地图导航（真导航）
          Text('用花瓣地图导航')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_TEXT_BRAND_BUTTON)
            .fontWeight(FontWeight.Medium)
            .textAlign(TextAlign.Center)
            .width('100%')
            .padding({ top: 11, bottom: 11 })
            .borderRadius(SIZE_BUTTON_RADIUS)
            .border({ width: 0.5, color: COLOR_BORDER_TEXT })
            .margin({ top: 14 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onPetalNavi()
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({
          left: SPACE_PAGE_PADDING + 4,
          right: SPACE_PAGE_PADDING + 4,
          top: 18,
          bottom: 26
        })
        .backgroundColor(COLOR_PANEL_BACKGROUND)
        .borderRadius({ topLeft: SIZE_CARD_RADIUS + 6, topRight: SIZE_CARD_RADIUS + 6 })
        .clip(true)
      }
      .width('100%')
      .height('100%')
      // 空白区域（面板上方）透传触摸给地图，面板自身内容照常响应
      .hitTestBehavior(HitTestMode.Transparent)
    }
  }
}
