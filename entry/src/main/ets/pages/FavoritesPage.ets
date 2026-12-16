/**
 * 京行 - 收藏页
 *
 * 展示本地持久化的收藏列表：
 *   - 点击收藏项 → 跳回地图定位并弹出信息卡（仅当收藏项带 position）
 *   - 行内「路线 / 导航」快捷按钮 → 跳回地图并触发对应动作
 *   - 左划删除（与点击右侧"取消"等价）
 *
 * 老数据兼容：v1.0.0(5) 之前的收藏项没有 position 字段，
 * 这些项只显示标题 + 取消按钮，不显示定位/路线/导航入口。
 */

import { PageHeader } from '../components/PageHeader'
import { EmptyState } from '../components/EmptyState'
import { ToastTip } from '../components/ToastTip'
import { FavoriteItem, FavoriteType, favoriteTypeLabel } from '../models/FavoriteModel'
import { PENDING_ROUTE_NAV, RouteNavRequest } from '../services/RouteSnapshotService'
import { RouteHistoryView } from './RouteHistoryPage'
import { favoriteService } from '../services/FavoriteService'
import { requireLoginForNavi, requireLoginForRoute } from '../services/HuaweiAccountService'
import {
  COLOR_ACCENT,
  COLOR_CARD_BACKGROUND,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_SUCCESS,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_FLOATING_NAV_RESERVED,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION_SMALL,
  TEXT_NAV
} from '../utils/AppTheme'

/** 与 Index.selectedTab 一致：收藏 Tab 下标为 1 */
const TAB_FAVORITES: number = 1

/**
 * 「待执行动作」标记：写入 AppStorage 的 pendingFocusAction 字段，
 * MapPage 消费后根据它决定是"只定位"还是"定位后立刻规划/导航"。
 */
export enum PendingFocusAction {
  /** 只定位 + 弹信息卡（默认） */
  LOCATE = 'locate',
  /** 定位 + 立刻发起路线规划（弹出"开始规划"面板） */
  PLAN_ROUTE = 'plan_route',
  /** 定位 + 立刻开始导航 */
  START_NAV = 'start_nav'
}

@Component
export struct FavoritesPage {
  @State items: FavoriteItem[] = []

  /** 顶部分段：0 = 收藏，1 = 规划历史 */
  @State private topTab: number = 0

  /** TabContent 保活，aboutToAppear 只执行一次；每次切回收藏页都重读共享单例 */
  @StorageProp('selectedTab') @Watch('onSelectedTabChanged') selectedTab: number = 0

  @State toastVisible: boolean = false
  @State toastMessage: string = ''
  @State toastIsError: boolean = false
  private toastTimer: number = -1

  aboutToAppear(): void {
    this.items = favoriteService.list()
  }

  private onSelectedTabChanged(): void {
    if (this.selectedTab === TAB_FAVORITES) {
      this.items = favoriteService.list()
    }
  }

