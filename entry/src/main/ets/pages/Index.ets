/**
 * 京行地图 - 应用入口
 *
 * 负责：Tab 切换、地图页与道路页之间共享的搜索词。
 *
 * 搜索词的生命周期：
 *   - 在地图页与道路页之间切换时保留，符合"共享搜索状态"的要求
 *   - 进入收藏或我的页面时清空，避免回到搜索页看到无关残留
 *   - 输入为空时进入初始状态，不做任何查询
 */

import { common } from '@kit.AbilityKit'
import { MapPage } from './MapPage'
import { RoadPage } from './RoadPage'
import { FavoritesPage } from './FavoritesPage'
import { MinePage } from './MinePage'
import { BottomNavigation } from '../components/BottomNavigation'
import { COLOR_PAGE_BACKGROUND } from '../utils/AppTheme'
import { favoriteService } from '../services/FavoriteService'
import { cameraShotService } from '../services/CameraShotService'
import { roleService } from '../services/RoleService'
import { routePlanModeService } from '../services/RoutePlanModeService'
import { searchHistoryService } from '../services/SearchHistoryService'
import { huaweiAccountService } from '../services/HuaweiAccountService'

const TAB_MAP: number = 0
const TAB_ROAD: number = 1
const TAB_FAVORITES: number = 2
const TAB_MINE: number = 3

@Entry
@Component
struct Index {
  @State searchText: string = ''
  @State selectedTab: number = TAB_MAP

  aboutToAppear(): void {
    // 载入本地收藏，保证应用重启后列表不丢失
    favoriteService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入本地角色（管理员模式状态），保证重启后保持
    roleService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入本地路线规划模式（安全/常规/激进），保证重启后保持
    routePlanModeService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入本地搜索历史，保证重启后搜索框下拉面板还有内容
    searchHistoryService.init(this.getUIContext().getHostContext() as common.Context)
    // 载入华为账号登录状态；曾登录过则静默登录自动恢复（不弹任何界面）
    huaweiAccountService.init(this.getUIContext().getHostContext() as common.Context)
    // 初始化摄像头实景图目录（存应用沙箱，无需异步）
    cameraShotService.init(this.getUIContext().getHostContext() as common.Context)
  }

  private switchTab(index: number): void {
    if (index === this.selectedTab) {
      return
    }
    // 离开搜索类页面时清空关键词
    const leavingSearch: boolean = this.selectedTab === TAB_MAP || this.selectedTab === TAB_ROAD
    const enteringSearch: boolean = index === TAB_MAP || index === TAB_ROAD
    if (leavingSearch && !enteringSearch) {
      this.searchText = ''
    }
    this.selectedTab = index
  }

  build() {
    Column() {
      Stack() {
        // 【必须用 if 而不是 .visibility()】
        // MapComponent 依赖首次布局时创建 XComponent 并完成内核初始化。
        // 如果外层给它挂 .visibility(...)，哪怕初始状态是 Visible，
        // mapCallback 也可能永远不回调——地图照常渲染，但拿不到 controller，
        // 所有程序化操作（缩放指令、定位跳转、画点）全部失灵。
        if (this.selectedTab === TAB_MAP) {
          MapPage({ searchText: this.searchText })
        } else if (this.selectedTab === TAB_ROAD) {
          RoadPage({ searchText: this.searchText })
        } else if (this.selectedTab === TAB_FAVORITES) {
          FavoritesPage()
        } else if (this.selectedTab === TAB_MINE) {
          MinePage()
        }
      }
      .width('100%')
      .layoutWeight(1)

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
