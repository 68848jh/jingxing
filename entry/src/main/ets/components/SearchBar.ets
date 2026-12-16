/**
 * 京行 - 搜索框
 *
 * 交互约定：
 *   - 输入过程中通过 onTextChange 实时回传（父页面持有受控值）
 *   - 点击键盘搜索键 / 右侧放大镜触发 onSubmit 提交搜索
 *   - 有内容时显示清空按钮
 *
 * 【搜索历史】只在"已经输入了内容"时，在搜索框下方浮出补全面板：
 *   - 输入为空 → 不弹面板：点搜索框是为了打字，先糊一屏历史只会挡住地图
 *   - 已有输入 → 展示匹配的历史词（前缀命中优先，其次包含命中）
 *   - 点条目直接发起搜索（与手动输入一致），并把自己的文字填回输入框
 *   - 每条右侧有 ✕ 可单独删除，面板底部有"清空"
 *
 * 面板用 Stack 叠在页面内容之上，不占布局高度——地图区高度不变，
 * 免得出现"弹历史时地图被挤小"的跳动。
 */

import {
  COLOR_ACCENT,
  COLOR_DIVIDER,
  COLOR_GLASS_BORDER,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SEARCH_ICON,
  COLOR_TEXT_SECONDARY,
  GLASS_FLOAT_SHADOW,
  SIZE_GLASS_BORDER_WIDTH,
  SIZE_INPUT_RADIUS,
  SIZE_SEARCH_HEIGHT,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_CAPTION_SMALL,
  TEXT_ICON_SEARCH,
  TEXT_ICON_SEARCH_SMALL,
  TEXT_INPUT
} from '../utils/AppTheme'
import { SearchHistoryItem } from '../services/SearchHistoryService'
import { BusinessError, pasteboard } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

/** 下拉面板最多显示几条：再多就要滚动，反而不好点 */
const HISTORY_VISIBLE_MAX: number = 8

@Component
export struct SearchBar {
  @Prop placeholder: string = ''

  /** 受控值：由父页面保存搜索内容 */
  @Link @Watch('onTextChanged') text: string

  /** 输入变化时通知父页面 */
  onTextChange: (value: string) => void = () => {}

  /** 提交搜索（键盘搜索键或放大镜） */
  onSubmit: (keyword: string) => void = () => {}

  /** 候选历史（父页面按当前输入过滤后传入）。为空数组时整块历史能力不生效。 */
  @Prop @Watch('onHistoryChanged') historyItems: SearchHistoryItem[] = []

  /** 是否展示下拉面板：由父页面控制（点空白处要能收起） */
  @Prop showHistory: boolean = false

  /** 请求展开/收起面板：父页面持有开关状态，组件不自己改 @Prop */
  onHistoryVisibleChange: (visible: boolean) => void = () => {}

  /** 点选一条历史 */
  onPickHistory: (item: SearchHistoryItem) => void = () => {}

  /** 删除单条历史 */
  onRemoveHistory: (key: string) => void = () => {}

  /** 清空全部历史 */
  onClearHistory: () => void = () => {}

  /** 输入为空时提交（点清空按钮） */
  onClearText: () => void = () => {}

  /**
   * 折叠态：整条搜索框收成一个圆形放大镜按钮，点开才展开成输入框。
   *
   * 为什么不直接默认展开：地图全屏后搜索框是压在底图上的浮层，
   * 一条 44vp 高的输入框横跨整屏会切掉地图上沿一大片视野。
   * 折叠态只占一个图标的宽度，需要搜索时再展开，键盘弹出会一同出现，
   * 中间不产生额外的焦点切换。
   */
  @Prop iconOnly: boolean = false

  /** 展开态开关：折叠态下由父页面持有，组件不自己改 @Prop */
  @Prop expanded: boolean = false

  onExpandedChange: (expanded: boolean) => void = () => {}

  /**
   * 历史面板是否作为浮层挂载（不参与布局）。
   *
   * 【为什么需要这个开关】本组件在父页面是要参与 fit 布局的：父页面里搜索区是
   * Row 的一个 layoutWeight(1) 子项，而 layoutWeight 的分配基准是交叉轴尺寸——
   * 也就是高度。面板若作为根 Column 的普通子节点，会把根 Column 撑高，搜索区
   * 分到的宽度就按比例缩水；面板再 width('100%') 铺开时只能拿到缩水后的宽度，
   * 左右各露一截父级背景，看起来像面板镶了黑边。
   * 挂成 overlay 后不参与布局，面板宽度锚定在搜索区已有的宽度上，
   * 与输入框严丝合缝，也不再顶动下方的地图。
   */
  @Prop panelAsOverlay: boolean = false