  aboutToDisappear(): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
    }
  }

  private showToast(message: string, isError: boolean): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
    }
    this.toastMessage = message
    this.toastIsError = isError
    this.toastVisible = true
    this.toastTimer = setTimeout(() => {
      this.toastVisible = false
      this.toastTimer = -1
    }, 2400)
  }

  private async onRemove(item: FavoriteItem): Promise<void> {
    const ok: boolean = await favoriteService.remove(item.id)
    this.items = favoriteService.list()
    if (ok) {
      this.showToast('已取消收藏「' + item.title + '」', false)
    } else {
      this.showToast('取消收藏失败，请稍后重试', true)
    }
  }

  /**
   * 跳回地图页 + 消费收藏项。
   *
   * 【动作分发】action 决定 MapPage 消费时只定位，还是顺路触发规划/导航。
   * 两阶段写入 AppStorage：先写动作、再写收藏项，保证 MapPage 拿到时两者一致
   * （@StorageProp 的回调是逐字段触发的，分开写不会读到错位组合）。
   *
   * 【为什么先切 Tab 再写】TabContent 保活：地图页 fromIndex !== 0 时处于
   * "已创建但不可见"状态，@StorageProp 不会触发 aboutToAppear。先切 Tab
   * 让 MapPage 进入可见，aboutToAppear 触发时槽位已经备好，消费一次到位。
   */
  private jumpToMap(item: FavoriteItem, action: PendingFocusAction): void {
    if (item.position === undefined) {
      this.showToast('该收藏没有位置信息，无法定位', true)
      return
    }
    // 登录门槛：路线规划/导航是登录后功能。在这里拦而不是等地图页拦，
    // 是因为收藏页可以直接把人送到登录入口——省掉"跳地图→被提示→再自己找我的页"一圈。
    // 两个动作分开判：文案必须对得上用户点的那个按钮。
    if (action === PendingFocusAction.PLAN_ROUTE && !requireLoginForRoute(true)) {
      return
    }
    if (action === PendingFocusAction.START_NAV && !requireLoginForNavi(true)) {
      return
    }
    AppStorage.setOrCreate('pendingFocusAction', action)
    AppStorage.setOrCreate('pendingFocusFavorite', JSON.stringify(item))
    // 通过 AppStorage 反向控制 Index 的 selectedTab（@StorageLink 双向同步）
    AppStorage.setOrCreate('selectedTab', 0)
  }

  /**
   * 路线收藏专用：直接用收藏时存下的折线开始导航，**不再请求规划**。
   *
   * 设计初衷就是"这条路我认了，下次照走"——重新规划可能算出别的路、
   * 甚至失败（上一版就是这么被吐槽的）。所以这里只把快照名交给地图页，
   * 由它读文件装进 routeItems 后直接开跑。
   */
  private startSavedRoute(item: FavoriteItem): void {
    if (!requireLoginForNavi(true)) {
      return
    }
    if (item.route === undefined || item.route.snapshot.length === 0) {
      this.showToast('这条收藏缺少路线数据，请重新规划后再收藏', true)
      return
    }
    const req: RouteNavRequest = {
      snapshotId: item.route.snapshot,
      destName: item.title
    }
    AppStorage.setOrCreate(PENDING_ROUTE_NAV, JSON.stringify(req))
    AppStorage.setOrCreate('selectedTab', 0)
  }

  private typeBadgeColor(type: FavoriteType): ResourceColor {
    if (type === FavoriteType.ROAD) {
      return COLOR_ACCENT
    }
    return type === FavoriteType.PLACE ? COLOR_ACCENT : COLOR_STATUS_SUCCESS
  }

  /** 左划露出的删除按钮（与右侧"取消"等价） */
  @Builder
  private deleteSwipe(item: FavoriteItem) {
    Row() {
      Text('删除')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_ON_COLOR)
        .padding({ left: 18, right: 18, top: 10, bottom: 10 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_STATUS_ERROR)
    .borderRadius(SIZE_CARD_RADIUS)
    .justifyContent(FlexAlign.End)
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
    .onClick(() => {
      this.onRemove(item)
    })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        PageHeader({
          title: this.topTab === 0 ? '我的收藏' : '规划历史',
          subtitle: this.topTab === 0
            ? (this.items.length > 0
              ? '共 ' + this.items.length + ' 条收藏'
              : '收藏常用地点和关注的监控点位')
            : '规划过的路线都记在这里，可一键重新规划'
        })

        // 分段控件：收藏 / 规划历史。两个都是"回顾与复用"，
        // 放同一个 tab 里用分段切换，比多占一个底部导航位更克制。
        Row() {
          Text('收藏')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(this.topTab === 0 ? COLOR_TEXT_ON_COLOR : COLOR_TEXT_SECONDARY)
            .fontWeight(this.topTab === 0 ? FontWeight.Medium : FontWeight.Normal)
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            // 可点分段项：热区高度按 40vp 下限，不再用上下 7 的 padding 凑
            .height(SIZE_ICON_TOUCH)
            .backgroundColor(this.topTab === 0 ? COLOR_ACCENT : Color.Transparent)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.topTab = 0
            })

          Text('规划历史')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(this.topTab === 1 ? COLOR_TEXT_ON_COLOR : COLOR_TEXT_SECONDARY)
            .fontWeight(this.topTab === 1 ? FontWeight.Medium : FontWeight.Normal)
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(SIZE_ICON_TOUCH)
            .backgroundColor(this.topTab === 1 ? COLOR_ACCENT : Color.Transparent)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.topTab = 1
            })
        }
        .width('calc(100% - ' + (SPACE_PAGE_PADDING * 2) + 'vp)')
        .padding(3)
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_BUTTON_RADIUS)
        .margin({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, bottom: 10 })

        if (this.topTab === 1) {
          RouteHistoryView()
            .layoutWeight(1)
        } else if (this.items.length > 0) {
          List({ space: 10 }) {
            ForEach(this.items, (item: FavoriteItem) => {
              ListItem() {
                Row() {
                  Column() {
                    Row() {
                      Text(favoriteTypeLabel(item.type))
                        .fontSize(TEXT_NAV)
                        .fontColor(this.typeBadgeColor(item.type))
                        .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        .borderRadius(4)
                        .border({ width: 0.5, color: this.typeBadgeColor(item.type) })

                      Text(item.title)
                        .fontSize(TEXT_BODY)
                        .fontColor(COLOR_TEXT_PRIMARY)
                        .margin({ left: 8 })
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }

                    Text(item.subtitle)
                      .fontSize(TEXT_CAPTION_SMALL)
                      .fontColor(COLOR_TEXT_MUTED)
                      .margin({ top: 5 })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })

                    // 快捷动作行：仅当收藏项带位置时才显示
                    if (item.position !== undefined) {
                      Row() {
                        Text('◎ 定位')
                          .fontSize(TEXT_CAPTION_SMALL)
                          .fontColor(COLOR_ACCENT)
                          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                          .backgroundColor(COLOR_CARD_BACKGROUND)
                          .borderRadius(SIZE_BUTTON_RADIUS)
                          .border({ width: 0.5, color: COLOR_ACCENT })
                          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                          .onClick(() => {
                            this.jumpToMap(item, PendingFocusAction.LOCATE)
                          })

                        if (item.type !== FavoriteType.ROUTE) {
                          Text('↗ 路线')
                            .fontSize(TEXT_CAPTION_SMALL)
                            .fontColor(COLOR_ACCENT)
                            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                            .backgroundColor(COLOR_CARD_BACKGROUND)
                            .borderRadius(SIZE_BUTTON_RADIUS)
                            .border({ width: 0.5, color: COLOR_ACCENT })
                            .margin({ left: 8 })
                            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                            .onClick(() => {
                              this.jumpToMap(item, PendingFocusAction.PLAN_ROUTE)
                            })
                        }

                        Text('▶ 导航')
                          .fontSize(TEXT_CAPTION_SMALL)
                          .fontColor(COLOR_STATUS_SUCCESS)
                          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                          .backgroundColor(COLOR_CARD_BACKGROUND)
                          .borderRadius(SIZE_BUTTON_RADIUS)
                          .border({ width: 0.5, color: COLOR_STATUS_SUCCESS })
                          .margin({ left: 8 })
                          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                          .onClick(() => {
                            // 路线收藏走"直接开跑"，地点/点位收藏仍走原逻辑
                            if (item.type === FavoriteType.ROUTE) {
                              this.startSavedRoute(item)
                            } else {
                              this.jumpToMap(item, PendingFocusAction.START_NAV)
                            }
                          })
                      }
                      .width('100%')
                      .margin({ top: 8 })
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Text('取消')
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(COLOR_STATUS_ERROR)
                    .padding({ left: 12, right: 4, top: 8, bottom: 8 })
                    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                    .onClick(() => {
                      this.onRemove(item)
                    })
                }
                .width('100%')
                .padding(14)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_CARD_RADIUS)
              }
              // 【滑动删除】与右侧"取消"等价，移动端列表的常规交互。
              // 注意：builder 不能是内联箭头函数直接写 UI，必须是 @Builder 方法调用。
              .swipeAction({
                end: {
                  builder: (): void => {
                    this.deleteSwipe(item)
                  }
                }
              })
            }, (item: FavoriteItem) => item.id)
          }
          .width('calc(100% - ' + (SPACE_PAGE_PADDING * 2) + 'vp)')
          .layoutWeight(1)
          .contentEndOffset(SIZE_FLOATING_NAV_RESERVED + 12)
          // 收藏为空或不满一屏时也能拉出回弹：边界反馈是上架 UX 检测项
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .margin({
            left: SPACE_PAGE_PADDING,
            right: SPACE_PAGE_PADDING
          })
        } else {
          // 空态也必须能拉出回弹：列表不存在时页面上没有任何可滚容器，
          // 手指下滑一点反馈都没有，正是上架 UX 检测项「滑动过界反馈」判不过的形态。
          Scroll() {
            Column() {
              EmptyState({
                icon: '☆',
                title: '暂时没有收藏内容',
                description: '在地图上点开摄像头详情，或长按地图选点，即可加入收藏'
              })
            }
            .width('100%')
            .height('100%')
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
      }
      .width('100%')
      .layoutWeight(1)

      ToastTip({
        message: this.toastMessage,
        visible: this.toastVisible,
        isError: this.toastIsError
      })
        .margin({ bottom: 24 + SIZE_FLOATING_NAV_RESERVED })
    }
    .width('100%')
    .layoutWeight(1)
  }
}
