/**
 * 京行 - 路线规划面板
 *
 * 展示应用内驾车路线规划结果：
 *   - 起终点（就地编辑）+ 手动途经点 / 避让点（长按地图添加，可删）
 *   - 方案列表（距离/时长/红绿灯数），点击切换主选方案（地图折线同步换色）
 *   - 途经拍摄点比对结果：内置摄像头数据集中距路线 150 米内的点位，按类型汇总并逐条列出
 *   - 底部两种导航入口："应用内导航"沿已规划路线跟踪进度（含规避结果，无语音）；
 *     "花瓣地图导航"交给花瓣地图做完整行车引导（它会按自己的路线重新规划）
 *
 * 【布局总则：三段定高，绝不依赖内容撑开】
 * 面板由三段构成，每段的高度是确定的：
 *   1) 头部（拖拽条 + 标题 + 起终点/途经点/结论横幅）—— 内容自适应、flexShrink(0)
 *   2) 中部滚动区 —— layoutWeight(1)，吃掉头部与底部之外的全部高度
 *   3) 底部按钮区 —— 内容自适应、flexShrink(0)
 * 面板整体高度在 aboutToAppear 里按屏幕高度算好绝对 vp（两档：常规 / 展开）。
 *
 * 为什么必须这么写：此前面板高度依赖 `constraintSize(maxHeight: '55%')`，
 * 在父容器高度不确定的测量阶段百分比解析不出有效值，面板反复塌成 0 高，
 * 底部导航按钮随之消失。现在面板自身高度是绝对 vp 常量，中部滚动区用
 * layoutWeight 分剩余空间，按钮区永远占住自己的位置——不依赖任何"贴底"技巧。
 *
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
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BUTTON,
  TEXT_CAPTION_SMALL,
  TEXT_PAGE_TITLE
} from '../utils/AppTheme'
import {
  CameraPointStatus,
  EnforcementType,
  enforcementTypeLabel,
  PermitStatus
} from '../models/MapDataSource'
import { mapCommon } from '@kit.MapKit'
import { display } from '@kit.ArkUI'
import { makeLogger } from '../utils/AppLog'
import {
  MatchedCamera,
  RoutePlanItem,
  RouteService,
  ROUTE_CAMERA_THRESHOLD_M
} from '../services/RouteService'
import { PERMIT_STATUS_SPECS, PermitStatusSpec, isPeakHoursNow } from '../services/PermitStatusService'

const log = makeLogger('RoutePanel')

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

/** 面板常规档占屏比例（地图上方仍可见可拖动，路线画线不被完全遮挡） */
export const ROUTE_PANEL_MAX_HEIGHT_RATIO: number = 0.55

/** 途经拍摄点列表的渲染上限：长距离路线（外地→北京）可能命中数百个点位，
 *  全量渲染会让 UI 主线程一次性创建几百行 Card，帧率雪崩甚至被看门狗杀掉。
 *  面板的职责是"让用户看清最近的几处威胁"，前 30 条已足够；超出的折叠为计数提示。 */
const MATCHED_CAMERAS_RENDER_MAX: number = 30

/** 面板展开档占屏比例（拖拽条上拉/点按后）。
 *  85% 在带状态栏的真机上会把顶部"收起 / ✕"按钮顶出可视区（被状态栏裁切），
 *  改 80% 让 PanelHeader 完整落在安全区内。 */
const ROUTE_PANEL_EXPANDED_RATIO: number = 0.80

/** 面板收起档高度（vp）：只露拖拽条 + 标题行，让地图/路线完整可见。
 *  用绝对 vp 而不是屏高比例——收起档要"刚好盖住标题行"，比例算出来会偏大。
 *  构成：拖拽条 26 + 标题行 36 + 少量留白 ≈ 68。 */
const ROUTE_PANEL_COLLAPSED_HEIGHT_VP: number = 70

/** 读不到屏幕高度时的兜底面板高度（vp） */
const PANEL_FALLBACK_HEIGHT_VP: number = 420

/** 拖拽条区域高度（vp）：档位切换唯一的入口，做高一点才好按住 */
const DRAG_BAR_HEIGHT: number = 26

/** 面板要展示的一条方案 + 它在原始 routes 里的下标。
 *  下标必须保留原值：选中态、切换回调、ForEach key 都按原始下标走，
 *  筛选后重新编号会让"选中的是第几条"对不上。 */
interface DisplayRoute {
  route: RoutePlanItem
  index: number
}

@Component
export struct RoutePanel {
  /** 是否显示 */
  @Prop @Watch('onLayoutInputChanged') visible: boolean = false

  /** 正在规划（起点定位 / navi 规划 / 坐标对齐期间） */
  @Prop @Watch('onLayoutInputChanged') loading: boolean = false

  /** 当前规划阶段文案（静态展示，不依赖连续动画；空 = 用默认文案） */
  @Prop planStageText: string = ''

  /**
   * 「等待用户点开始规划」状态：面板已开但还没真正算路。
   * true 时只显示起终点 + 底部「开始规划」主按钮。
   */
  @Prop @Watch('onLayoutInputChanged') awaitingConfirm: boolean = false

  /**
   * 路线已过期：途经点/避让点/起终点调换/进京证状态改了但还没重算。
   * true 时底部换成「重新规划」，两种导航入口都不给——过期路线与列表已经对不上，
   * 这时候导航等于按旧条件走。
   */
  @Prop @Watch('onLayoutInputChanged') stale: boolean = false

  /**
   * 起点说明。跟随定位时形如「我的位置 · 育知路 30号院」（角色 + 地址），
   * 手改起点时就是地名；拿不到定位时是「地图当前位置（未能获取定位）」。
   */
  @Prop originLabel: string = ''

  /** 终点名称 */
  @Prop destinationName: string = ''

  /** 正在编辑哪一端（''=不编辑，'origin' / 'destination'） */
  @Prop @Watch('onEditingEndChanged') editingEnd: string = ''

  /** 编辑中的文字（父组件持有的权威值；本组件只用它做初值同步） */
  @Prop editingText: string = ''

  /**
   * 输入框本体的草稿。父组件只在"进入编辑/换一端编辑"时给初值，
   * 用户打字期间不回写，避免受控刷新打断中文输入法组合。
   */
  @State private editDraft: string = ''

  /** 面板当前档位：0=收起（只露拖拽条+标题）/ 1=常规 / 2=展开 */
  @State private panelLevel: number = 1

  /**
   * 面板高度上限（vp）——绝对常量，两档（常规 55% / 展开 85%）。
   * 通过 constraintSize.maxHeight 生效，面板实际高度按内容自适应、不超出该上限。
   *
   * 【为什么用 maxHeight 而不是 height】钉死 height 会让 Scroll(layoutWeight=1)
   * 吃掉头/底之外的全部剩余空间——内容少时按钮上方留白，内容多时头部被顶出屏。
   * 用 maxHeight：内容少时面板自然贴合内容（无留白），内容多时在滚动区内滚动，
   * 头/底永远钉在原位。
   *
   * 【为什么 maxHeight 用绝对 vp 而不是百分比】父容器高度不确定时百分比解析不出，
   * 会塌成 0 高。这里在 aboutToAppear 里读屏高换算成绝对 vp，不依赖父约束。
   */
  @State private panelMaxHeightVp: number = PANEL_FALLBACK_HEIGHT_VP

  /** 拖拽条按下的起始高度（vp）：onActionUpdate 以它为基准算跟手位置 */
  private dragStartHeightVp: number = 0

  /** 屏幕高度（vp），用于换算展开档上限 */
  private screenHeightVp: number = 0

  /** "清单与比对说明"是否展开 */
  @State private notesExpanded: boolean = false

  /** 拖拽条所在容器的实际高度（vp）：由 onAreaChange 实测写入。
   *  用于把面板高度上限换算成"中部滚动区"的高度上限——见 PanelBody 的说明。 */
  @State private headerHeightVp: number = 0

  /** 底部按钮区实际高度（vp），同上 */
  @State private footerHeightVp: number = 0

  /** 途经拍摄点明细是否展开。默认收起：方案卡已给出"拍摄点 N"结论，
   *  明细是被"想细看"时才要的东西，常驻展开会白占滚动区。 */
  @State private cameraListExpanded: boolean = false

  /** 进京证三档是否展开。默认收起成一行胶囊：状态变动频率极低，
   *  常驻三档按钮是拿高频可见性换低频操作。 */
  @State private permitRowExpanded: boolean = false

  /** unresolvedCameras() 的结果缓存（见该方法注释：避免一次渲染重复做折线投影） */
  private unresolvedCache: Array<MatchedCamera> | null = null
  private unresolvedCacheSrc: Array<MatchedCamera> = []
  private unresolvedCacheIndex: number = -1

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

  /** 确认某一端的新值 */
  onConfirmEndpoint: (which: string, text: string) => void = () => {}

  /** 用「当前位置」作为起点 */
  onUseMyLocation: () => void = () => {}

  /**
   * 起点与终点互换（含位置与名称）。
   *
   * 入口在标题栏（⇅ 在 ✕ 左侧）。试过两个位置都不好：
   * 放起终两行之间——中间夹着途经点列表，按钮位置随途经点数量漂移；
   * 放起点行右侧——和「修改」同权重，读起来像"这一行又多挂了个按钮"。
   * 调换作用的是起终这一对，标题栏才是它的层级。
   */
  onSwapEndpoints: () => void = () => {}