  /** 展开后自动抢焦点，避免"点了图标还得再点一次输入框" */
  private inputKey: string = 'jingxing_search_input'

  /** 长按回执文案：临时顶掉 placeholder，2.6 秒后还原（见 hint） */
  @State private hintPlaceholder: string = ''
  private hintTimer: number = -1

  private focusInput(): void {
    // 焦点必须在输入框挂载完成后再要，否则 requestFocus 落在不存在的节点上被丢弃
    setTimeout(() => {
      focusControl.requestFocus(this.inputKey)
    }, 60)
  }

  private collapse(): void {
    // 收起时先清空内容：折叠态看不到输入框，留着内容会让下次展开变得莫名其妙
    this.text = ''
    this.onHistoryVisibleChange(false)
    this.onExpandedChange(false)
  }

  /**
   * 展开态下点搜索框空白区（边框、内边距、图标与输入框之间的缝）。
   * TextInput 自身的点按会自己聚焦；点在它外面时不该让这次点击落空，
   * 这里显式抢回焦点，让整条框都算"点了输入区"。
   */
  private focusKeepExpanded(): void {
    focusControl.requestFocus(this.inputKey)
    // 点空白区也要把面板带出来：焦点已经在框里时 requestFocus 不会触发 onFocus，
    // 面板就永远不弹了（用户点了一下白框却什么也没发生）
    this.openHistoryIfAny()
  }

  /**
   * 有历史就把面板打开。
   * 【为什么要单独抽出来】刚展开搜索框时输入框是空的、历史数据也没变化，
   * 既不会触发 onFocus 之外的任何回调，也不会触发 historyItems 的 @Watch，
   * 所以必须在这两处入口各显式调一次，否则"点开搜索框看不到历史"。
   */
  private openHistoryIfAny(): void {
    if (this.historyItems.length > 0 && !this.showHistory) {
      this.onHistoryVisibleChange(true)
    }
  }

  /**
   * 面板可见条件：父页面说显示 + 确实有历史可列。
   *
   * 【不再要求输入框里有字】历史面板的用途是"重复上次那个搜索"，
   * 刚展开搜索框时输入框本来就是空的，按旧条件判空等于让人凭记忆重打。
   * 输入有内容时只是把列表筛成匹配项，面板照常显示。
   */
  private panelVisible(): boolean {
    return this.showHistory && this.historyItems.length > 0
  }

  /** 实际渲染的条目（超出上限截断） */
  private visibleItems(): SearchHistoryItem[] {
    return this.historyItems.length > HISTORY_VISIBLE_MAX
      ? this.historyItems.slice(0, HISTORY_VISIBLE_MAX)
      : this.historyItems
  }

  private submit(): void {
    this.onSubmit(this.text.trim())
  }

  /**
   * 长按回执：把提示写进**输入框的占位文案**，2.6 秒后还原。
   *
   * 【为什么不用 Toast】长按输入框必然先把它聚焦、键盘必然弹出，
   * 页面底部的 Toast（ToastTip 挂在地图底部）正好被键盘整个盖住——
   * 实测回执调了、屏幕上什么都没有，等于还是"按了没反应"。
   * 占位文案就写在输入框里，键盘再高也盖不住，而且就在用户手指旁边。
   */
  private hint(message: string): void {
    this.hintPlaceholder = message
    if (this.hintTimer !== -1) {
      clearTimeout(this.hintTimer)
    }
    this.hintTimer = setTimeout((): void => {
      this.hintPlaceholder = ''
      this.hintTimer = -1
    }, 2600)
  }

