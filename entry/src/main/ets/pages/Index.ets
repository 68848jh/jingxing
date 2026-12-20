/**
 * 京行 - 应用入口
 *
 * 负责：Tab 切换（地图 / 收藏 / 我的）。
 *
 * 【道路页已下线】v1.0.0(5) 起移除"道路查询"Tab——RoadService 一直写死
 * 返回空结果（ROAD_DATA_AVAILABLE=false），是个从未接入真实数据的占位页，
 * 占着核心导航位还容易在应用市场审核时被认定为"未完成的功能"。
 * 后续若真要做，从 git 历史里翻回 RoadPage/RoadService/RoadFilter 重接数据源即可。
 */

import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { MapPage } from './MapPage'
import { FavoritesPage } from './FavoritesPage'
import { MinePage } from './MinePage'
import {
  DividerMode,
  HdsAnimationMode,
  HdsTabs,
  HdsTabsController,
  HdsTabsFloatingStyle,
  hdsMaterial
} from '@kit.UIDesignKit'
import { PrivacyConsentDialog } from '../components/PrivacyConsentDialog'
import {
  COLOR_ACCENT,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_NAV_INACTIVE,
  SIZE_NAV_BAR_HEIGHT,
  SIZE_NAV_BOTTOM_MARGIN,
  SIZE_NAV_ICON,
  TEXT_NAV
} from '../utils/AppTheme'
import { privacyConsentService } from '../services/PrivacyConsentService'
import { favoriteService } from '../services/FavoriteService'
import { cameraShotService } from '../services/CameraShotService'
import { routePlanModeService } from '../services/RoutePlanModeService'
import { permitStatusService } from '../services/PermitStatusService'
import { bjzSessionService } from '../services/BjzSessionService'
import { bjzRenewService } from '../services/BjzRenewService'
import { searchHistoryService } from '../services/SearchHistoryService'
import { routeHistoryService } from '../services/RouteHistoryService'
import { routeSnapshotService } from '../services/RouteSnapshotService'
import { onboardingTipService } from '../services/OnboardingTipService'
import { huaweiAccountService } from '../services/HuaweiAccountService'
import { remoteConfigService } from '../services/RemoteConfigService'
import {
  cameraDataUpdater,
  CameraUpdateResult,
  CameraUpdateNotice,
  NOTICE_KEY,
  NOTICE_PENDING_KEY
} from '../services/CameraDataUpdater'

const TAB_MAP: number = 0
const TAB_FAVORITES: number = 1
const TAB_MINE: number = 2

/** HdsTabs 底栏浮动材质：胶囊悬浮 + 系统沉浸玻璃（液态玻璃观感） */
const FLOATING_STYLE: HdsTabsFloatingStyle = {
  barWidth: { smallWidth: 280, mediumWidth: 300, largeWidth: 340 },
  barSideMargin: 16,
  barBottomMargin: SIZE_NAV_BOTTOM_MARGIN,
  systemMaterialEffect: {
    materialType: hdsMaterial.MaterialType.IMMERSIVE,
    materialLevel: hdsMaterial.MaterialLevel.EXQUISITE
  }
}

@Entry
@Component
struct Index {
  @State searchText: string = ''
  /**
   * 当前选中 Tab 下标。
   *
   * 【@StorageLink 而不是 @State】让子页（收藏页）可以通过
   * AppStorage.setOrCreate('selectedTab', 0) 主动切回地图页——
   * 例如收藏页点击"定位/路线/导航"时。Props 单项传递做不到这种"子页反向控制"。
   */
  @StorageLink('selectedTab') @Watch('syncFloatingBarVisibility') selectedTab: number = TAB_MAP
  /** 地图页底部抽屉（路线规划 / 导航面板）展开时自动收起悬浮底栏，避免遮挡面板底部按钮 */
  @StorageProp('mapBottomSheetActive') @Watch('syncFloatingBarVisibility') mapBottomSheetActive: boolean = false
  private tabsController: HdsTabsController = new HdsTabsController()
  private tabBarHidden: boolean = false
  /** 次级 Tab 首次访问才创建，之后继续保活。 */
  @State private favoritesVisited: boolean = false
  @State private mineVisited: boolean = false

  /**
   * 隐私政策同意状态（源在 PrivacyConsentService）。
   * privacyReady 为 false 时状态还没读盘完成，此时不能判断要不要弹窗，
   * 否则已同意的老用户每次启动都会被闪一下。
   *
   * 【@Watch 用来补做点位更新】更新检查会联网，联网会带出 IP，属于个人信息处理，
   * 必须等用户同意后才做。首次启动时 privacyAgreed 还是 false，1 秒后的定时器
   * 会跳过；用户点「同意并继续」后由这个 @Watch 把检查补上。
   */
  @StorageProp('privacyAgreed') @Watch('onPrivacyAgreedChanged') privacyAgreed: boolean = false
  @StorageProp('privacyReady') privacyReady: boolean = false
  /** 本次启动是否已经跑过点位更新检查（同意回调与定时器都可能触发，只跑一次） */
  private dataUpdateChecked: boolean = false
  private bjzRenewChecked: boolean = false