  /** 用户长按地图手动添加的途经点（底图坐标系，按添加顺序经过） */
  @Prop @Watch('onPointCountChanged') viaWaypoints: Array<mapCommon.LatLng> = []

  /** 删除第 index 个手动途经点 */
  onRemoveViaWaypoint: (index: number) => void = () => {}

  /** 用户长按地图设置的避让点（底图坐标系，规划时尽量绕开） */
  @Prop @Watch('onPointCountChanged') avoidPoints: Array<mapCommon.LatLng> = []

  /** 删除第 index 个避让点 */
  onRemoveAvoidPoint: (index: number) => void = () => {}

  /** 规划出的方案 */
  @Prop @Watch('onLayoutInputChanged') routes: Array<RoutePlanItem> = []

  /** 当前主选方案下标 */
  @Prop selectedIndex: number = 0

  /** 主选方案的途经摄像头（按距离升序） */
  @Prop @Watch('onLayoutInputChanged') matchedCameras: Array<MatchedCamera> = []

  /** 失败/空结果时的说明文案（成功时为空） */
  @Prop @Watch('onLayoutInputChanged') message: string = ''

  /** 本轮规划结论，常驻显示在头部（不靠轻提示，避免用户没看见就消失） */
  @Prop @Watch('onLayoutInputChanged') resultText: string = ''

  /** 结论是否算成功（决定横幅配色） */
  @Prop resultOk: boolean = false

  /** 复杂路线是否显示手动绕行入口 */
  @Prop @Watch('onLayoutInputChanged') manualDetourAvailable: boolean = false

  /** 局部路网搜索说明（中性说明，非警告） */
  @Prop @Watch('onLayoutInputChanged') searchNote: string = ''

  /** 当前这条路线是否已收藏（决定按钮文案与配色） */
  @Prop routeFavorited: boolean = false

  /** 收藏当前这条已算好的路线（存折线快照，下次可直接导航） */
  onFavoriteRoute: () => void = () => {}

  /** 用户当前进京证持证状态（PermitStatus 的字符串值） */
  @Prop permitStatus: string = PermitStatus.NONE

  /** 切换进京证持证状态 */
  onSelectPermit: (status: string) => void = () => {}

  /** 切换主选方案 */
  onSelectRoute: (index: number) => void = () => {}

  /** 点击底部「开始规划」按钮 */
  onStartPlan: () => void = () => {}

  /** 复杂路线的手动绕行入口，仍使用单次受限预算 */
  onRetryDetour: () => void = () => {}

  /** 开始应用内导航 */
  onStartNavi: () => void = () => {}

  /** 拉起花瓣地图导航 */
  onPetalNavi: () => void = () => {}

  /** 关闭面板并退出路线模式 */
  onClose: () => void = () => {}

  aboutToAppear(): void {
    this.measureScreen()
  }

  /** 读屏幕高度，作为面板高度的上限基准 */
  private measureScreen(): void {
    try {
      this.screenHeightVp = px2vp(display.getDefaultDisplaySync().height)
    } catch (err) {
      log.e('read display height failed: ' + String(err))
      this.screenHeightVp = PANEL_FALLBACK_HEIGHT_VP / ROUTE_PANEL_MAX_HEIGHT_RATIO
    }
    this.refreshHeight()
  }

  /**
   * 面板高度上限 = 屏高 × 当前档位比例。
   * 面板实际高度按内容自适应（constraintSize.maxHeight），此值只是上限。
   * 三档：收起（固定 68vp，只露标题）/ 常规 / 展开。
   */
  private computePanelMaxHeight(): number {
    if (this.panelLevel === 0) {
      // 收起档用绝对高度：比例算出来（屏高×10%）在小屏上会露不全标题、
      // 大屏上又露太多，固定 68vp 刚好是"拖拽条 20 + 标题行 36 + 留白"。
      return ROUTE_PANEL_COLLAPSED_HEIGHT_VP
    }
    const ratio: number = this.panelLevel === 2
      ? ROUTE_PANEL_EXPANDED_RATIO : ROUTE_PANEL_MAX_HEIGHT_RATIO
    if (this.screenHeightVp > 0) {
      return Math.round(this.screenHeightVp * ratio)
    }
    return PANEL_FALLBACK_HEIGHT_VP
  }

  /** 重算面板高度上限（不带动画，供输入变化等被动场景用） */
  private refreshHeight(): void {
    if (this.screenHeightVp <= 0) {
      return
    }
    this.panelMaxHeightVp = this.computePanelMaxHeight()
  }

  /**
   * 中部滚动区的最大高度（vp）。
   *
   * 【为什么需要它，不能靠 layoutWeight + flexShrink(0)】
   * 外层 Column 只有 constraintSize.maxHeight（上限，不是定高）。Scroll 用
   * layoutWeight(1) 想"吃掉剩余空间"，但剩余空间只在父容器的**确定高度**下才有定义：
   * 父高是"内容自适应"时，正解只能是先量出内容总高，而内容总高又依赖 Scroll 分到多少，
   * 循环依赖下 layoutWeight 退化成 0，Scroll 撑到内容全高、被面板 clip 裁掉——表现就是
   * 「滑不动」：手势作用在一个没有滚动区间的大盒子内部，永远停在 offset 0。
   * 实测：规划完成后反复 swipe，layout dump 完全一致，下半部分内容不可达。
   *
   * 解法：直接用"面板上限 − 头 − 底"算出滚动区上限，给出确定约束。
   * 内容少时 maxHeight 不生效，滚动区仍按内容收缩（面板贴合内容，无留白）。
   */
  private bodyMaxHeightVp(): number {
    const h: number = this.panelMaxHeightVp - this.headerHeightVp - this.footerHeightVp
    return h > 80 ? h : 80
  }

  /** 展开档的目标高度（vp）：拖动时作为上界 */
  private expandedHeightVp(): number {
    if (this.screenHeightVp > 0) {
      return Math.round(this.screenHeightVp * ROUTE_PANEL_EXPANDED_RATIO)
    }
    return PANEL_FALLBACK_HEIGHT_VP
  }

  /** 常规档的目标高度（vp） */
  private normalHeightVp(): number {
    if (this.screenHeightVp > 0) {
      return Math.round(this.screenHeightVp * ROUTE_PANEL_MAX_HEIGHT_RATIO)
    }
    return PANEL_FALLBACK_HEIGHT_VP
  }

  /**
   * 拖动松手后吸附到最近的档位。
   *
   * 【为什么松手才吸附】拖动过程要跟手（零延迟），所以 onActionUpdate 直接改高度；
   * 松手时用 animateTo 把高度补到整档，手感是"甩到最近的一档"，
   * 不会停在半开半合的尴尬位置。
   *
   * 判定：与三个档位高度比距离，取最近的那个。
   * 用高度而不是 offsetY 判定——用户可能从展开档往下拖一大截直接到收起档，
   * 按位移算会误判成"上一档"。
   */
  private snapToNearestLevel(): void {
    const cur: number = this.panelMaxHeightVp
    const h0: number = ROUTE_PANEL_COLLAPSED_HEIGHT_VP
    const h1: number = this.normalHeightVp()
    const h2: number = this.expandedHeightVp()
    let target: number = 0
    let best: number = Math.abs(cur - h0)
    if (Math.abs(cur - h1) < best) {
      target = 1
      best = Math.abs(cur - h1)
    }
    if (Math.abs(cur - h2) < best) {
      target = 2
    }
    this.setLevel(target)
  }

  /**
   * 吸附到指定档位（0=收起 / 1=常规 / 2=展开）。
   *
   * 【为什么用 animateTo】直接改 panelMaxHeightVp 会让面板高度"瞬移"，
   * 收起/展开像闪一下。用 animateTo 让 constraintSize.maxHeight 平滑过渡，
   * 配合面板自身的 clip(true)，视觉上就是标准的"底部抽屉抽拉"效果：
   * 面板底边匀速上移/下移，内容从下沿被裁掉/露出来。
   *
   * 内容区不用 if 条件渲染（那样会瞬间消失，没有过渡），改为始终渲染、
   * 靠 maxHeight + clip 裁切，这样动画才连贯。
   */
  private setLevel(next: number): void {
    const clamped: number = Math.max(0, Math.min(2, next))
    if (this.panelLevel === clamped && Math.abs(this.panelMaxHeightVp
      - this.computePanelMaxHeight()) < 1) {
      return
    }
    this.getUIContext().animateTo({
      duration: 260,
      // 曲线用字符串形式（Curve 枚举不从 @kit.ArkUI 导出，编译会报
      // "'@kit.ArkUI' has no exported member named 'Curve'"）。
      // fast-out-slow-in = 起步快、收尾慢，抽屉抽拉的手感最自然。
      curve: 'fast-out-slow-in'
    }, () => {
      this.panelLevel = clamped
      this.panelMaxHeightVp = this.computePanelMaxHeight()
    })
  }

  /** 途经点/避让点增减后重算上限 */
  private onPointCountChanged(): void {
    this.refreshHeight()
  }