  /**
   * 长按空输入框 = 粘贴剪贴板里的文字。
   *
   * 【为什么必须有这个响应】应用市场 UX 自检（2026-12-04）报了
   * "长按存在长按属性的控件超过 800ms，长按手势无对应事件响应"。
   * TextInput 默认带长按属性，但**输入框为空时系统没有可选内容，
   * 连选择菜单都不弹**——长按看起来就是按了个空。
   * 其他平台的长按空输入框会弹"粘贴"气泡，这里补上同样的语义：
   * 有文字就填进来（搜索框最需要的就是粘贴地址），没有就在输入框里
   * 给一句回执（见 hint）。
   *
   * 输入框有内容时不走这里：系统自带的选择/复制菜单已经接管，不能再叠一层。
   */
  private pasteIntoEmptyInput(): void {
    hilog.info(0x0100, 'SearchBar', 'longpress fired, textLen=%{public}s', String(this.text.length))
    try {
      const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard()
      board.getData().then((data: pasteboard.PasteData): void => {
        let text: string = ''
        try {
          text = data.getPrimaryText()
        } catch (err) {
          text = ''
        }
        const trimmed: string = text.trim()
        if (trimmed.length > 0) {
          // 赋值会触发 @Watch → onTextChange，父页面的受控值同步更新
          this.text = trimmed
          this.openHistoryIfAny()
        } else {
          this.hint('剪贴板里没有文字')
        }
      }).catch((err: BusinessError): void => {
        this.hint('剪贴板暂不可用')
      })
    } catch (err) {
      this.hint('请直接输入地点名称')
    }
  }

  onTextChanged(): void {
    this.onTextChange(this.text)
  }

  /**
   * 历史列表刷新时**不再**自动弹面板。
   *
   * 【为什么去掉自动弹】原来这里会在 historyItems 变化时无条件
   * onHistoryVisibleChange(true)，本意是"刚展开搜索框也能看到历史"。
   * 但那个场景已经被三个主动入口覆盖：
   *   - 点胶囊展开 → onClick 里显式 openHistoryIfAny()
   *   - 点输入框   → TextInput.onFocus 里显式展开
   *   - 点白框     → focusKeepExpanded() 里显式 openHistoryIfAny()
   * 而"数据变化"这个副作用会在完全无关的场景误触发：确认路线起终点时
   * 会把地名写进搜索历史（MapEndpointActions.confirmEndpoint）→ 刷新数组
   * → 这里自动弹面板 → 顶部搜索历史凭空出现，且弹出后没人关，
   * 下次点起终点输入框就变成"面板内建议 + 顶部搜索历史"两个列表叠在一起。
   *
   * 保留空实现（而不是删掉 @Watch）是为了让"历史数据变了"这件事仍然
   * 有一个明确的落点，将来若要加"高亮新条目"之类的逻辑有地方放。
   */
  onHistoryChanged(): void {
  }

  private pick(item: SearchHistoryItem): void {
    // 先把文字写回输入框，再通知父页面执行搜索：
    // 顺序不能反，否则父页面拿到的 searchText 还是旧值，提交的却是 item.text
    this.text = item.text
    this.onHistoryVisibleChange(false)
    this.onPickHistory(item)
  }

  /**
   * 放大镜图标。
   *
   * 【为什么不用 "⌕" 字形】它是文字字形，不是图标：字形中心比同一行的
   * 中文文字中心低 5~6px，容器居中、padding-bottom、offset 都试过，
   * 每次都是"看着调好、换个字号又歪"，因为偏的是字形内部的绘制位置，
   * 不在布局盒子上。这里改成两个几何图形叠出来：一个圆环 + 一根斜柄，
   * 纯几何图形没有基线概念，跟任何高度的文字并排都能真居中。
   */
  @Builder
  SearchGlyph(size: number) {
    Stack() {
      // 镜头圆环：略向左上偏，给右下角的柄让出位置
      Circle()
        .width(size * 0.62)
        .height(size * 0.62)
        .fill(Color.Transparent)
        .stroke(COLOR_TEXT_SEARCH_ICON)
        .strokeWidth(size * 0.1)
        .offset({ x: -size * 0.1, y: -size * 0.05 })

      // 镜柄：45° 斜线，从圆环右下缘伸出。
      // 粗细与圆环同宽，太细会让放大镜看着像"圆圈带个小尾巴"。
      Line()
        .width(size * 0.34)
        .height(size * 0.34)
        .startPoint([0, size * 0.34])
        .endPoint([size * 0.34, 0])
        .stroke(COLOR_TEXT_SEARCH_ICON)
        .strokeWidth(size * 0.1)
        .offset({ x: size * 0.18, y: size * 0.21 })
    }
    .width(size)
    .height(size)
  }

