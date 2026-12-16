/**
 * 京行 - 路线规划历史（收藏页内的一个分区视图）
 *
 * 【为什么并进收藏页而不是单独一个 tab】历史是"以前去过哪"，收藏是"常用的地方"，
 * 两者都是回顾与复用，用户找它们的心智是同一个（"我要去个老地方"）。
 * 单开一个 tab 会让底部导航从 3 项变 4 项，挤且分散。
 *
 * 【为什么做成 @Component 而不是 @Entry 页面】它现在是收藏页里的一块内容，
 * 跟着收藏页的生命周期走；路由页那套返回按钮/整屏背景在这里都没有意义。
 *
 * 数据来源：routeHistoryService（Preferences 元数据）。
 * 折线本体不在这里——历史只负责"回看 + 重新规划"，
 * "直接导航"要靠收藏时存下的快照（RouteSnapshotService）。
 *
 * 跨页通信沿用项目已有的 AppStorage 槽位机制：
 * 写入 pendingRouteReplan 后切回地图 tab，地图页 @StorageProp + @Watch 消费。
 */

import {
  COLOR_ACCENT,
  COLOR_BUTTON_BACKGROUND,
  COLOR_CARD_BACKGROUND,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_FLOATING_NAV_RESERVED,
  SPACE_PAGE_PADDING,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'
import {
  PENDING_ROUTE_REPLAN,
  RouteHistoryItem,
  RouteReplanRequest,
  routeHistoryService
} from '../services/RouteHistoryService'

/** 距离格式化：850米 / 12.5公里 */
function formatDistanceM(m: number): string {
  if (!isFinite(m) || m <= 0) {
    return '--'
  }
  return m >= 1000 ? (m / 1000).toFixed(1) + '公里' : Math.round(m) + '米'
}

/** 时长格式化：35分钟 / 1小时12分 */
function formatDurationS(s: number): string {
  if (!isFinite(s) || s <= 0) {
    return '--'
  }
  const totalMin: number = Math.max(1, Math.round(s / 60))
  if (totalMin < 60) {
    return totalMin + '分钟'
  }
  const h: number = Math.floor(totalMin / 60)
  const m: number = totalMin % 60
  return m === 0 ? h + '小时' : h + '小时' + m + '分'
}

/** 时间格式化：今天 14:05 / 11-18 09:30 */
function formatPlannedAt(ts: number): string {
  if (!isFinite(ts) || ts <= 0) {
    return ''
  }
  const d: Date = new Date(ts)
  const now: Date = new Date()
  const hh: string = d.getHours() < 10 ? '0' + d.getHours() : String(d.getHours())
  const mm: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : String(d.getMinutes())
  const sameDay: boolean = d.getFullYear() === now.getFullYear()
    && d.getMonth() === now.getMonth() && d.getDate() === now.getDate()
  if (sameDay) {
    return '今天 ' + hh + ':' + mm
  }
  const mo: string = (d.getMonth() + 1) < 10 ? '0' + (d.getMonth() + 1) : String(d.getMonth() + 1)
  const dd: string = d.getDate() < 10 ? '0' + d.getDate() : String(d.getDate())
  return mo + '-' + dd + ' ' + hh + ':' + mm
}

@Component
export struct RouteHistoryView {
  @State private items: RouteHistoryItem[] = []
  /** 轻提示（清空成功），2 秒后自动消失 */
  @State private toast: string = ''

  /**
   * 历史版本信号：收藏页常驻不重建，aboutToAppear 只跑一次。
   * 地图页记完新历史后写这个值，这里 @Watch 重新读服务。
   */
  @StorageProp('routeHistoryVersion') @Watch('onHistoryVersionChanged')
  private historyVersion: number = 0

  aboutToAppear(): void {
    this.reload()
  }

  private onHistoryVersionChanged(): void {
    this.reload()
  }

  private reload(): void {
    this.items = routeHistoryService.list()
  }

  private showToast(text: string): void {
    this.toast = text
    setTimeout((): void => {
      this.toast = ''
    }, 2000)
  }

  /** 带着终点回地图页重算（起点按当前规则重取，不沿用旧起点） */
  private replan(item: RouteHistoryItem): void {
    const req: RouteReplanRequest = {
      destName: item.destName,
      destLat: item.destLat,
      destLng: item.destLng,
      destCoord: item.destCoord,
      originLabel: item.originLabel,
      originLat: item.originLat,
      originLng: item.originLng,
      // 上次用过的手动途经点原样带回去：默认算路算不出那条路，
      // 这几个点就是复现它的唯一办法。
      viaWaypoints: item.viaWaypoints
    }
    AppStorage.setOrCreate(PENDING_ROUTE_REPLAN, JSON.stringify(req))
    AppStorage.setOrCreate('selectedTab', 0)
  }

  private async clearAll(): Promise<void> {
    await routeHistoryService.clear()
    this.items = []
    this.showToast('已清空规划历史')
  }

  /** 清空前二次确认：清空不可恢复，误触一次就丢掉全部历史 */
  private confirmClearAll(): void {
    this.getUIContext().showAlertDialog({
      title: '清空规划历史',
      message: '将清空全部 ' + this.items.length + ' 条记录，清空后无法恢复。',
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '清空',
        fontColor: '#D8483B',
        action: ():void => {
          this.clearAll().catch((): void => {
            this.showToast('清空失败，请稍后重试')
          })
        }
      }
    })
  }

  /** 卡片 key：一条记录 = 一次规划，key 由服务生成，缺了用时间戳兜底 */
  private cardKey(item: RouteHistoryItem): string {
    const k: string = item.key !== undefined ? item.key : ''
    return 'rh-' + k + '-' + item.plannedAt
  }

  /** 卡片第二行：成与不成读的东西不一样，不能都写"途经 N 处" */
  private metaText(item: RouteHistoryItem): string {
    const dist: string = formatDurationS(item.durationSeconds) + ' · '
      + formatDistanceM(item.distanceMeters)
    const tail: string = item.cameraCount > 0
      ? (item.ok ? ' · 途经 ' + item.cameraCount + ' 处' : ' · 未避开 ' + item.cameraCount + ' 处')
      : ''
    const via: string = (item.viaWaypoints !== undefined && item.viaWaypoints.length > 0)
      ? ' · 含 ' + item.viaWaypoints.length + ' 个途经点' : ''
    return dist + tail + via
  }

  /** 单条历史卡片 */
  @Builder
  HistoryCard(item: RouteHistoryItem) {
    Column() {
      Row() {
        Column() {
          Text(item.destName)
            .fontSize(TEXT_CAPTION + 1)
            .fontColor(COLOR_TEXT_PRIMARY)
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Text(this.metaText(item))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
            .margin({ top: 3 })
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text(formatPlannedAt(item.plannedAt))
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
          .margin({ left: 8 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      // 成败靠颜色分辨：失败那行摘要走警示色，扫列表时不用逐字读
      if (item.summary.length > 0) {
        Text(item.summary)
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(item.ok ? COLOR_TEXT_MUTED : COLOR_STATUS_WARNING)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 6 })
          .width('100%')
      }

      // 【为什么只剩一个按钮】这里原本还有一句灰字"在地图上规划成功后可收藏这条路线"，
      // 每张卡片都挂一遍——同一句话重复 N 遍，又和唯一的操作按钮抢注意力，
      // 读起来像"这里什么都没有"的免责声明。收藏入口本来就在路线面板里
      // （只有那里才有折线本体，才能存成可"直接导航"的快照），
      // 历史卡片只需要"回看 + 重新规划"这一件事，不需要解释自己为什么没有收藏。
      Row() {
        // 失败那条是"再试一次"：同一起终点、同一批途经点原样重算，
        // 换个时段点位数据可能已经变了，值得再算一遍。
        Text(item.ok ? '重新规划' : '再试一次')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_ACCENT)
          .padding({ left: 14, right: 14, top: 6, bottom: 6 })
          .backgroundColor(COLOR_BUTTON_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.replan(item)
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .margin({ top: 10 })
    }
    .width('100%')
    .padding(14)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ bottom: 10 })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        if (this.items.length > 0) {
          Row() {
            Text('最近 ' + this.items.length + ' 条')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_TEXT_MUTED)
              .layoutWeight(1)

            Text('清空')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_TEXT_MUTED)
              .padding({ left: 10, right: 4, top: 4, bottom: 4 })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.confirmClearAll()
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .margin({ bottom: 8 })
        }

        if (this.items.length === 0) {
          // 空态也必须能拉出回弹：列表不存在时页面上没有任何可滚容器，
          // 手指下滑一点反馈都没有，正是上架 UX 检测项「滑动过界反馈」判不过的形态。
          Scroll() {
            Column() {
              Text('还没有规划过路线')
                .fontSize(TEXT_CAPTION + 1)
                .fontColor(COLOR_TEXT_SECONDARY)
              Text('在地图上选一个终点，规划一次就会记在这里')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_MUTED)
                .margin({ top: 6 })
            }
            .width('100%')
            .padding({ top: 60 })
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        } else {
          List({ space: 0 }) {
            ForEach(this.items, (item: RouteHistoryItem) => {
              ListItem() {
                this.HistoryCard(item)
              }
            }, (item: RouteHistoryItem): string => this.cardKey(item))
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .contentEndOffset(SIZE_FLOATING_NAV_RESERVED + 12)
          // 规划历史为空或不满一屏时也能拉出回弹：边界反馈是上架 UX 检测项
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
      }
      .width('100%')
      .height('100%')
      .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING })

      if (this.toast.length > 0) {
        Text(this.toast)
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_PRIMARY)
          .padding({ left: 16, right: 16, top: 10, bottom: 10 })
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .margin({ bottom: 24 + SIZE_FLOATING_NAV_RESERVED })
      }
    }
    .width('100%')
    .height('100%')
  }
}