  /** 输入变化后重算上限 */
  private onLayoutInputChanged(): void {
    this.refreshHeight()
  }

  /** 折叠说明展开/收起后重算高度 */
  private toggleNotes(): void {
    this.notesExpanded = !this.notesExpanded
    this.refreshHeight()
  }

  /**
   * 进入/退出编辑时把父组件的文字同步进草稿。
   * 只在 editingEnd 变化时同步（而不是监听 editingText），
   * 否则用户每敲一个字父组件回写一次，草稿又被覆盖，光标会被拽回末尾。
   */
  private onEditingEndChanged(): void {
    this.editDraft = this.editingEnd === '' ? '' : this.editingText
  }

  /**
   * 单条点位是否"仍会被拍到"——即避让没成功的那一类。
   *
   * 【口径已经收到服务层，这里不再自己复算】
   * matchCamerasOnRoute 现在走的就是评估/红圈同一个入口（closestOnPolyline +
   * isDirectionRelevant），返回的列表本身就只含"会被拍到"的点位。
   * 早先这里再判一次"是否背向"，用同一条折线重启一遍投影，属于同义反复，
   * 却在抽稀参数上留了分叉的余地（面板用全量折线、服务层用抽稀折线）。
   * 只保留"已停拍"这一条业务过滤——服务层的候选池已按 shouldAvoidCamera 过滤，
   * 这里是兜底，防止池子口径变更时把停拍点位显示出来。
   */
  private isCameraActive(item: MatchedCamera): boolean {
    return item.data.pointStatus === undefined
      || item.data.pointStatus !== CameraPointStatus.INACTIVE
  }

  /** 避让没成功的点位：仍会被拍到的那些，按原顺序（距路线升序） */
  private unresolvedCameras(): Array<MatchedCamera> {
    // 缓存必要性：一次渲染里本方法被调用 4 次，而 isCameraActive 逐条过一遍点位，
    // 长路线命中几百个点位时等于把同一份过滤算 4 遍。用「数组引用 + 选中方案」
    // 作缓存键：@Prop 数组变化时引用必变，切方案时下标变，两者覆盖全部失效场景。
    if (this.unresolvedCache !== null
      && this.unresolvedCacheSrc === this.matchedCameras
      && this.unresolvedCacheIndex === this.selectedIndex) {
      return this.unresolvedCache
    }
    const result: Array<MatchedCamera> =
      this.matchedCameras.filter((item: MatchedCamera) => this.isCameraActive(item))
    this.unresolvedCache = result
    this.unresolvedCacheSrc = this.matchedCameras
    this.unresolvedCacheIndex = this.selectedIndex
    return result
  }

  /**
   * 面板额外收着的点位数：比对池里判定口径内、但判定为"拍不到"的那些。
   *
   * 只在 selectedCameraCount 退回 cameraCount 的空列表场景下有意义
   * （matchedCameras 非空时它就是 0，因为列表本身只含会被拍到的点位）。
   */
  private resolvedCameraCount(): number {
    return this.matchedCameras.length - this.unresolvedCameras().length
  }

  /**
   * 面板实际要展示的方案列表。
   *
   * 【展示策略】
   *   有成功路线（cameraCount === 0，即不经过任何在拍点位）→ 只展示成功路线，
   *   最多 2 条（2 条以上并排对比，再多就挤了）；失败的路线一条都不展示——
   *   用户已经拿到干净路线，没必要再看"会挨拍"的那几条来干扰决策。
   *   没有成功路线 → 只展示 1 条（navi 认为最优的那条），配红圈告知哪里避不开。
   *   一次列 3 条失败方案只会让人更犹豫，问题不在"选哪条"而在"哪条都躲不掉"。
   *
   * cameraCount 的 -1 表示"尚未评估"，按失败处理（保守），
   * 避免把没算过的路线误当成功路线展示出去。
   */
  /**
   * 面板实际要展示的方案列表（最多 2 条，横向对比）。
   *
   * 【展示策略】成功（`cameraCount === 0`，不经过任何在拍点位）优先：
   *   - 2 条以上成功 → 只展示前 2 条成功方案，失败的一条都不显示；
   *   - 1 条成功 → 「成功 + 最快的失败方案」并排，让用户看到
   *     "这条快 15 分钟但要挨 3 次拍"的权衡，自己决定（默认仍选成功那条）；
   *   - 0 条成功 → 只展示最快的失败方案，配地图红圈说明避不开。
   *
   * 【为什么要把失败方案放进来】之前只展示成功路线，但地图上
   * `applyRouteSelection` 会把 routeItems 里除主选外的所有方案都画成灰色——
   * 于是出现"地图上有一条更快的灰色路线、面板里却找不到它"的错位，
   * 用户既不知道它为什么是灰的，也没法切过去。补一条最快失败方案进面板，
   * 用「拍摄点 N 个」橙色标签把代价写明白，比藏起来更诚实。
   *
   * 【顺序必须稳定】按原始下标升序排列，绝不因选中而重排——
   * 否则用户点第 2 张卡，内容会跑到第 1 个位置，看起来像"内容错位"。
   */
  private displayRoutes(): Array<DisplayRoute> {
    const ok: Array<DisplayRoute> = []
    const bad: Array<DisplayRoute> = []
    for (let i = 0; i < this.routes.length; i++) {
      const r: RoutePlanItem = this.routes[i]
      // cameraCount 的 -1 表示"尚未评估"，按失败处理（保守），
      // 避免把没算过的路线误当成功路线展示出去。
      if (r.cameraCount === 0) {
        ok.push({ route: r, index: i })
      } else {
        bad.push({ route: r, index: i })
      }
    }

    // 最快的失败方案（用于和成功方案做"时间 vs 风险"对比）
    let fastestBad: DisplayRoute | null = null
    for (let i = 0; i < bad.length; i++) {
      if (fastestBad === null
        || bad[i].route.durationSeconds < fastestBad.route.durationSeconds) {
        fastestBad = bad[i]
      }
    }

    // ① 两条以上成功：取前两条，并保证当前选中的那条在里面
    if (ok.length >= 2) {
      const selInFirstTwo: boolean = ok[0].index === this.selectedIndex
        || ok[1].index === this.selectedIndex
      if (!selInFirstTwo) {
        for (let i = 2; i < ok.length; i++) {
          if (ok[i].index === this.selectedIndex) {
            return [ok[0], ok[i]]
          }
        }
      }
      return [ok[0], ok[1]]
    }

    // ② 恰好一条成功：成功 + 最快失败，按下标升序（位置稳定）
    if (ok.length === 1) {
      if (fastestBad === null) {
        return ok
      }
      const pair: Array<DisplayRoute> = [ok[0], fastestBad]
      return pair[0].index <= pair[1].index ? pair : [pair[1], pair[0]]
    }

    // ③ 没有成功方案：只展示最快的一条，避免列 3 条失败方案让人更犹豫
    if (fastestBad !== null) {
      return [fastestBad]
    }
    return []
  }

  /** 当前端点的显示名（读 @Prop，保证地名变化能被感知） */
  private endpointText(which: string): string {
    return which === 'origin' ? this.originLabel : this.destinationName
  }

  /** 方案名：规避路线固定叫"规避路线"，其余按非规避顺序编号 */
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

  // ==============================
  // 视觉小组件
  // ==============================

  /** 小号圆角短标签（方案卡 / 信息行共用） */
  @Builder
  TagChip(labelText: string, chipColor: ResourceColor) {
    Text(labelText)
      .fontSize(TEXT_CAPTION_SMALL - 3)
      .fontColor(chipColor)
      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
      .backgroundColor(COLOR_BUTTON_BACKGROUND)
      .borderRadius(4)
  }