  build() {
    Column() {
      // 搜索框本体（折叠胶囊 / 展开输入框）。
      // 历史面板可能挂成它的 overlay，所以这里单独抽出来，两路共用同一份节点。
      this.SearchFieldRow()

      // 【留在流里的兜底挂载】父页面没接管 overlay 时，面板照旧紧贴框下方。
      // 接管时面板改由 overlay 渲染，这里不重复渲染第二份。
      if (this.panelVisible() && !this.panelAsOverlay) {
        this.HistoryPanel()
      }
    }
    // 折叠态不写 width('100%')：胶囊按钮会被 Column 拉满整行、撑到顶栏左侧，
    // 变成"右边空一大片"的怪样子。只有展开态才需要占满整行。
    .width(this.iconOnly && !this.expanded ? undefined : '100%')
    .alignItems(this.iconOnly && !this.expanded ? HorizontalAlign.End : HorizontalAlign.Start)
    // 【面板走 overlay】overlay 不是布局子节点，不会撑高本组件，
    // 父页面按 layoutWeight 分宽度时就不会被面板的高度带着缩水。
    // 位置由 offset 顶到搜索框下方（SIZE_SEARCH_HEIGHT + 6）。
    // 父页面不接管时退回"普通子节点 + margin-top"的老路子。
    .overlay(this.OverlayPanel(), {
      // 【方向必须写 TopStart】默认是 Center，面板会以本组件中心点上下居中，
      // 压住搜索框本身。
      align: Alignment.TopStart,
      offset: { x: 0, y: SIZE_SEARCH_HEIGHT + 6 }
    })
  }

