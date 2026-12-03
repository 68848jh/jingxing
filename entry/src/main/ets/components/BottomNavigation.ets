/**
 * 京行 - 底部导航
 *
 * 三个 Tab：地图 / 收藏 / 我的。
 * （v1.0.0(5) 起"道路"页下线，详见 Index.ets 顶部说明）
 * 选中态由父页面的 selectedTab 驱动，点击后通过 onTabChange 回传。
 */

import {
  COLOR_ACCENT,
  COLOR_NAV_BACKGROUND,
  COLOR_TEXT_NAV_INACTIVE,
  SIZE_NAV_ICON,
  TEXT_NAV
} from '../utils/AppTheme'

/** 导航配置：与 Index 中的 TAB_* 顺序保持一致 */
interface NavTab {
  icon: string
  label: string
}

const NAV_TABS: NavTab[] = [
  { icon: '⌖', label: '地图' },
  { icon: '☆', label: '收藏' },
  { icon: '●', label: '我的' }
]

/**
 * 导航栏顶部留白（vp）。
 *
 * 内容本身的高度不可压缩：
 *   图标 Text 行高 44（字号 24 配 ~1.8 倍行高，不是字形的 24）
 * + 图标与标签间距 3.3
 * + 标签 Text 行高 14.7
 * = 62
 * 【不要凭"图标 23 + 文字 11"这类字号去凑】Text 占的高度是行高不是字号，
 * 按字号估算会比实际少 10vp 左右，结果是标签被导航栏下沿裁掉一半。
 *
 * 所以高度不写死，让内容自己撑，只控制顶部留白。
 * 底部留白必须为 0：内容层下面紧接的就是 expandSafeArea 铺出来的
 * 系统手势区（约 37vp 纯色深底），这段在视觉上会被当成导航栏的一部分，
 * 底部再留空白等于把"导航栏"人为加高，表现为离手势条很远。
 */
const NAV_TOP_PADDING: number = 4

@Component
export struct BottomNavigation {
  // 当前选中的导航页面
  @Prop selectedTab: number = 0

  // 点击导航时通知父组件
  onTabChange: (index: number) => void = () => {}

  // 单个导航按钮
  @Builder
  NavItem(index: number, icon: string, label: string) {
    Column() {
      Text(icon)
        .fontSize(SIZE_NAV_ICON)
        .fontColor(this.selectedTab === index ? COLOR_ACCENT : COLOR_TEXT_NAV_INACTIVE)

      Text(label)
        .fontSize(TEXT_NAV)
        .fontColor(this.selectedTab === index ? COLOR_ACCENT : COLOR_TEXT_NAV_INACTIVE)
        .margin({ top: 3 })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
    // 【按压态】系统级点击反馈：按下即缩放，抬手回弹。
    // 应用市场「点击操作响应时延」量的是"抬手→界面变化首帧"，没有按压态时
    // 首帧要等 JS 重建 + 布局 + 合成，真机上这段能到几百毫秒；加上它以后
    // 抬手第一帧就是回弹动画，不再依赖业务逻辑跑完。
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
    .onClick(() => {
      this.onTabChange(index)
    })
  }

  build() {
    // 【两层结构：外壳铺背景，内层收高度】
    // 背景层必须自己延伸到屏幕最底部（含系统手势条那 30 来 vp），
    // 而内容层只包住图标与标签。
    // 如果只在内容 Row 上同时写 expandSafeArea 而不铺背景层，实测背景会在
    // 内容框下沿就截断，下面露出系统默认白底 ——
    // 白底比导航栏深色亮得多，比"留空"更难看。
    Column() {
      Row() {
        ForEach(NAV_TABS, (tab: NavTab, index: number) => {
          this.NavItem(index, tab.icon, tab.label)
        }, (tab: NavTab) => tab.label)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      // 高度交给内容自然撑开（62vp），只留顶部空隙，底部为 0：
      // 标签下沿直接贴着系统手势区。
      .padding({ top: NAV_TOP_PADDING })
    }
    .width('100%')
    .backgroundColor(COLOR_NAV_BACKGROUND)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }
}