  aboutToAppear(): void {
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    // 隐私同意状态必须最先读：地图页一创建就会问引擎"能不能定位"，
    // 晚于它就等于默认按未同意处理（安全，但已同意用户会短暂不定位）。
    privacyConsentService.init(ctx).catch((err: Object): void => {
      console.error('privacy consent init failed: ' + String(err))
    })
    // 地图就绪前只保留首屏直接依赖的三项轻量状态。
    routePlanModeService.init(ctx)
    permitStatusService.init(ctx)
    remoteConfigService.init(ctx)
      .catch((err: Object): void => {
        console.error('remote config init failed: ' + String(err))
      })
    onboardingTipService.init(ctx)
      .catch((err: Object): void => {
        console.error('onboarding tip init failed: ' + String(err))
      })

    // 其余本地服务让出首帧；次级 Tab 首次打开前已完成初始化。
    setTimeout((): void => {
      favoriteService.init(ctx)
        .catch((err: Object): void => {
          console.error('favorite init failed: ' + String(err))
        })
      searchHistoryService.init(ctx)
        .catch((err: Object): void => {
          console.error('search history init failed: ' + String(err))
        })
      routeSnapshotService.init(ctx)
      routeHistoryService.init(ctx)
        .catch((err: Object): void => {
          console.error('route history init failed: ' + String(err))
        })
      huaweiAccountService.init(ctx)
      cameraShotService.init(ctx)
      // 进京证会话与自动续办开关先完成读盘，再检查是否需要续办。
      this.initBjzServices(ctx).catch((err: Object): void => {
        AppStorage.setOrCreate('bjzInitFailed', true)
      })
    }, 100)

    // 更新检查再晚一步，避免与底图、点位首次加载争用网络。
    // 未同意隐私政策时这里什么都不做，等用户点「同意并继续」后由
    // onPrivacyAgreedChanged 补跑（同意前不发任何请求）。
    setTimeout((): void => {
      this.checkCameraDataUpdate()
    }, 1000)

    // 【次级 Tab 预创建】懒创建省下的是启动时延，代价全压到"第一次点收藏/我的"那一下
    // （整帧要建页 + 布局，实测 36ms，明显比点完就出画面慢一档）。
    // 首帧早过了再补，启动和点击两头都不吃亏；两页分两次建，避免合成一个大任务。
    // 【为什么从 3s 提前到 1.2s】点位 JSON 解析已迁 TaskPool 线程，1 秒后的
    // 主线程基本空闲；而应用市场「点击响应时延」检测恰恰在启动后不久就开始
    // 连续点击，3 秒窗口内首次点收藏/我的 会把整页建在点击帧里。
    setTimeout((): void => {
      this.favoritesVisited = true
    }, 1200)
    setTimeout((): void => {
      this.mineVisited = true
    }, 1600)
  }

  private checkBjzRenew(): void {
    if (!this.privacyAgreed || this.bjzRenewChecked || AppStorage.get<boolean>('bjzServicesReady') !== true) {
      return
    }
    this.bjzRenewChecked = true
    if (!remoteConfigService.isPermitEnabled()) {
      return
    }
    bjzRenewService.autoRenewIfDue().catch((): void => {
      console.warn('bjz startup check failed')
    })
  }

  private async initBjzServices(ctx: common.Context): Promise<void> {
    await Promise.all([remoteConfigService.init(ctx), bjzSessionService.init(ctx), bjzRenewService.init(ctx)])
    AppStorage.setOrCreate('bjzServicesReady', true)
    this.checkBjzRenew()
  }