  /**
   * overlay 挂载用的面板包装。
   * 【必须包一层再约束尺寸】overlay 的子组件按"最大约束（整屏）"测量，
   * 面板里的 Column 会把剩余空间全分给收尾的 Blank()，高度从 276px 一路
   * 撑到底变成 2377px。直接给 HistoryPanel 写 .height('auto') 也没用，
   * 因为那条约束落在 Builder 内的节点上、不改变测量约束本身；
   * 换成"外层用 auto 包住、内层再按内容排"，高度才真正只由条目数决定。
   */
  @Builder
  OverlayPanel() {
    if (this.panelVisible() && this.panelAsOverlay) {
      Column() {
        this.HistoryPanel()
      }
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '100%' })
    }
  }

  @Builder
  SearchFieldRow() {
    Column() {
      // 折叠态：图标 + "搜索"文字胶囊，点它原地展开成完整输入框。
      //
      // 【不再用 40vp 独立圆钮】圆钮样式在一块 8vp 高的深色渐变顶沿上，
      // 上不着边、下不接物，和下面四个通栏等宽 chip 的横向节奏也对不上，
      // 看着就是"一颗孤零零的按钮顶在那儿"。改成和 chips 同高同圆角的胶囊，
      // 图标改用几何图形绘制（见 SearchGlyph），与文字天然居中对齐。
      if (this.iconOnly && !this.expanded) {
        Row({ space: 4 }) {
          this.SearchGlyph(TEXT_ICON_SEARCH_SMALL)

          Text('搜索')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_PRIMARY)
        }
        .height(SIZE_ICON_TOUCH)
        .padding({ left: 12, right: 14 })
        .backgroundColor(Color.Transparent)
        .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
        .borderRadius(SIZE_ICON_TOUCH / 2)
        .border({ width: SIZE_GLASS_BORDER_WIDTH, color: COLOR_GLASS_BORDER })
        .shadow(GLASS_FLOAT_SHADOW)
        .clip(true)
        // 整条胶囊垂直居中：图标是固定方框的几何图形，文字由字形撑开，
        // 两者在 Row 里按中心对齐即可，不用再去追字号基线。
        .alignItems(VerticalAlign.Center)
        // 按压态：展开动作要跑一次父页面重建，抬手到展开完成之间必须有可见变化
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.onExpandedChange(true)
          this.focusInput()
          // 【展开即给历史】不能只靠 onFocus：焦点没变时它不触发，
          // 用户点了胶囊却看不到已经存下来的历史。
          this.openHistoryIfAny()
        })
      } else {
        Row() {
          // 放大镜：字形本身不参与垂直居中（见 SearchGlyph 注释），
          // 点击沿用"提交搜索"，与输入框右侧的放大镜行为一致。
          // @Builder 调用返回 void，不能链式接 .onClick，必须外包一层容器接事件。
          Row() {
            this.SearchGlyph(TEXT_ICON_SEARCH)
          }
          .width(SIZE_ICON_TOUCH)
          .height(SIZE_ICON_TOUCH)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .margin({ right: 2 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .onClick(() => {
            this.submit()
          })

          TextInput({
            placeholder: this.hintPlaceholder.length > 0 ? this.hintPlaceholder : this.placeholder,
            text: this.text
          })
            .key(this.inputKey)
            .placeholderColor(COLOR_TEXT_MUTED)
            .fontColor(COLOR_TEXT_PRIMARY)
            .fontSize(TEXT_INPUT)
            .backgroundColor(Color.Transparent)
            .padding(0)
            .layoutWeight(1)
            .height(SIZE_SEARCH_HEIGHT)
            .margin({ left: 6 })
            .enterKeyType(EnterKeyType.Search)
            .onFocus(() => {
              // 聚焦即给历史：点搜索框最想做的事往往是"重搜上次那个词"。
              // 有历史就展开，没有就让父页面给个空数组，面板自己不渲染（不留空板）。
              if (this.historyItems.length > 0) {
                this.onHistoryVisibleChange(true)
              }
            })
            .onChange((value: string) => {
              this.text = value
            })
            .onSubmit(() => {
              this.onHistoryVisibleChange(false)
              this.submit()
            })
          // 【不再失焦自动收起】
          // 原逻辑：iconOnly 且输入为空时失焦 → 收起。实际表现是
          // 刚从图标展开、还没点输入框就退回图标态，用户根本没机会输入。
          // 原因：展开瞬间焦点仍在原位置甚至无处聚焦，键盘/布局重算引发的
          // 一次 blur 就把整条搜索框撤掉了。收起改由「取消」显式触发，
          // 语义更明确，也不会和"点搜索框想输入"这个动作打架。

          // 清空按钮：仅在有内容时出现
          if (this.text.length > 0) {
            Text('✕')
              .fontSize(SIZE_ICON)
              .fontColor(COLOR_TEXT_MUTED)
              .width(SIZE_ICON_TOUCH)
              .height(SIZE_ICON_TOUCH)
              .textAlign(TextAlign.Center)
              .borderRadius(SIZE_ICON_TOUCH / 2)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.text = ''
                this.onHistoryVisibleChange(false)
                this.onClearText()
              })
          }

          // 收起入口：仅折叠模式下出现。清空按钮清的是文字，
          // 这里清的是整个「展开态」，两者语义不同，不能合并成一个 ✕。
          if (this.iconOnly) {
            Text('取消')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_SECONDARY)
              .padding({ left: 8, right: 2, top: 4, bottom: 4 })
              .margin({ left: 2 })
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.collapse()
              })
          }
        }
        .width('100%')
        .height(SIZE_SEARCH_HEIGHT)
        .padding({ left: 14, right: 14 })
        .backgroundColor(Color.Transparent)
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .borderRadius(SIZE_SEARCH_HEIGHT / 2)
        .border({ width: SIZE_GLASS_BORDER_WIDTH, color: COLOR_GLASS_BORDER })
        .shadow(GLASS_FLOAT_SHADOW)
        .clip(true)
        // 整行垂直居中：放大镜方框与输入框同高，容器居中即可对齐
        .alignItems(VerticalAlign.Center)
        // 点在框内空白处（图标外的内边距、行尾空白）也算"点搜索框"：
        // 抢回焦点而不是让这次点击落空。输入框自己有 onClick 时会被它先吃掉，
        // 这里只兜住"点到了框但没点到输入框"的情况。
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.focusKeepExpanded()
        })
        // 【长按响应】TextInput 自带长按属性（复制/粘贴），但**输入框为空时系统没有
        // 可选内容，连选择菜单都不弹**——应用市场 UX 自检（2026-12-04）因此报
        // "长按存在长按属性的控件超过 800ms，长按手势无对应事件响应"。
        // 这里在整条框上用 parallelGesture 而不是给 TextInput 加 onLongPress：
        //   · TextInput 没有 onLongPress 这个属性（编译期就报错）；
        //   · 并行手势不与输入框内部的选择手势互斥，有文字时系统菜单照常弹出，
        //     我们只在"空框"这一种情况下补上"粘贴"语义（见 pasteIntoEmptyInput）。
        .parallelGesture(LongPressGesture({ duration: 500 }).onAction(() => {
          if (this.text.length === 0) {
            this.pasteIntoEmptyInput()
          }
        }))
        // 【双击不用在这里拦】地图 SDK 自带双击放大且无关闭开关，早先靠父页面叠一层
        // 全屏透明屏蔽层把触摸挡在地图之外，但遮罩同时吃掉了那一片的地图拖动。
        // 现在地图已从顶部栏下方开始铺（两者不再重叠），双击输入框的第二下
        // 落到的是页面背景而不是地图，遮罩连同这段逻辑一起删掉了。
      }
    }
    // 折叠态不写 width('100%')：胶囊按钮会被 Column 拉满整行、撑到顶栏左侧，
    // 变成"右边空一大片"的怪样子。只有展开态才需要占满整行。
    .width(this.iconOnly && !this.expanded ? undefined : '100%')
    .alignItems(this.iconOnly && !this.expanded ? HorizontalAlign.End : HorizontalAlign.Start)
  }

  /** 历史下拉面板本体：普通流式挂载与 overlay 挂载共用这一份 */
  @Builder
  HistoryPanel() {
    Column() {
      Row() {
        Text('搜索历史')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)

        Blank()

        Text('清空')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_SECONDARY)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .onClick(() => {
            this.onHistoryVisibleChange(false)
            this.onClearHistory()
          })
      }
      .width('100%')
      .padding({ left: 14, right: 10, top: 10, bottom: 6 })

      Divider()
        .strokeWidth(0.5)
        .color(COLOR_DIVIDER)

      ForEach(this.visibleItems(), (item: SearchHistoryItem) => {
        Row() {
          // 历史条目前缀与上方输入框保持同样的功能图标尺寸。
          this.SearchGlyph(SIZE_ICON)

          Text(item.text)
            .fontSize(TEXT_INPUT)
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
            .borderRadius(SIZE_ICON_TOUCH / 2)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              this.onRemoveHistory(item.key)
            })
        }
        .width('100%')
        .height(48)
        .padding({ left: 14, right: 8 })
        .alignItems(VerticalAlign.Center)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
        .onClick(() => {
          this.pick(item)
        })
      }, (item: SearchHistoryItem) => item.key)

      // 超出上限时提示还有几条，避免用户以为历史丢了
      if (this.historyItems.length > HISTORY_VISIBLE_MAX) {
        Text('还有 ' + (this.historyItems.length - HISTORY_VISIBLE_MAX) + ' 条历史，继续输入可筛选')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .width('100%')
          .padding({ left: 14, top: 6, bottom: 10 })
      } else {
        Blank().height(6)
      }
    }
    // 【宽度只在流里写 100%】overlay 里的子组件按"最大约束"测量，
    // width('100%') 会铺满整屏而不是对齐输入框，所以 overlay 挂载时交给内容撑开。
    .width(this.panelAsOverlay ? undefined : '100%')
    .backgroundColor(Color.Transparent)
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
    .borderRadius(SIZE_INPUT_RADIUS)
    .border({ width: SIZE_GLASS_BORDER_WIDTH, color: COLOR_GLASS_BORDER })
    .shadow(GLASS_FLOAT_SHADOW)
    .clip(true)
    .alignItems(HorizontalAlign.Start)
    // 【高度必须按内容收缩】overlay 的测量约束是整屏高，面板里的 Blank/Row
    // 默认会一起被拉伸，实测面板从 276px 一路撑到底变成 2377px，
    // 看起来像一块盖住半张地图的白板。fit 后高度只由条目数决定。
    .height(this.panelAsOverlay ? 'auto' : undefined)
    // 面板本身滚动不了（Column），条目数已限制在 8 条内，高度可控
  }
}

/** 供父页面在搜索框外部点击时收起面板时复用 */
export const SEARCH_BAR_MARGIN: number = SPACE_PAGE_PADDING

/** 历史条目的强调色（搜索词高亮预留） */
export const SEARCH_HISTORY_ACCENT: Resource = COLOR_ACCENT
