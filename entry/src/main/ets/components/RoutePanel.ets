/**
 * 京行地图 - 路线规划面板
 *
 * 从底部弹出，展示应用内驾车路线规划结果：
 *   - 方案列表（距离/时长/红绿灯数），点击切换主选方案（地图折线同步换色）
 *   - 途经拍摄点比对结果：本应用内置摄像头点位数据集中，
 *     距所选路线 150 米范围内的点位按类型汇总并逐条列出（近似比对，提示性质）
 *   - "开始导航"按钮进入应用内导航，沿已规划路线跟踪进度（无语音/无路口放大，
 *     真行车引导仍由花瓣地图完成，见 NavPanel）
 * 规划、比对、折线绘制逻辑都在 MapPage（见 planRouteForSelected 等），
 * 面板只负责展示与交互回调。
 */

import {
  COLOR_ACCENT,
  COLOR_BORDER_TEXT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CAMERA_STOPPED,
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
import {
  CameraPointStatus,
  EnforcementType,
  enforcementTypeLabel
} from '../models/MapDataSource'
import {
  MatchedCamera,
  RoutePlanItem,
  RouteService,
  ROUTE_CAMERA_THRESHOLD_M
} from '../services/RouteService'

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

/** 方案序号文案（navi 最多 3 条 + 1 条规避路线） */
const ROUTE_NAMES: string[] = ['方案一', '方案二', '方案三']

/** 面板最高占屏比例：超过即内部滚动。地图上方保持可见可拖动，路线画线不被完全遮挡 */
export const ROUTE_PANEL_MAX_HEIGHT_RATIO: number = 0.55

@Component
export struct RoutePanel {
  /** 是否显示 */
  @Prop visible: boolean = false

  /** 正在规划（起点定位 / navi 规划 / 坐标对齐期间） */
  @Prop loading: boolean = false

  /** 起点说明（如"当前位置"或"地图当前位置（未能获取定位）"） */
  @Prop originLabel: string = ''

  /** 终点名称 */
  @Prop destinationName: string = ''

  /** 正在编辑哪一端（''=不编辑，'origin' / 'destination'） */
  @Prop @Watch('onEditingEndChanged') editingEnd: string = ''

  /** 编辑中的文字（父组件持有的权威值；子组件只用它做初值同步） */
  @Prop editingText: string = ''

  /**
   * 输入框本体使用的草稿。父组件只在"进入编辑/换一端编辑"时给初值，
   * 用户打字期间不再回写，避免受控刷新打断中文输入法组合。
   */
  @State private editDraft: string = ''

  /** 编辑态的候选建议（搜索历史 + 常用地点） */
  @Prop editSuggestions: Array<string> = []

  /** 起点是否可改（导航中不可改，避免改到一半线路错乱） */
  @Prop canEditEndpoints: boolean = true

  /** 请求开始编辑某一端 */
  onEditEndpoint: (which: string) => void = () => {}

  /** 编辑文字变化 */
  onEditTextChange: (text: string) => void = () => {}

  /** 取消编辑 */
  onCancelEdit: () => void = () => {}

  /** 确认某一端的新值（which='origin' 时 text 为空表示用"我的位置"） */
  onConfirmEndpoint: (which: string, text: string) => void = () => {}

  /** 用「当前位置」作为起点 */
  onUseMyLocation: () => void = () => {}

  /** 规划出的方案 */
  @Prop routes: Array<RoutePlanItem> = []

  /** 当前主选方案下标 */
  @Prop selectedIndex: number = 0

  /** 主选方案的途经摄像头（按距离升序） */
  @Prop matchedCameras: Array<MatchedCamera> = []

  /** 失败/空结果时的说明文案（成功时为空） */
  @Prop message: string = ''

  /**
   * 本轮规划结论（成功 / 部分成功），常驻显示在面板顶部。
   * 不用轻提示承担这件事：规避重规划耗时数秒，提示常在用户看面板前就消失了。
   */
  @Prop resultText: string = ''

  /** 结论是否算成功（决定横幅配色：成功绿 / 失败红） */
  @Prop resultOk: boolean = false

  /** 切换主选方案（重画折线 + 重新比对摄像头） */
  onSelectRoute: (index: number) => void = () => {}

  /** 开始应用内导航（沿规划路线跟踪进度，见 NavPanel） */
  onStartNavi: () => void = () => {}

  /** 关闭面板并退出路线模式（清除折线） */
  onClose: () => void = () => {}

  /**
   * 进入/退出编辑时把父组件的文字同步进草稿。
   * 只在 editingEnd 变化时同步（而不是监听 editingText），
   * 否则用户每敲一个字父组件回写一次，草稿又被覆盖，光标会被拽回末尾。
   */
  private onEditingEndChanged(): void {
    this.editDraft = this.editingEnd === '' ? '' : this.editingText
  }

  /** 单条摄像头是否背向行进方向（背向的不算抓拍风险，列表置灰标注） */
  private isFacingAway(item: MatchedCamera): boolean {
    if (this.routes.length <= this.selectedIndex) {
      return false
    }
    return RouteService.isCameraFacingAway(
      this.routes[this.selectedIndex].polyline, item.alignedPosition, item.data.captureDirection)
  }

  /**
   * 起终点行：平时显示为一行的"起/终 标签 + 地点名 + 编辑箭头"，
   * 点击后原地切换成输入框 + 建议列表，不弹新页面。
   *
   * 为什么原地编辑而不是弹窗：改起点往往是想"我刚才说的那个路口"，
   * 弹窗会盖住地图，看不到周边路名；原地编辑时地图仍然可见。
   */
  @Builder
  EndpointRow(which: string, tag: string, tagColor: string, value: string) {
    Column() {
      Row() {
        Text(tag)
          .fontSize(11)
          .fontColor('#FFFFFF')
          .width(18)
          .height(18)
          .textAlign(TextAlign.Center)
          .borderRadius(9)
          .backgroundColor(tagColor)

        if (this.editingEnd === which) {
          // 用本地 draft 做输入缓冲，不回绑 editingText：
          // 受控写法（text 绑父组件的 @Prop）下父组件每次 onChange 回写都会触发
          // TextInput 重设文本，中文输入法组合期间光标会跳到末尾，打着打着字序就乱了。
          // 这里 text 只在进入编辑那一刻取初值，之后交给 draft 自己维护。
          TextInput({ text: this.editDraft, placeholder: which === 'origin'
            ? '起点（留空则用当前位置）' : '终点' })
            .placeholderColor(COLOR_TEXT_MUTED)
            .fontColor(COLOR_TEXT_PRIMARY)
            .fontSize(TEXT_CAPTION_SMALL)
            .backgroundColor(Color.Transparent)
            .padding(0)
            .layoutWeight(1)
            .height(30)
            .margin({ left: 8 })
            .enterKeyType(EnterKeyType.Done)
            .onChange((v: string) => {
              this.editDraft = v
              this.onEditTextChange(v)
            })
            .onSubmit(() => {
              this.onConfirmEndpoint(which, this.editDraft)
            })

          Text('确定')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_BRAND_BUTTON)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .onClick(() => {
              this.onConfirmEndpoint(which, this.editDraft)
            })

          Text('✕')
            .fontSize(13)
            .fontColor(COLOR_TEXT_MUTED)
            .width(24)
            .height(24)
            .textAlign(TextAlign.Center)
            .margin({ left: 4 })
            .onClick(() => {
              this.onCancelEdit()
            })
        } else {
          Text(value.length > 0 ? value : (which === 'origin' ? '当前位置' : '未设置'))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(value.length > 0 ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .margin({ left: 8 })

          if (this.canEditEndpoints) {
            Text('修改')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .onClick(() => {
                this.onEditEndpoint(which)
              })
          }
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ top: 6, bottom: 6 })

      // 编辑态建议：当前位置 + 历史/常用地点，点一条直接确定
      if (this.editingEnd === which) {
        Column() {
          if (which === 'origin') {
            Row() {
              Text('◎')
                .fontSize(12)
                .fontColor(COLOR_STATUS_SUCCESS)
              Text('使用我的位置')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_PRIMARY)
                .margin({ left: 6 })
            }
            .width('100%')
            .padding({ left: 26, top: 7, bottom: 7 })
            .onClick(() => {
              this.onUseMyLocation()
            })
          }

          if (this.editSuggestions.length > 0) {
            Divider()
              .strokeWidth(0.5)
              .color(COLOR_BORDER_TEXT)
              .margin({ left: 26 })

            ForEach(this.editSuggestions.slice(0, 5), (s: string) => {
              Row() {
                Text('⌕')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_MUTED)
                  .margin({ top: -2, right: 6 })
                Text(s)
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 26, top: 7, bottom: 7 })
              .onClick(() => {
                // 先把选中的文字落进草稿，再提交：输入框与最终生效的终点保持一致
                this.editDraft = s
                this.onConfirmEndpoint(which, s)
              })
            }, (s: string) => s)
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .margin({ bottom: 4 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
  }

  /** 清单单行：名称 / 执法类型（含"停拍""背向"标注）/ 距路线距离 */
  @Builder
  CameraListRow(item: MatchedCamera) {    Row() {
      Text(item.data.title)
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(this.isFacingAway(item) ? COLOR_TEXT_MUTED : COLOR_TEXT_PRIMARY)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      Text(this.cameraTypeText(item)
        + (item.data.pointStatus !== undefined
        && item.data.pointStatus === CameraPointStatus.INACTIVE ? '（停拍）' : '')
        + (this.isFacingAway(item) ? '（背向）' : ''))
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(this.isFacingAway(item)
          ? COLOR_TEXT_MUTED
          : (item.data.pointStatus !== undefined
          && item.data.pointStatus === CameraPointStatus.INACTIVE
            ? COLOR_CAMERA_STOPPED : COLOR_STATUS_WARNING))
        .margin({ left: 8 })

      Text('距路线 ' + Math.round(item.distanceMeters) + '米')
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_MUTED)
        .margin({ left: 8 })
    }
    .width('100%')
    .padding({ top: 5, bottom: 5 })
  }

  private cameraTypeSummary(): string {
    const counts: Record<string, number> = {}
    for (let i = 0; i < this.matchedCameras.length; i++) {
      const types: EnforcementType[] | undefined = this.matchedCameras[i].data.enforcementTypes
      if (types === undefined) {
        continue
      }
      for (let t = 0; t < types.length; t++) {
        const label: string = enforcementTypeLabel(types[t])
        counts[label] = (counts[label] !== undefined ? counts[label] : 0) + 1
      }
    }
    const parts: string[] = []
    const labels: string[] = Object.keys(counts)
    for (let i = 0; i < labels.length; i++) {
      parts.push(labels[i] + ' ' + counts[labels[i]])
    }
    return parts.join(' · ')
  }

  build() {
    if (this.visible) {
      Stack({ alignContent: Alignment.Bottom }) {
        // 底部半屏面板：不铺全屏遮罩（地图与路线画线保持可见，面板上方空白
        // 透传给地图可拖动）；内容超过最高高度时整体滚动
        Scroll() {
          Column() {
          Row() {
            Text('路线规划')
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

          // 起终点：各自一行，点击进入编辑（改起点 / 改终点）
          this.EndpointRow('origin', '起', COLOR_STATUS_SUCCESS, this.originLabel)
          this.EndpointRow('destination', '终', COLOR_STATUS_ERROR, this.destinationName)

          // 规划结论横幅：常驻、不自动消失，让用户一眼确认这次到底成没成
          if (this.resultText !== '') {
            Row() {
              Divider()
                .vertical(true)
                .strokeWidth(3)
                .height(16)
                .color(this.resultOk ? COLOR_STATUS_SUCCESS : COLOR_STATUS_WARNING)
                .margin({ right: 8 })

              Text(this.resultText)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(this.resultOk ? COLOR_STATUS_SUCCESS : COLOR_STATUS_WARNING)
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
                .maxLines(3)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .margin({ top: 8 })
          }

          if (this.loading) {
            Text('正在规划路线…（定位、路径规划与坐标对齐需要一点时间）')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 14 })
          } else if (this.message !== '') {
            Text(this.message)
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_STATUS_ERROR)
              .width('100%')
              .margin({ top: 14 })
          } else {
            // 方案列表：横向滚动。方案数受规避重规划影响（最多 4 条），
            // 固定一行会把"开始导航"顶出面板可点区域，横滑更稳。
            Scroll() {
              Row({ space: 8 }) {
              ForEach(this.routes, (route: RoutePlanItem, index: number) => {
                Column() {
                  Row({ space: 5 }) {
                    Text(this.routeName(route, index))
                      .fontSize(TEXT_CAPTION_SMALL)
                      .fontColor(index === this.selectedIndex
                        ? COLOR_TEXT_BRAND_BUTTON : COLOR_TEXT_PRIMARY)
                      .fontWeight(FontWeight.Medium)

                    if (route.isAvoiding) {
                      Text('全程无拍摄点')
                        .fontSize(TEXT_CAPTION_SMALL - 3)
                        .fontColor(COLOR_STATUS_SUCCESS)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .backgroundColor(COLOR_BUTTON_BACKGROUND)
                        .borderRadius(4)
                    } else if (route.cameraCount === 0) {
                      Text('无拍摄点')
                        .fontSize(TEXT_CAPTION_SMALL - 3)
                        .fontColor(COLOR_STATUS_SUCCESS)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .backgroundColor(COLOR_BUTTON_BACKGROUND)
                        .borderRadius(4)
                    } else if (route.cameraCount > 0) {
                      Text('途经' + route.cameraCount + '点')
                        .fontSize(TEXT_CAPTION_SMALL - 3)
                        .fontColor(COLOR_STATUS_WARNING)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .backgroundColor(COLOR_BUTTON_BACKGROUND)
                        .borderRadius(4)
                    }
                  }

                  Text(formatDistanceM(route.distanceMeters) + ' · ' + formatDurationS(route.durationSeconds))
                    .fontSize(TEXT_CAPTION_SMALL - 1)
                    .fontColor(index === this.selectedIndex
                      ? COLOR_TEXT_BRAND_BUTTON : COLOR_TEXT_SECONDARY)
                    .margin({ top: 3 })
                }
                .padding({ left: 10, right: 10, top: 7, bottom: 7 })
                .backgroundColor(index === this.selectedIndex ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .border({
                  width: index === this.selectedIndex ? 0 : 0.5,
                  color: COLOR_BORDER_TEXT
                })
                .onClick(() => {
                  if (index !== this.selectedIndex) {
                    this.onSelectRoute(index)
                  }
                })
              }, (route: RoutePlanItem, index: number) => index + '-' + route.distanceMeters)
              }
              .padding({ top: 2, bottom: 2 })
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
            .margin({ top: 10 })

            // 主选方案补充信息：红绿灯数 / 目的地限行
            Row() {
              Text('途经红绿灯 ' + (this.routes.length > this.selectedIndex
                && this.routes[this.selectedIndex].trafficLightCount >= 0
                ? this.routes[this.selectedIndex].trafficLightCount : '未知') + ' 个')
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)

              if (this.routes.length > this.selectedIndex
                && this.routes[this.selectedIndex].destinationRestricted) {
                Text('目的地处于限行区域')
                  .fontSize(TEXT_CAPTION_SMALL - 1)
                  .fontColor(COLOR_STATUS_WARNING)
                  .margin({ left: 12 })
              }
            }
            .width('100%')
            .margin({ top: 8 })

            // 途经拍摄点比对
            Column() {
              if (this.matchedCameras.length === 0) {
                Text('途经拍摄点：无（所选路线 ' + ROUTE_CAMERA_THRESHOLD_M + ' 米范围内未发现内置拍摄点位）')
                  .fontSize(TEXT_CAPTION_SMALL - 1)
                  .fontColor(COLOR_TEXT_MUTED)
                  .width('100%')
              } else {
                Text('途经拍摄点 ' + this.matchedCameras.length + ' 个（'
                  + this.cameraTypeSummary() + '）')
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')

                // 上面徽标只数"可能被拍到的"（同向/斜向、双向，排除背对镜头的），
                // 清单列的是范围内全部设备，包括拍不到本方向的，两者数量可能不同，这里说明一句
                Text('清单为路线 ' + ROUTE_CAMERA_THRESHOLD_M + ' 米内全部设备；标注"背向"的不会拍到本行程方向')
                  .fontSize(TEXT_CAPTION_SMALL - 2)
                  .fontColor(COLOR_TEXT_MUTED)
                  .width('100%')
                  .margin({ top: 2, bottom: 4 })

                Column() {
                  ForEach(this.matchedCameras, (item: MatchedCamera) => {
                    this.CameraListRow(item)
                  }, (item: MatchedCamera) => item.data.id + '-' + Math.round(item.distanceMeters))
                }
                .width('100%')
                .margin({ top: 4 })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ top: 12 })
            .padding({
              left: 10,
              right: 10,
              top: 8,
              bottom: 8
            })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)

            Text('比对说明：基于内置点位数据集与路线折线的近似比对（' + ROUTE_CAMERA_THRESHOLD_M
              + ' 米范围），仅供参考，不构成执法位置结论。')
              .fontSize(TEXT_CAPTION_SMALL - 2)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 8 })

            Text('自动规避说明："规避路线"由绕行途经点重新规划生成，或在已有备选方案本身更干净时直接复用；未能完全避开时展示最优尝试路线，地图红圈标出仍无法避开的拍摄点。进入应用内导航时按所选方案跟踪进度（花瓣地图不支持途经点，改由花瓣地图导航会按它自己的路线走）。')
              .fontSize(TEXT_CAPTION_SMALL - 2)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .margin({ top: 4 })

            // 开始导航：进入应用内导航（沿规划路线跟踪进度）；真行车引导仍交给花瓣地图
            Text('开始导航')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_TEXT_BRAND_BUTTON)
              .fontWeight(FontWeight.Medium)
              .width('100%')
              .textAlign(TextAlign.Center)
              .padding({ top: 10, bottom: 10 })
              .backgroundColor(COLOR_ACCENT)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .margin({ top: 12 })
              .onClick(() => {
                this.onStartNavi()
              })

            Text('本应用提供路线规划与拍摄点比对，应用内导航仅跟踪沿路线进度，行车引导由花瓣地图完成。')
              .fontSize(TEXT_CAPTION_SMALL - 2)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: 6 })
          }
          }
          .width('100%')
          .padding({
            left: SPACE_PAGE_PADDING + 4,
            right: SPACE_PAGE_PADDING + 4,
            top: 18,
            bottom: 26
          })
        }
        .width('100%')
        .constraintSize({ maxHeight: Math.round(ROUTE_PANEL_MAX_HEIGHT_RATIO * 100) + '%' })
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
        // 高度由内容决定，最高不超过屏高 55%：方案少时面板矮、不挡地图，
        // 内容多时整体滚动（"开始导航"仍可滚到，不会因裁切而点不到）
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

  /** 方案名：规避路线固定叫"规避路线"，其余按非规避顺序编号（方案一/二/三…） */
  private routeName(route: RoutePlanItem, index: number): string {
    if (route.isAvoiding) {
      return '规避路线'
    }
    let plainIndex: number = 0
    for (let i = 0; i < index && i < this.routes.length; i++) {
      if (!this.routes[i].isAvoiding) {
        plainIndex++
      }
    }
    return ROUTE_NAMES.length > plainIndex ? ROUTE_NAMES[plainIndex] : '方案' + (plainIndex + 1)
  }

  /** 单个途经点位的执法类型串（如"六环内进京证 + 高峰期限行"） */
  private cameraTypeText(item: MatchedCamera): string {
    const types: EnforcementType[] | undefined = item.data.enforcementTypes
    if (types === undefined || types.length === 0) {
      return '拍摄点'
    }
    let text: string = ''
    for (let i = 0; i < types.length; i++) {
      text += (i > 0 ? ' + ' : '') + enforcementTypeLabel(types[i])
    }
    return text
  }
}