  /**
   * 点位数据检查：每次冷启动执行一次。
   *
   * 【为什么放在 Index 而不是 MapPage】语义是"打开 App 时"，
   * 入口页只执行一次；MapPage 在 Tabs 保活下不会重建，但用户可能
   * 一直停在收藏页，挂在 Index 上更贴近需求。
   *
   * 【不做回前台触发】切出去再回来太频繁，每次都要问一次服务器不值当；
   * 想立刻看效果走设置页的「检查点位数据更新」。
   *
   * 【结果怎么传给地图页】写 AppStorage 的 cameraDataVersion，
   * 与 userRole / pendingFocusFavorite 同一套跨页通信机制。
   * 只有真的换成新数据才写，避免无谓的重画。
   */
  private checkCameraDataUpdate(): void {
    // 【隐私门禁】点位更新要联网，联网会带出 IP；用户同意前一次请求都不发。
    // 同意后由 onPrivacyAgreedChanged 补跑，所以这里直接返回不算漏检。
    if (!this.privacyAgreed || this.dataUpdateChecked) {
      return
    }
    this.dataUpdateChecked = true
    // 提示卡会等这个标记落定再弹，避免"先弹一张只有首用提示的卡，更新结果后到又弹一次"
    AppStorage.setOrCreate(NOTICE_PENDING_KEY, true)
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    remoteConfigService.init(ctx)
      .then((): Promise<boolean> => remoteConfigService.refresh(true))
      .catch((err: Object): boolean => {
        console.error('remote config refresh failed: ' + String(err))
        return false
      })
      .then((): Promise<CameraUpdateResult> => {
        cameraDataUpdater.init(ctx)
        return cameraDataUpdater.check()
      })
      .then((result: CameraUpdateResult): void => {
        if (result.updated) {
          AppStorage.setOrCreate('cameraDataVersion', result.version)
        }
        // 有新增才写内容；纯订正/删除不打扰用户。
        // 首次安装后的第一次同步不算"更新"——用户没见过旧数据，
        // 与内置基线的差异只是包内基线落后于服务端，不该弹"已更新"。
        // 展示交给地图页的启动提示卡，这里不再弹 toast——3 秒就消失，看不全。
        if (result.addedCount > 0 && !result.firstSync) {
          const notice: CameraUpdateNotice = {
            added: result.addedCount,
            removed: result.removedCount,
            names: result.addedNames,
            points: result.addedPoints
          }
          AppStorage.setOrCreate(NOTICE_KEY, JSON.stringify(notice))
        }
        AppStorage.setOrCreate(NOTICE_PENDING_KEY, false)
      })
      .catch((err: Object): void => {
        console.error('camera data update failed: ' + String(err))
        AppStorage.setOrCreate(NOTICE_PENDING_KEY, false)
      })
  }

  /**
   * 用户点了「同意并继续」。
   *
   * 这里只负责写状态，定位能力由 MapPage 的 @StorageProp('privacyAgreed')
   * @Watch 恢复（引擎开蓝点 + 补一次静默定位 + 补首用提示）——不在两处重复触发，
   * 否则会连发两次定位请求。
   */
  private acceptPrivacy(): void {
    privacyConsentService.agree().catch((err: Object): void => {
      console.error('persist privacy consent failed: ' + String(err))
    })
  }

  /**
   * 用户同意隐私政策后补做点位更新检查。
   *
   * 【为什么不在 acceptPrivacy 里直接调】privacyAgreed 是 @StorageProp，
   * 状态由 PrivacyConsentService 写 AppStorage，这里只监听结果，
   * 避免"点同意"和"状态真的落定"两处各触发一次。
   */
  private onPrivacyAgreedChanged(): void {
    if (this.privacyAgreed) {
      this.checkCameraDataUpdate()
      this.checkBjzRenew()
    }
  }

  /** 用户点了「不同意」：核心功能依赖位置，不做降级界面，直接退出。 */
  private rejectPrivacy(): void {
    // terminateSelf 挂在 UIAbilityContext 上，不是通用 Context
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext
    ctx.terminateSelf().catch((err: BusinessError) => {
      console.error('terminate self failed: ' + JSON.stringify(err))
    })
  }

  private syncFloatingBarVisibility(): void {
    const shouldHide: boolean = this.selectedTab === TAB_MAP && this.mapBottomSheetActive
    if (shouldHide === this.tabBarHidden) {
      return
    }
    this.tabBarHidden = shouldHide
    if (shouldHide) {
      this.tabsController.applyHideAnimation(HdsAnimationMode.CLICK_ANIMATION)
    } else {
      this.tabsController.applyShowAnimation(HdsAnimationMode.CLICK_ANIMATION)
    }
  }

  private switchTab(index: number): void {
    if (index === this.selectedTab) {
      return
    }
    // 离开地图页时清空关键词：搜索词是地图页内部状态（点位检索），
    // 收藏/我的页用不到；留着会让用户回到地图时看到无关残留。
    if (this.selectedTab === TAB_MAP && index !== TAB_MAP) {
      this.searchText = ''
    }
    if (index === TAB_FAVORITES) {
      this.favoritesVisited = true
    } else if (index === TAB_MINE) {
      this.mineVisited = true
    }
    this.selectedTab = index
  }