  /** 途经点图标：空心圆环 + 中心实心点（与起终点实心徽标区分） */
  @Builder
  ViaPointIcon() {
    Stack() {
      Column()
        .width(16)
        .height(16)
        .borderRadius(8)
        .border({ width: 2.5, color: COLOR_ACCENT })

      Column()
        .width(6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(COLOR_ACCENT)
    }
    .width(SIZE_ICON)
    .height(SIZE_ICON)
    .alignContent(Alignment.Center)
  }

  /** 避让点图标：琥珀色环形（蓝=要经过，琥珀=要躲开） */
  @Builder
  AvoidPointIcon() {
    Stack() {
      Column()
        .width(16)
        .height(16)
        .borderRadius(8)
        .border({ width: 2.5, color: COLOR_STATUS_WARNING })

      Column()
        .width(6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(COLOR_STATUS_WARNING)
    }
    .width(SIZE_ICON)
    .height(SIZE_ICON)
    .alignContent(Alignment.Center)
  }

  // ==============================
  // 头部：起终点 + 途经/避让点 + 结论
  // ==============================

  /**
   * 起终点行：平时是"起/终 徽标 + 地点名 + 修改"，点击后原地切成输入框 + 建议列表。
   *
   * 【地点名不能当参数传】@Builder 按值传参不是响应式的：父组件 originLabel 变了，
   * 传进来的 value 仍是旧值，行上文字会停在首次渲染的结果。所以只传常量型参数
   * （which/tag/tagColor），地名在内部读 this.originLabel / this.destinationName。
   */
  @Builder
  EndpointRow(which: string, tag: string, tagColor: ResourceColor) {
    Column() {
      Row() {
        Text(tag)
          .fontSize(11)
          .fontColor(COLOR_TEXT_ON_COLOR)
          .width(SIZE_ICON)
          .height(SIZE_ICON)
          .textAlign(TextAlign.Center)
          .borderRadius(SIZE_ICON / 2)
          .backgroundColor(tagColor)

        if (this.editingEnd === which) {
          // 本地 draft 做输入缓冲，不回绑 editingText：
          // 受控写法下父组件每次 onChange 回写都会重设文本，中文输入法组合期间光标会跳到末尾。
          //
          // 【必须有可见的输入框外观】原来输入框是透明无边框、padding 归零，
          // 跟普通文本行长得一模一样，右边却凭空多出「确定」「✕」两个按钮——
          // 看着像"文字后面挂了两个按钮"，不知道哪里能打字。给底色 + 圆角 + 内边距。
          //
          // 【上下内边距必须显式归零】TextInput 自带上下内边距（约 8+8），
          // 在固定高度里它会把 12vp 的字压掉半行——这就是"输入状态下文字展示不全"。
          // 高度也要留够：行高 38 - 上下各 3 留白 = 32，字高约 17，余量充足。
          // 左右各 8 是内容留白，不能省，否则第一个字会贴到圆角上。
          TextInput({ text: this.editDraft, placeholder: which === 'origin'
            ? '起点（默认我的位置）' : '终点' })
            .placeholderColor(COLOR_TEXT_MUTED)
            .fontColor(COLOR_TEXT_PRIMARY)
            .fontSize(TEXT_CAPTION_SMALL)
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .padding({ left: 8, right: 8, top: 0, bottom: 0 })
            .layoutWeight(1)
            .height(32)
            .margin({ left: 8 })
            .enterKeyType(EnterKeyType.Done)
            .onChange((v: string) => {
              this.editDraft = v
              this.onEditTextChange(v)
            })
            .onSubmit(() => {
              this.onConfirmEndpoint(which, this.editDraft)
            })

          // 「确定」「✕」都收成窄按钮：这一行在手机上只有约 320vp，
          // 两个文字按钮（各约 40vp）会把输入框挤到放不下一个完整地名。
          Text('确定')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_BRAND_BUTTON)
            .padding({ left: 6, right: 6, top: 5, bottom: 5 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .margin({ left: 5 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onConfirmEndpoint(which, this.editDraft)
            })

          Text('✕')
            .fontSize(SIZE_ICON)
            .fontColor(COLOR_TEXT_MUTED)
            .width(SIZE_ICON_TOUCH)
            .height(SIZE_ICON_TOUCH)
            .textAlign(TextAlign.Center)
            .margin({ left: 1 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onCancelEdit()
            })
        } else {
          Text(this.endpointText(which).length > 0
            ? this.endpointText(which)
            : (which === 'origin' ? '我的位置' : '未设置'))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(this.endpointText(which).length > 0 ? COLOR_TEXT_PRIMARY : COLOR_TEXT_MUTED)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .margin({ left: 8 })

          // 历史入口已移除（2026-11-23）：它跳的是底部「收藏」tab，等于放弃当前规划
          // 跳去另一个页面，是上下文断裂最严重的一种跳转；而"再去一次"这个真实需求
          // 已经由「收藏路线」覆盖（存的是折线快照，可直接导航，比历史更强）。
          // 历史本身仍在「收藏」页的独立分区里，功能不丢，只是不再从终点行绕进去。
          if (this.canEditEndpoints) {
            Text('修改')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.onEditEndpoint(which)
              })
          }
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      // 固定行高：编辑态与非编辑态一样高，切进切出时下方内容不会上下窜
      .height(48)

      // 编辑态建议：当前位置 + 历史/常用地点，点一条直接确定
      if (this.editingEnd === which) {
        Column() {
          if (which === 'origin') {
            Row() {
              Text('◎')
                .fontSize(SIZE_ICON)
                .fontColor(COLOR_STATUS_SUCCESS)
              Text('使用我的位置')
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_TEXT_PRIMARY)
                .margin({ left: 6 })
            }
            .width('100%')
            .padding({ left: 26, top: 7, bottom: 7 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onUseMyLocation()
            })
          }

          if (this.editSuggestions.length > 0) {
            Divider()
              .strokeWidth(0.5)
              .color(COLOR_BORDER_TEXT)
              .margin({ left: 26 })

            ForEach(this.editSuggestions.slice(0, 4), (s: string) => {
              Row() {
                Text('⌕')
                  .fontSize(SIZE_ICON)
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
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                // 先把选中的文字落进草稿，再提交，保证输入框与最终生效值一致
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

  /** 手动添加的点位行（途经点/避让点共用结构，只换图标与文案） */
  @Builder
  ManualPointRow(isVia: boolean, index: number, p: mapCommon.LatLng) {
    Row() {
      if (isVia) {
        this.ViaPointIcon()
      } else {
        this.AvoidPointIcon()
      }

      Text((isVia ? '途经点 ' : '避让点 ') + (index + 1) + '（'
        + p.latitude.toFixed(4) + ', ' + p.longitude.toFixed(4) + '）')
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_PRIMARY)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .margin({ left: 8 })

      Text('✕')
        .fontSize(SIZE_ICON)
        .fontColor(COLOR_TEXT_MUTED)
        .width(SIZE_ICON_TOUCH)
        .height(SIZE_ICON_TOUCH)
        .textAlign(TextAlign.Center)
        .margin({ left: 4 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          if (isVia) {
            this.onRemoveViaWaypoint(index)
          } else {
            this.onRemoveAvoidPoint(index)
          }
        })
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ top: 6, bottom: 6 })
  }

  /**
   * 进京证持证状态：默认折叠成一行胶囊，点开才露出三档。
   *
   * 【为什么折叠】它直接决定"哪些执法类型还会计入规避"：
   * 办了六环外证后，六环外的执法点位不再拍本车，规避算法就不该为它们绕路。
   * 但它属于**规划前的输入条件**，放在起终点后面正好归入"输入区"；
   * 展开成三档按钮会横插一段，把用户的视线从起终点拦到结论之前——
   * 而进京证状态的实际变动频率极低（一年办几次证），常驻展开是拿
   * 高频可见性去换一个低频操作。
   *
   * 【胶囊上显示当前值】折叠不等于隐藏信息：`进京证 · 未办理` 一句话
   * 就交代了当前口径，用户想改才点开。这比"进京证"标签 + 三档里某个高亮
   * 更省地方，也更明确（不用在三个里找哪个是选中的）。
   *
   * 【六环内档位置灰不可点】办了六环内证的用户大概率不会用这个应用
   * （六环内已合法，没什么可规避的），本期不开放。
   * 判定逻辑（PermitStatusService.enforcementApplies）已按它写好，
   * 将来放开只需把 spec.selectable 改成 true，UI 不用动。
   *
   * 【ForEach key 带选中态】ArkUI 的 ForEach 对已存在的 key 不会重新执行
   * itemGenerator，key 里不带选中态的话点了按钮高亮不会变。
   */
  @Builder
  PermitStatusRow() {
    Column() {
      // 折叠态：一行胶囊。点整行切换展开，热区覆盖整条而不只是文字。
      Row({ space: 5 }) {
        Text('进京证')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_SECONDARY)

        Text('·')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)

        // 当前持有状态：折叠时唯一的有效信息，必须显示
        Text(this.permitLabel())
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontWeight(FontWeight.Medium)
          .fontColor(COLOR_ACCENT)

        // 非高峰时段才提示：高峰限行点位此时不计入，直接影响下面的数字口径
        if (!isPeakHoursNow()) {
          Text('（非高峰，限行点位不计入）')
            .fontSize(TEXT_CAPTION_SMALL - 2)
            .fontColor(COLOR_TEXT_MUTED)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        } else {
          Blank()
        }

        Text(this.permitRowExpanded ? '▴' : '▾')
          .fontSize(TEXT_CAPTION_SMALL - 2)
          .fontColor(COLOR_ACCENT)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ top: 5, bottom: 5 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(() => {
        this.permitRowExpanded = !this.permitRowExpanded
      })

      if (this.permitRowExpanded) {
        Row({ space: 6 }) {
          ForEach(PERMIT_STATUS_SPECS, (spec: PermitStatusSpec) => {
            Text(spec.label)
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(spec.value === this.permitStatus && spec.selectable
                ? COLOR_TEXT_ON_COLOR : COLOR_TEXT_SECONDARY)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(4)
              .backgroundColor(spec.value === this.permitStatus && spec.selectable
                ? COLOR_ACCENT : COLOR_BUTTON_BACKGROUND)
              .border({ width: 0.5, color: COLOR_BORDER_TEXT })
              // 未开放的档位置灰：降低不透明度 + 点击直接 return
              .opacity(spec.selectable ? 1 : 0.4)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                if (!spec.selectable) {
                  return
                }
                this.onSelectPermit(spec.value)
                // 选完自动收起：选一次是低频操作，收起来把空间还给方案卡
                this.permitRowExpanded = false
              })
          }, (spec: PermitStatusSpec): string => 'permit-' + spec.value
            + (spec.value === this.permitStatus ? '-on' : '-off')
            + (spec.selectable ? '' : '-dis'))
        }
        .width('100%')
        .margin({ top: 2, bottom: 4 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 当前进京证状态的短标签（折叠胶囊上显示） */
  private permitLabel(): string {
    for (let i = 0; i < PERMIT_STATUS_SPECS.length; i++) {
      if (PERMIT_STATUS_SPECS[i].value === this.permitStatus) {
        return PERMIT_STATUS_SPECS[i].label
      }
    }
    return PERMIT_STATUS_SPECS[0].label
  }

  @Builder
  PanelHeader() {
    Column() {
      // 拖拽条：唯一的档位切换入口——按住上下拖动，松手吸附到最近档位。
      //
      // 【为什么去掉点击切换和"展开/收起"按钮】
      // 之前白条点按、胶囊按钮、拖动三种方式都能改档位，功能重复且互相干扰
      // （用户反馈"白条和按钮重复"）。现在只保留最符合直觉的一种：
      // 按住白条上下拖，跟手移动，松手自动吸附到 收起 / 常规 / 展开 三档之一。
      // 白条本身加高到 24vp，按住更容易。
      Row() {
        Column()
          .width(40)
          .height(4)
          .borderRadius(2)
          .backgroundColor(COLOR_BORDER_TEXT)
      }
      .width('100%')
      .height(DRAG_BAR_HEIGHT)
      .justifyContent(FlexAlign.Center)
      // 跟手拖动：onActionUpdate 实时改高度，onActionEnd 吸附。
      // 不用 animateTo 包 onActionUpdate——跟手要求零延迟，动画只用在吸附那一下。
      .gesture(
        PanGesture({ fingers: 1, distance: 4 })
          .onActionStart(() => {
            this.dragStartHeightVp = this.panelMaxHeightVp
          })
          .onActionUpdate((event: GestureEvent) => {
            const next: number = this.dragStartHeightVp - event.offsetY
            const minH: number = ROUTE_PANEL_COLLAPSED_HEIGHT_VP
            const maxH: number = this.expandedHeightVp()
            this.panelMaxHeightVp = Math.max(minH, Math.min(maxH, next))
          })
          .onActionEnd(() => {
            this.snapToNearestLevel()
          })
      )

      // 标题行
      Row() {
        Text('路线规划')
          .fontSize(TEXT_PAGE_TITLE - 8)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT_PRIMARY)

        Blank()

        // 起终点调换：放在标题栏，不放起点行里。
        // 【为什么不放在起终两行之间】中间夹着途经点列表（起 → 途经 → 终），
        // 跨行居中的按钮位置会随途经点数量上下漂移。
        // 【为什么不放起点行右侧】调换作用的是起终这一对，挂在起点单端上会被读成
        // "这一行又多挂了个按钮"，和旁边的「修改」同权重、语义不清。
        if (this.canEditEndpoints) {
          Row() {
            Text('⇅')
              .fontSize(SIZE_ICON)
              .fontColor(COLOR_ACCENT)
              .textAlign(TextAlign.Center)
          }
          .width(SIZE_ICON_TOUCH)
          .height(SIZE_ICON_TOUCH)
          .justifyContent(FlexAlign.Center)
          .borderRadius(SIZE_ICON_TOUCH / 2)
          .backgroundColor(COLOR_BUTTON_BACKGROUND)
          .margin({ right: 8 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.onSwapEndpoints()
          })
        }

        // 关闭按钮：档位切换已交给拖拽条，这里只留"关闭"，避免功能重复
        Row() {
          Text('✕')
            .fontSize(SIZE_ICON)
            .fontColor(COLOR_TEXT_MUTED)
            .textAlign(TextAlign.Center)
        }
        .width(SIZE_ICON_TOUCH)
        .height(SIZE_ICON_TOUCH)
        .justifyContent(FlexAlign.Center)
        .borderRadius(SIZE_ICON_TOUCH / 2)
        .backgroundColor(COLOR_BUTTON_BACKGROUND)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.onClose()
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: SPACE_PAGE_PADDING + 4, right: SPACE_PAGE_PADDING + 4, bottom: 2 })

      // 起终点与途经点按经过顺序纵向排列：起 → 途经 → 终 → 避让点
      // 收起档不做条件渲染（否则切换瞬间内容消失、动画断裂）：
      // 始终渲染，靠面板的 maxHeight + clip 把这一整段裁到可视区外。
      Column() {
          this.EndpointRow('origin', '起', COLOR_STATUS_SUCCESS)

          ForEach(this.viaWaypoints, (p: mapCommon.LatLng, index: number) => {
            this.ManualPointRow(true, index, p)
          }, (p: mapCommon.LatLng, index: number): string => 'via-' + index + '-'
            + p.latitude.toFixed(6) + '-' + p.longitude.toFixed(6))

          this.EndpointRow('destination', '终', COLOR_STATUS_ERROR)

          ForEach(this.avoidPoints, (p: mapCommon.LatLng, index: number) => {
            this.ManualPointRow(false, index, p)
          }, (p: mapCommon.LatLng, index: number): string => 'avoid-' + index + '-'
            + p.latitude.toFixed(6) + '-' + p.longitude.toFixed(6))

          // 长按选点提示已移入底部「清单与比对说明」折叠区：
          // 这是一次性告知，常驻占 5.5% 面板高度，用户看第二遍就是噪音。

          // 进京证持证状态：决定哪些执法类型还会计入规避计算
          this.PermitStatusRow()

          // 规划结论横幅：只在"有事要说"时出现，即规避失败/降级。
          //
          // 【成功态为什么不显示】成功时这条横幅讲的是"已生成规避路线，全程不经过在拍点位"，
          // 而下方清单结论行（见 PanelBody 的"途经拍摄点比对"）用绿字讲了同一件事，
          // 两处相隔不到一个方案卡的高度，属于同屏重复。而且横幅原先把"成功"说了两遍
          // （"规划成功"+"已生成"）。成功是默认预期，不是需要强调的异常——
          // 绿色结论文案留在清单行承担收尾就够，横幅的视觉重量应该留给失败。
          //
          // 【resultText 仍然保留、不裁减】它同时是收藏快照的 summary（RouteSnapshotService）
          // 和历史列表的副标题（RouteHistoryPage），在这里只是不渲染成功态而已。
          if (this.resultText !== '' && !this.resultOk) {
            Row() {
              Divider()
                .vertical(true)
                .strokeWidth(3)
                .height(16)
                .color(COLOR_STATUS_WARNING)
                .margin({ right: 8 })

              Text(this.resultText)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_STATUS_WARNING)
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

          // 收藏这条路线：已并入方案卡右上角的 ☆（见 RouteCard）。
          // 原来这里是独立一行，占面板 5.8% 高度且语义错位（收藏的是路线，不是规划）。

          // searchNote（搜索提前结束）仍留在底部「说明」折叠区：
          // 它是"结果可能不是最优"的免责口径，属于看细节时才需要的信息。
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: SPACE_PAGE_PADDING + 4, right: SPACE_PAGE_PADDING + 4 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    // 头部不参与压缩：起终点必须始终可见
    .flexShrink(0)
    // 实测高度回写：中部滚动区的上限要靠它算出来（见 bodyMaxHeightVp）
    .onAreaChange((_old: Area, now: Area) => {
      const h: number = Number(now.height)
      if (Math.abs(h - this.headerHeightVp) > 1) {
        this.headerHeightVp = h
      }
    })
  }

  // ==============================
  // 中部：方案列表与比对清单
  // ==============================

  /**
   * 方案卡：一屏内快速对比几条路线的"时间 / 距离 / 风险"。
   *
   * 信息层级（从上到下、从重到轻）：
   *   1) 时长——最大最粗，选方案第一看的就是它
   *   2) 风险标签——"无拍摄点/拍摄点 N"决定愿不愿意走这条路
   *   3) 距离 + 红绿灯 + 限行——补充判断
   *
   * 选中态用「左侧 3vp 主色竖条 + 主色细边 + 浅底」三重标记：
   * 只靠底色时在浅色主题下几乎看不出来（实测），竖条是最稳的视觉锚点。
   */
  @Builder
  RouteCard(route: RoutePlanItem, index: number, selected: boolean) {
    Column() {
      // 第一行：时长 + 风险标签 + 选中勾
      Row() {
        Text(formatDurationS(route.durationSeconds))
          .fontSize(TEXT_PAGE_TITLE - 3)
          .fontWeight(FontWeight.Bold)
          .fontColor(selected ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)

        Row({ space: 5 }) {
          // "最快"只给第一条非规避方案：navi 按最优排序，第一条即最快
          if (index === 0 && !route.isAvoiding) {
            this.TagChip('最快', COLOR_ACCENT)
          }
          if (route.isAvoiding) {
            this.TagChip('规避路线', COLOR_STATUS_SUCCESS)
          }
          // 【不是"无拍摄点"就是"拍摄点 N"，绝不印 -1】
          // -1 是"还没评估出来"的哨兵值（见 selectedCameraCount）。早先这里走
          // else 分支直接拼数字，比对没回填时卡片就出现「拍摄点 -1」。
          // 未评估时宁可不显示这个标签：它不影响用户决策，印出来只会让人困惑。
          if (this.cardCameraCount(route, index) === 0) {
            this.TagChip('无拍摄点', COLOR_STATUS_SUCCESS)
          } else if (this.cardCameraCount(route, index) > 0) {
            this.TagChip('拍摄点 ' + this.cardCameraCount(route, index), COLOR_STATUS_WARNING)
          }
        }
        .margin({ left: 8 })

        Blank()

        // 收藏这条路线：放在方案卡里而不是独立一行。
        // 收藏的对象是"这条路线"（存的是折线快照），长在路线卡上语义才对；
        // 独立成行既占了 5.8% 面板高度，又让人误以为收藏的是"整个规划"。
        // 已收藏后不再响应点击——取消收藏在收藏页做，这里只表达状态。
        Row() {
          Text(this.routeFavorited ? '★' : '☆')
            .fontSize(SIZE_ICON)
            .fontColor(this.routeFavorited ? COLOR_STATUS_SUCCESS : COLOR_TEXT_MUTED)
        }
        .width(SIZE_ICON_TOUCH)
        .height(SIZE_ICON_TOUCH)
        .justifyContent(FlexAlign.Center)
        .margin({ right: 2 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          if (!this.routeFavorited) {
            this.onFavoriteRoute()
          }
        })

        // 选中标记：实心圆 + 白勾
        this.SelectedMark(selected)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 第二行：距离 · 红绿灯 · 限行（次要信息，弱化处理）
      Row({ space: 4 }) {
        Text(formatDistanceM(route.distanceMeters))
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_SECONDARY)

        Text('·')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)

        Text('红绿灯 ' + (route.trafficLightCount >= 0
          ? route.trafficLightCount : '未知'))
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)

        if (route.destinationRestricted) {
          Text('·')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
          Text('目的地限行')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_STATUS_WARNING)
        }

        Blank()

        Text(this.routeName(route, index))
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .margin({ top: 5 })
    }
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .borderRadius(SIZE_BUTTON_RADIUS + 2)
    .backgroundColor(selected ? COLOR_BUTTON_BACKGROUND : Color.Transparent)
    // 分边边框：选中时左侧 3vp 主色竖条（视觉锚点）+ 四周 1vp 主色细边；
    // 未选中时左侧同样留 3vp 但用极淡的边框色，保证两种状态宽度一致不跳动。
    .border({
      width: {
        left: 3,
        top: selected ? 1 : 0.5,
        right: selected ? 1 : 0.5,
        bottom: selected ? 1 : 0.5
      },
      color: {
        left: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        top: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        right: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        bottom: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT
      },
      radius: SIZE_BUTTON_RADIUS + 2
    })
    .margin({ top: index === 0 ? 2 : 0, bottom: 8 })
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
    .onClick(() => {
      if (index !== this.selectedIndex) {
        this.onSelectRoute(index)
      }
    })
  }

  /**
   * 方案卡选中标记：实心圆 + 白勾（未选中时只留空心圆框）。
   *
   * 【为什么不再用 Text('✓') 自己当圆】字号和圆一样大（都是 SIZE_ICON）时，
   * 字形的行高与基线偏移会把勾挤出圆外，再叠上 1vp 边框只会更偏。
   * 改成固定尺寸的圆形容器 + 居中的矢量勾，和 MinePage 协议勾选框同一写法。
   */
  @Builder
  SelectedMark(selected: boolean) {
    Row() {
      if (selected) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor([COLOR_TEXT_ON_COLOR])
      }
    }
    .width(SIZE_ICON)
    .height(SIZE_ICON)
    .borderRadius(SIZE_ICON / 2)
    .backgroundColor(selected ? COLOR_ACCENT : Color.Transparent)
    .border({
      width: 1,
      color: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT
    })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .flexShrink(0)
  }

  /**
   * 并排方案卡（宽度约半屏）：两条成功路线对比时用。
   *
   * 窄卡片放不下"时长 + 标签"横排，改成纵向堆叠：
   *   时长（大字）→ 距离 → 风险标签
   * 标签用短文案（"无拍摄点"→"无拍摄点"已是最短；"规避路线"→"规避"）。
   */
  @Builder
  RouteCardCompact(route: RoutePlanItem, index: number, selected: boolean) {
    Column() {
      // 时长 + 选中勾
      Row() {
        Text(formatDurationS(route.durationSeconds))
          .fontSize(TEXT_PAGE_TITLE - 6)
          .fontWeight(FontWeight.Bold)
          .fontColor(selected ? COLOR_ACCENT : COLOR_TEXT_PRIMARY)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        this.SelectedMark(selected)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 距离
      Text(formatDistanceM(route.distanceMeters))
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
        .maxLines(1)
        .margin({ top: 3 })

      // 风险标签（窄卡只放一个最关键的）
      Row({ space: 4 }) {
        if (this.cardCameraCount(route, index) === 0) {
          this.TagChip(route.isAvoiding ? '规避·无拍摄点' : '无拍摄点', COLOR_STATUS_SUCCESS)
        } else if (this.cardCameraCount(route, index) > 0) {
          this.TagChip('拍摄点 ' + this.cardCameraCount(route, index), COLOR_STATUS_WARNING)
        } else if (route.isAvoiding) {
          // 未评估出点位数时，至少把"这是规避路线"这个确定信息显示出来
          this.TagChip('规避', COLOR_STATUS_SUCCESS)
        }
        Blank()
      }
      .width('100%')
      .margin({ top: 5 })
    }
    .padding({ left: 10, right: 10, top: 9, bottom: 9 })
    .borderRadius(SIZE_BUTTON_RADIUS + 2)
    .backgroundColor(selected ? COLOR_BUTTON_BACKGROUND : Color.Transparent)
    .border({
      width: {
        left: 3,
        top: selected ? 1 : 0.5,
        right: selected ? 1 : 0.5,
        bottom: selected ? 1 : 0.5
      },
      color: {
        left: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        top: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        right: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT,
        bottom: selected ? COLOR_ACCENT : COLOR_BORDER_TEXT
      },
      radius: SIZE_BUTTON_RADIUS + 2
    })
    .onClick(() => {
      if (index !== this.selectedIndex) {
        this.onSelectRoute(index)
      }
    })
  }

  /** 清单单行：名称 / 执法类型（含"停拍""待确认"标注）/ 距路线距离 */
  @Builder
  CameraListRow(item: MatchedCamera) {
    Row() {
      Text(item.data.title)
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_PRIMARY)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      Text(this.cameraTypeText(item)
        + (item.data.pointStatus === CameraPointStatus.INACTIVE ? '（停拍）'
          : (item.data.pointStatus === CameraPointStatus.UNCERTAIN ? '（待确认）' : '')))
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(item.data.pointStatus !== undefined
          && item.data.pointStatus === CameraPointStatus.INACTIVE
            ? COLOR_CAMERA_STOPPED : COLOR_STATUS_WARNING)
        .margin({ left: 8 })

      Text('距路线 ' + Math.round(item.distanceMeters) + '米')
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_MUTED)
        .margin({ left: 8 })
    }
    .width('100%')
    .padding({ top: 5, bottom: 5 })
  }

  /** 当前选中方案"还会被拍到"的点位数；-1 表示尚未评估 */
  private selectedCameraCount(): number {
    if (this.selectedIndex < 0 || this.selectedIndex >= this.routes.length) {
      return -1
    }
    // 【口径统一】以前这里返回 cameraCount（规划器自己的过滤结果），而下面清单
    // 头部用的是 unresolvedCameras().length（本面板 isCameraActive 口径），
    // 同一屏并列出现「拍摄点 13」和「未能避开 14 个」——差 1 个，因为规划器
    // 和 Panel 的点位过滤规则不完全一致（停拍/背向判定细节有出入）。
    // 用户只关心"还会不会被拍、几个"，不关心两套算法怎么差出来的，
    // 所以面板内一律以 unresolvedCameras() 为准，cameraCount 只留给
    // displayRoutes() 做"成功/失败"分类（那里要的是每个方案各自的结果）。
    //
    // 【-1 不伪装成 0】matchedCameras 为空有两种含义：点位池还没建好（规划刚结束、
    // 比对未回填），或这条路线 150 米内确实一个设备都没有。早先代码统一退回
    // cameraCount，于是出现「卡片显示 拍摄点 -1、下面清单显示 未能避开 6 个」
    // 的同屏矛盾（真机实测复现）。
    // 现在如实区分：cameraCount>=0 说明规划器已评估过，可以直接用；
    // 只有 -1（未评估）才返回 -1，由展示层跳过这个标签而不是把 -1 印出来。
    // 配套修复：ForEach 的 key 里编入了本方法的结果，见 displayRoutes 的两处 key——
    // 否则 @Builder 按值传参 + key 不变会让卡片节点停留在首次渲染的旧值上。
    if (this.matchedCameras.length === 0) {
      return this.routes[this.selectedIndex].cameraCount
    }
    return this.unresolvedCameras().length
  }

  /**
   * 方案卡上的风险点位数；-1 表示"还没评估出来"，调用方应跳过该标签。
   *
   * 选中方案用明细口径（与清单头部一致）；未选中的方案没有对应的 matchedCameras，
   * 只能退回它自己的 cameraCount——两张卡的数字可能来自不同算法，但这是原样呈现
   * 各自方案的评估结论，不比"同屏两个口径打架"更糟。
   */
  private cardCameraCount(route: RoutePlanItem, index: number): number {
    if (index === this.selectedIndex) {
      return this.selectedCameraCount()
    }
    return route.cameraCount
  }

  @Builder
  PanelBody() {
    Scroll() {
      Column() {
        if (this.awaitingConfirm) {
          // 等待确认：只给一句提示，方案列表/loading/错误都让位
          Text('点击下方按钮开始规划路线')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 12, bottom: 4 })
        } else if (this.loading) {
          // 【为什么不用 LoadingProgress 转圈】转圈是主线程驱动的属性动画：
          // 规划期间主线程被同步计算占满时它必然停住，看起来就像"卡死"——
          // 这不是动画写错了，是它天生依赖连续帧。改成静态圆点 + 阶段文案：
          // 文案只在阶段切换时更新一次，而那些切换点恰好都落在让帧位置，
          // 所以哪怕中间夹着几百毫秒的计算块，用户看到的也是"一步一步在推进"。
          Row() {
            Text('●')
              .fontSize(13)
              .fontColor(COLOR_ACCENT)

            Text(this.planStageText.length > 0 ? this.planStageText : '正在规划路线…')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_SECONDARY)
              .layoutWeight(1)
              .margin({ left: 8 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .margin({ top: 12 })

          Text('复杂路线需要几秒，请稍候（不会中断）')
            .fontSize(TEXT_CAPTION_SMALL - 2)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 4, left: 21 })
        } else if (this.message !== '') {
          Text(this.message)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_STATUS_ERROR)
            .width('100%')
            .margin({ top: 12 })
        } else if (this.routes.length === 0) {
          // 切换进京证状态会清空旧路线并置 stale=true，避免展示基于旧点位池的误导性结论。
          // 此时没有可展示的方案卡，直接给出明确引导，不能落入下方空列表兜底显示"途经拍摄点：无"。
          Text(this.stale ? '规划条件已变更，请点击下方按钮重新规划路线' : '暂无路线方案，请重新规划')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .margin({ top: 12, bottom: 4 })
        } else {
          // 方案展示：只列"值得看"的方案（详见 displayRoutes 的展示策略）。
          //   2 条 → 并排对比（宽度各半，用 compact 卡）
          //   1 条 → 单列全宽（信息量更足）
          if (this.displayRoutes().length >= 2) {
            Row({ space: 8 }) {
              ForEach(this.displayRoutes(), (item: DisplayRoute) => {
                Column() {
                  this.RouteCardCompact(item.route, item.index, item.index === this.selectedIndex)
                }
                .layoutWeight(1)
                // key 必须带选中态：ForEach 对已存在的 key **不会重新执行 itemGenerator**，
                // 只在数组变化时对新增项求值。若 key 只含方案下标，切换方案时
                // 两张卡都被判为"已存在"、直接复用旧节点，高亮永远停在原来的卡上
                // （用户反馈的"选择状态不变"就是这个）。把选中态编进 key，
                // 切换时 key 变化 → 该项按新节点重建 → 高亮跟着换。
              }, (item: DisplayRoute): string => 'cmp-' + item.index + '-'
                + item.route.distanceMeters + '-' + item.route.durationSeconds
                + '-' + this.cardCameraCount(item.route, item.index)
                + (item.index === this.selectedIndex ? '-sel' : '-ns'))
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
          } else {
            ForEach(this.displayRoutes(), (item: DisplayRoute) => {
              this.RouteCard(item.route, item.index, item.index === this.selectedIndex)
            }, (item: DisplayRoute): string => 'one-' + item.index + '-'
              + item.route.distanceMeters + '-' + item.route.durationSeconds
              + '-' + this.cardCameraCount(item.route, item.index)
              + (item.index === this.selectedIndex ? '-sel' : '-ns'))
          }

          // 红绿灯 / 目的地限行已并入每张方案卡的第二行：
          // 放在卡片外只能显示"主选方案"的，切换方案时信息对不上；进卡片后每条路线各自展示。

          // 途经拍摄点比对
          //
          // 【为什么成功方案不列明细】matchedCameras 是"150 米内"的全部点位（含背向、
          // 含停拍），而卡片上的 cameraCount 是判过方向的"真会被拍到"数量。
          // 成功方案（cameraCount=0）下这两个数天然对不上：卡片说"无拍摄点"，
          // 下面却列着十几条"（背向）"设备——用户会问"都成功了还列这些干嘛"。
          // 所以成功方案只给一句结论，把"附近有设备但拍不到"这层信息压进括号里，
          // 明细只在真正有风险（cameraCount>0）时才展开。
          // 【成功方案不列明细】matchedCameras 已按同源判定过滤，成功方案（cameraCount=0）
          // 下它本身就是空或只剩停拍点位——都不该列给用户看：
          // 卡片说"无拍摄点"、下面却列着十几条设备，用户只会问"都成功了还列这些干嘛"。
          // 所以成功方案只给一句结论，附近有设备这层信息压进括号里。
          Column() {
            if (this.selectedCameraCount() === 0) {
              Row({ space: 5 }) {
                Text('●')
                  .fontSize(8)
                  .fontColor(COLOR_STATUS_SUCCESS)
                Text('本条路线不经过任何在拍点位'
                  + (this.resolvedCameraCount() > 0
                    ? '（' + ROUTE_CAMERA_THRESHOLD_M + ' 米内 ' + this.resolvedCameraCount()
                    + ' 处设备已停拍）'
                    : ''))
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(COLOR_STATUS_SUCCESS)
                  .layoutWeight(1)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            } else if (this.matchedCameras.length === 0) {
              Text('途经拍摄点：无（所选路线 ' + ROUTE_CAMERA_THRESHOLD_M + ' 米范围内未发现内置拍摄点位）')
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
            } else {
              // 只统计"避让没成功"的点位：停拍/背向的不再威胁本行程，列出来只会让用户
              // 误以为规避失败。卡片上的 cameraCount 也是同一口径，两边数字必须相等。
              Row({ space: 5 }) {
                Text('●')
                  .fontSize(8)
                  .fontColor(COLOR_STATUS_ERROR)

                Text('未能避开 ' + this.unresolvedCameras().length + ' 个')
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(COLOR_TEXT_SECONDARY)

                if (this.resolvedCameraCount() > 0) {
                  Text('· 其余 ' + this.resolvedCameraCount() + ' 个不拍本行程')
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(COLOR_TEXT_MUTED)
                }

                Blank()

                // 展开/收起：一行结论足够决策，明细是要"看是哪几个"时才点的。
                // 用箭头旋转而不是替换文案，避免整行宽度跳动。
                Text(this.cameraListExpanded ? '收起' : '明细 ' + this.unresolvedCameras().length)
                  .fontSize(TEXT_CAPTION_SMALL - 1)
                  .fontColor(COLOR_ACCENT)
                  .padding({ left: 6, right: 2 })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.cameraListExpanded = !this.cameraListExpanded
              })

              if (this.cameraListExpanded) {
                Column() {
                  // 长距离路线（外地→北京）可能匹配数百个点位，ForEach 一次性创建会爆 UI
                  // 主线程。只渲染前 MATCHED_CAMERAS_RENDER_MAX 条，其余折叠为计数提示。
                  // 收起态已把渲染压到 0 行，展开态才真正创建节点。
                  ForEach(this.unresolvedCameras().slice(0, MATCHED_CAMERAS_RENDER_MAX),
                    (item: MatchedCamera) => {
                      this.CameraListRow(item)
                    }, (item: MatchedCamera) => item.data.id + '-' + Math.round(item.distanceMeters))
                  if (this.unresolvedCameras().length > MATCHED_CAMERAS_RENDER_MAX) {
                    Text('还有 ' + (this.unresolvedCameras().length - MATCHED_CAMERAS_RENDER_MAX)
                      + ' 个点位未列出')
                      .fontSize(TEXT_CAPTION_SMALL - 1)
                      .fontColor(COLOR_TEXT_MUTED)
                      .width('100%')
                      .margin({ top: 4 })
                  }
                }
                .width('100%')
                .margin({ top: 2 })
              }
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .margin({ top: 10 })
          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
          .backgroundColor(COLOR_BUTTON_BACKGROUND)
          .borderRadius(SIZE_BUTTON_RADIUS)

          // 说明默认折叠。
          //
          // 【为什么只留三段】历史上前端把所有解释性文案都塞在这里（明细口径、
          // 比对精度、规避逻辑、长按用法、进京证档位含义、两种导航差别、路网免责），
          // 展开后是六段密集小字。但用户真正会读的只有两类：
          // ① "这个数字是怎么数的"——不解释就会被当成算错了；
          // ② 免责声明——合规需要，不能删。
          // 长按用法、进京证档位含义、导航差别都已分别落到各自的位置（胶囊本身
          // 就是可点的、导航按钮名已经说明功能），不必在这里重复。
          Row() {
            Text('说明')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_TEXT_MUTED)
            Blank()
            Text(this.notesExpanded ? '收起 ▴' : '展开 ▾')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_ACCENT)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ top: 8, bottom: 8 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.toggleNotes()
          })

          if (this.notesExpanded) {
            Column() {
              // ① 数字口径：不解释的话，用户看到"拍摄点 13"和"未能避开 13 个"
              //    对不上（或旁边一堆设备没列出来）会以为算错了。
              //    这里不能提"双向按 N 米内计"——双向已改成南北/东西两个朝向各判一次，
              //    只有轴向不明的"双向"才退回整圆，写旧口径会与实现相反。
              if (this.selectedCameraCount() !== 0) {
                Text('「拍摄点」只统计还会拍到本车的设备：单向只看前方，'
                  + '双向按南北或东西两个朝向各判一次；停拍的不计入。')
                  .fontSize(TEXT_CAPTION_SMALL - 2)
                  .fontColor(COLOR_TEXT_MUTED)
                  .width('100%')
              }

              // ② 免责：合规需要，不能省。精度数字必须写明，否则等于宣称精确执法位置。
              Text('基于内置点位与路线折线近似比对（' + ROUTE_CAMERA_THRESHOLD_M
                + ' 米），仅供参考，不构成执法位置结论。')
                .fontSize(TEXT_CAPTION_SMALL - 2)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
                .margin({ top: 4 })

              // ③ 规避规则一句话。原先把"途经点上限 / 避让点不占名额 / 导航跟踪进度"
              //    全塞在这一段，读起来像说明书；只留用户真正会疑惑的那半句。
              Text('未能完全避开时用红圈标出仍会经过的点位；进京证状态会影响计入的点位范围。')
                .fontSize(TEXT_CAPTION_SMALL - 2)
                .fontColor(COLOR_TEXT_MUTED)
                .width('100%')
                .margin({ top: 4 })

              // 路网完整性免责（searchNote）：由外部传入，可能为空（不显示）
              if (this.searchNote !== '') {
                Text(this.searchNote)
                  .fontSize(TEXT_CAPTION_SMALL - 2)
                  .fontColor(COLOR_TEXT_MUTED)
                  .width('100%')
                  .margin({ top: 4 })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      // 底部留白加厚：展开档（85% 屏高）下"途经拍摄点"清单或长说明可能顶到 Scroll 底沿，
      // 4vp 太薄用户会感觉"被切断"；加厚到 12vp，最后一条内容与底部按钮区之间留出可见间隙。
      .padding({ left: SPACE_PAGE_PADDING + 4, right: SPACE_PAGE_PADDING + 4, top: 4, bottom: 12 })
    }
    .width('100%')
    // 【为什么是 maxHeight 而不是 layoutWeight】
    // layoutWeight(1) 只在父容器高度确定时才有意义；外层面板用的是 constraintSize.maxHeight
    // （上限，内容自适应），layoutWeight 在这里退化、Scroll 撑到内容全高后被 clip 裁掉，
    // 表现就是"滑不动"。改成绝对上限：面板上限 − 头 − 底，滚动区拿到确定约束。
    // 内容少时 maxHeight 不生效，滚动区仍按内容收缩，面板照旧贴合内容、不留白。
    .constraintSize({ maxHeight: this.bodyMaxHeightVp() })
    // 非滚动态（收起档 / 等待确认 / loading / 报错 / 无方案）不需要吃掉剩余空间：
    // 收起档面板只有 70vp，这里若撑开会把头部挤变形。
    .flexShrink(this.panelLevel === 0 || this.awaitingConfirm
      || this.loading || this.message !== '' || this.routes.length === 0 ? 0 : 1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    // 内容不足一屏时也能拉出回弹：边界反馈是上架 UX 检测项
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ==============================
  // 底部：固定按钮区
  // ==============================

  /**
   * 底部按钮区。作为三段结构的第三段，天然占位——
   * 不靠 justifyContent/margin 去"贴底"，所以永远不会被上方内容顶走。
   */
  @Builder
  PanelFooter() {
    Column() {
      if (this.awaitingConfirm) {
        Text('开始规划')
          .fontSize(TEXT_BUTTON)
          .fontColor(COLOR_TEXT_BRAND_BUTTON)
          .fontWeight(FontWeight.Medium)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 11, bottom: 11 })
          .backgroundColor(COLOR_ACCENT)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.onStartPlan()
          })
      } else if (!this.loading && this.stale) {
        // 过期态：起终点/途经点/避让点/进京证改过但没重算。导航入口必须让位——
        // 这时地图上的线还是旧的（或已因进京证口径变化而清空），按它导航等于无视刚改的条件。
        // 提示行说清"为什么按钮变了"，否则用户会以为导航功能消失了。
        //
        // 【文案不枚举具体改了什么】stale 的来源有多种（加/删途经点、加/删避让点、
        // 起终点调换、进京证状态切换），逐个列会变成 20 多字的长句，且以后再加又要改文案。
        // 统一说"规划条件"，语义准、字数少。
        Column() {
          Text('规划条件已变更，需重新规划')
            .fontSize(TEXT_CAPTION_SMALL - 2)
            .fontColor(COLOR_TEXT_MUTED)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 6 })
          Text('重新规划')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_TEXT_BRAND_BUTTON)
            .fontWeight(FontWeight.Medium)
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ top: 11, bottom: 11 })
            .backgroundColor(COLOR_ACCENT)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onStartPlan()
            })
        }
        .width('100%')
      } else if (!this.loading && this.manualDetourAvailable && this.routes.length > 0) {
        Text('尝试自动绕行')
          .fontSize(TEXT_BUTTON)
          .fontColor(COLOR_ACCENT)
          .fontWeight(FontWeight.Medium)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 11, bottom: 11 })
          .borderRadius(SIZE_BUTTON_RADIUS)
          .border({ width: 0.5, color: COLOR_ACCENT })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.onRetryDetour()
          })
      } else if (!this.loading && this.routes.length === 0) {
        // 规划失败态或空方案兜底态：失败原因已在上方 message/body 区展示，底部必须留一个
        // 「重新规划」出口——否则底部完全空白，用户只能退出面板重进，
        // 弱网或状态异常场景下这个死胡同会被反复踩到。
        Text('重新规划')
          .fontSize(TEXT_BUTTON)
          .fontColor(COLOR_TEXT_BRAND_BUTTON)
          .fontWeight(FontWeight.Medium)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 11, bottom: 11 })
          .backgroundColor(COLOR_ACCENT)
          .borderRadius(SIZE_BUTTON_RADIUS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.onStartPlan()
          })
      } else if (!this.loading && this.message === '' && this.routes.length > 0) {
        // 两种导航并列：应用内导航保住规避结果，花瓣地图提供完整行车引导
        Row({ space: 8 }) {
          Text('应用内导航')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_TEXT_BRAND_BUTTON)
            .fontWeight(FontWeight.Medium)
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .padding({ top: 11, bottom: 11 })
            .backgroundColor(COLOR_ACCENT)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onStartNavi()
            })

          Text('花瓣地图导航')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_ACCENT)
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .padding({ top: 11, bottom: 11 })
            .borderRadius(SIZE_BUTTON_RADIUS)
            .border({ width: 0.5, color: COLOR_ACCENT })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.onPetalNavi()
            })
        }
        .width('100%')

        // 两种导航的差别说明已移入「清单与比对说明」折叠区：
        // 按钮区只放操作，解释性文案不占这块最贵的位置。
      }
    }
    .width('100%')
    .padding({
      left: SPACE_PAGE_PADDING + 4,
      right: SPACE_PAGE_PADDING + 4,
      top: 8,
      bottom: 14
    })
    // 按钮区不参与压缩
    .flexShrink(0)
    // 实测高度回写：中部滚动区的上限要靠它算出来（见 bodyMaxHeightVp）
    .onAreaChange((_old: Area, now: Area) => {
      const h: number = Number(now.height)
      if (Math.abs(h - this.footerHeightVp) > 1) {
        this.footerHeightVp = h
      }
    })
  }

  build() {
    if (this.visible) {
      Column() {
        this.PanelHeader()
        // 方案区/按钮区始终渲染：收起档靠 maxHeight + clip 把它们裁到可视区外。
        // 不用 if 条件渲染——那样切换档位时内容会瞬间消失/出现，抽屉动画直接断掉。
        this.PanelBody()
        this.PanelFooter()
      }
      .width('100%')
      // 【高度 = 内容自适应，上限钉死在当前档比例】
      // 钉死 height 会让 Scroll(layoutWeight=1) 吃掉头/底之外的全部剩余空间——
      // 内容少时按钮上方留白，内容多时头部被顶出屏。改用 maxHeight：
      // 内容少时面板贴合内容（无留白），内容多时在滚动区内滚动，头/底永远钉在原位。
      .constraintSize({ maxHeight: this.panelMaxHeightVp })
      .backgroundColor(COLOR_PANEL_BACKGROUND)
      .borderRadius({ topLeft: SIZE_CARD_RADIUS + 6, topRight: SIZE_CARD_RADIUS + 6 })
      .clip(true)
      // 【绝对不要在这里写 HitTestMode.Block】
      // Block 的语义是"自己响应、子节点不响应"——面板本体接住事件后不再往下传，
      // 里面的"展开/收起/✕/开始规划"按钮全部变成死按钮（实测整块面板点不到）。
      // 保持默认（Default）：自己与子节点都正常参与命中测试。
    }
  }
}
