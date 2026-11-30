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
import { MapPage } from './MapPage'
import { FavoritesPage } from './FavoritesPage'
import { MinePage } from './MinePage'
import { BottomNavigation } from '../components/BottomNavigation'
import { COLOR_PAGE_BACKGROUND } from '../utils/AppTheme'
import { favoriteService } from '../services/FavoriteService'
import { cameraShotService } from '../services/CameraShotService'
import { routePlanModeService } from '../services/RoutePlanModeService'
import { permitStatusService } from '../services/PermitStatusService'
import { searchHistoryService } from '../services/SearchHistoryService'
import { routeHistoryService } from '../services/RouteHistoryService'
import { routeSnapshotService } from '../services/RouteSnapshotService'
import { onboardingTipService } from '../services/OnboardingTipService'
import { huaweiAccountService } from '../services/HuaweiAccountService'
import { cameraDataUpdater, CameraUpdateResult } from '../services/CameraDataUpdater'

const TAB_MAP: number = 0
const TAB_FAVORITES: number = 1
const TAB_MINE: number = 2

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
  @StorageLink('selectedTab') selectedTab: number = TAB_MAP

  aboutToAppear(): void {
    // 载入本地收藏，保证应用重启后列表不丢失
    favoriteService.init(this.getUIContext().getHostContext() as common.Context)
      .catch((err: Object): void => {
        console.error('favorite init failed: ' + String(err))
      })
    // 载入本地路线规划模式（安全/常规/激进），保证重启后保持
    routePlanModeService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入本地进京证持证状态（未办理/六环外），决定参与规避的点位范围
    permitStatusService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入本地搜索历史，保证重启后搜索框下拉面板还有内容
    searchHistoryService.init(this.getUIContext().getHostContext() as common.Context)
      .catch((err: Object): void => {
        console.error('search history init failed: ' + String(err))
      })
    // 路线快照（收藏路线的折线本体）存文件，必须在任何读写前初始化目录
    routeSnapshotService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入本地路线规划历史，供路线面板一键重算
    routeHistoryService.init(this.getUIContext().getHostContext() as common.Context)
      .catch((err: Object): void => {
        console.error('route history init failed: ' + String(err))
      })
    // 载入一次性提示的开关（目前只有"规划失败可加途经点"这一条）。
    // 必须在 MapPage 的 onReadyStateChange 之前就绪：地图一出来就会问要不要弹。
    onboardingTipService.init(this.getUIContext().getHostContext() as common.Context)
      .catch((err: Object): void => {
        console.error('onboarding tip init failed: ' + String(err))
      })
    // 载入华为账号登录状态；曾登录过则静默登录自动恢复（不弹任何界面）
    huaweiAccountService.init(this.getUIContext().getHostContext() as common.Context)
    // 初始化摄像头实景图目录（存应用沙箱，无需异步）
    cameraShotService.init(this.getUIContext().getHostContext() as common.Context)
    // 冷启动检查点位数据更新。不阻塞首屏：地图先用现有数据渲染，
    // 拿到新数据后由 MapPage 监听 cameraDataVersion 自行重画。
    this.checkCameraDataUpdate()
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
    const ctx: common.Context = this.getUIContext().getHostContext() as common.Context
    cameraDataUpdater.init(ctx)
    cameraDataUpdater.check()
      .then((result: CameraUpdateResult): void => {
        if (result.updated) {
          AppStorage.setOrCreate('cameraDataVersion', result.version)
        }
      })
      .catch((err: Object): void => {
        console.error('camera data update failed: ' + String(err))
      })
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
    this.selectedTab = index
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
      Tabs({ index: this.selectedTab }) {
        TabContent() {
          MapPage({ searchText: this.searchText })
        }

        TabContent() {
          FavoritesPage()
        }

        TabContent() {
          MinePage()
        }
      }
      // 由 BottomNavigation 接管切换，用户不能左右滑动换页——
      // 地图本身要横向拖动，滑动换页会和地图手势打架。
      .barHeight(0)
      .scrollable(false)
      .animationDuration(0)
      .onChange((index: number) => {
        // 只同步状态，不在这里调 switchTab：switchTab 负责清空搜索词等副作用，
        // 而它会再写一次 selectedTab，形成回环。清词逻辑统一放在 switchTab 里，
        // 由 BottomNavigation 的点击触发。
        this.selectedTab = index
      })
      // 高度 100%：父 Stack 撑满整页，这里首帧就是确定值，不再经过权重分配
      .width('100%')
      .height('100%')

      BottomNavigation({
        selectedTab: this.selectedTab,
        onTabChange: (index: number) => {
          this.switchTab(index)
        }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }
}