  /** 底部导航项（HdsTabs 的 tabBar 自定义内容）：图标 + 标签，选中态用主题色 */
  @Builder
  BottomTab(index: number, icon: string, label: string) {
    Column() {
      // 固定 26×26 图标盒居中承载：字符 ⌖ 的回退字体默认行高约为 ☆/● 的 1.45 倍，
      // 必须钉死盒子高度与行高，保证三项标签基线严格处于同一像素行。
      Stack({ alignContent: Alignment.Center }) {
        Text(icon)
          .fontSize(SIZE_NAV_ICON)
          .lineHeight(SIZE_NAV_ICON + 2)
          .height(SIZE_NAV_ICON + 2)
          .textAlign(TextAlign.Center)
          .fontColor(this.selectedTab === index ? COLOR_ACCENT : COLOR_TEXT_NAV_INACTIVE)
      }
      .width(SIZE_NAV_ICON + 2)
      .height(SIZE_NAV_ICON + 2)

      Text(label)
        .fontSize(TEXT_NAV)
        .lineHeight(TEXT_NAV + 4)
        .height(TEXT_NAV + 4)
        .fontColor(this.selectedTab === index ? COLOR_ACCENT : COLOR_TEXT_NAV_INACTIVE)
        .margin({ top: 2 })
    }
    .width('100%')
    // 用 100% 贴合 HdsTabs 悬浮胶囊内部槽位高度（64vp 扣掉胶囊内边距后约 56vp），避免写死 64vp 导致内容下溢
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    // 按压态：抬手第一帧就有回弹动画，不等业务逻辑跑完（应用市场点击响应时延口径）
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
  }

  build() {
    // 【Stack 叠加而不是 Column 分配】Tabs 必须拿到首帧就确定的高度。
    //
    // 之前是 Column { Tabs.layoutWeight(1); BottomNavigation }：
    // layoutWeight 要等 BottomNavigation 量完之后才把剩余高度分给 Tabs，
    // Tabs 首帧的尺寸因此是测量中间值，TabContent 里的 MapPage 跟着拿到中间值，
    // 原生地图画布（XComponent surface）按那个尺寸建了一次、之后再被撑开，
    // surface 与控件对不上——表现就是冷启动整屏花屏，且只有重建控件才恢复。
    // 与 MapPage 内部那次 layoutWeight 是同一类错误，只是发生在更外层。
    //
    // 改成 Stack 后 Tabs 撑满整页（height 100% 首帧即确定），
    // 底部导航浮在它上面；地图底部被导航栏遮住的那一条，由地图自身的
    // 底部内边距/图例让位逻辑处理，不影响画布尺寸。
    Stack({ alignContent: Alignment.Bottom }) {
      HdsTabs({ index: this.selectedTab, controller: this.tabsController }) {
        TabContent() {
          MapPage({ searchText: this.searchText })
        }
        .tabBar(this.BottomTab(TAB_MAP, '⌖', '地图'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

        TabContent() {
          if (this.favoritesVisited) {
            FavoritesPage()
          }
        }
        .tabBar(this.BottomTab(TAB_FAVORITES, '☆', '收藏'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

        TabContent() {
          if (this.mineVisited) {
            MinePage()
          }
        }
        .tabBar(this.BottomTab(TAB_MINE, '●', '我的'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
      }
      // 用户不能左右滑动换页——地图本身要横向拖动，滑动换页会和地图手势打架。
      // barOverlap(true) + vertical(false) + barPosition(End) 是 HdsTabs 激活悬浮胶囊与液态玻璃的必要条件：
      // TabContent 铺满到底部安全区，地图/列表画面直接透到底栏下方供玻璃材质折射。
      .barPosition(BarPosition.End)
      .vertical(false)
      .barOverlap(true)
      .scrollable(false)
      .animationDuration(0)
      .barHeight(SIZE_NAV_BAR_HEIGHT)
      .barBackgroundColor(Color.Transparent)
      .divider({ mode: DividerMode.NONE })
      // 液态玻璃：浮动胶囊底栏 + HDS 系统沉浸材质（IMMERSIVE 最高档）
      .barFloatingStyle(FLOATING_STYLE)
      // 点击底栏统一走 switchTab（清搜索词等副作用）；onChange 只同步状态
      .onTabBarClick((index: number) => {
        this.switchTab(index)
      })
      .onChange((index: number) => {
        this.selectedTab = index
      })
      .width('100%')
      .height('100%')
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

      // 【隐私门禁】未同意前全屏盖住，底部导航也点不到。
      // 必须等 privacyReady：读盘完成前状态是 false，直接判断会误弹。
      if (this.privacyReady && !this.privacyAgreed) {
        PrivacyConsentDialog({
          onAgree: (): void => {
            this.acceptPrivacy()
          },
          onReject: (): void => {
            this.rejectPrivacy()
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }
}
