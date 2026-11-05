/**
 * 京行地图 - 搜索框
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
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SEARCH_ICON,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_INPUT_RADIUS,
  SIZE_SEARCH_HEIGHT,
  SPACE_PAGE_PADDING,
  TEXT_CAPTION_SMALL,
  TEXT_ICON_SEARCH,
  TEXT_ICON_SEARCH_SMALL,
  TEXT_INPUT
} from '../utils/AppTheme'
import { SearchHistoryItem } from '../services/SearchHistoryService'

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

  /** 展开后自动抢焦点，避免"点了图标还得再点一次输入框" */
  private inputKey: string = 'jingxing_search_input'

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
  }

  /**
   * 面板可见条件：有内容 + 输入框里确实打了字。
   *
   * 为什么还要判 text：历史候选由父页面按输入过滤，理论上空输入时 historyItems
   * 就是空的。但候选是异步刷新的（@Prop 回来晚一拍），清空输入框的那一瞬间
   * 可能还挂着上一次的结果，会把面板闪出来一下。这里以输入框当前文字为准。
   */
  private panelVisible(): boolean {
    return this.showHistory && this.text.trim().length > 0 && this.historyItems.length > 0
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

  onTextChanged(): void {
    this.onTextChange(this.text)
  }

  /** 历史列表刷新时保持面板展开：用户边打字边看到候选变少，是预期行为 */
  onHistoryChanged(): void {
    // 空输入不展开：候选为空时展开一个空面板没有意义（父页面此时也不给候选）
    if (this.historyItems.length > 0 && this.text.trim().length > 0 && !this.showHistory) {
      this.onHistoryVisibleChange(true)
    }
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
            .fontColor(COLOR_TEXT_MUTED)
        }
        .height(32)
        .padding({ left: 10, right: 12 })
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_BUTTON_RADIUS)
        // 整条胶囊垂直居中：图标是固定方框的几何图形，文字由字形撑开，
        // 两者在 Row 里按中心对齐即可，不用再去追字号基线。
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.onExpandedChange(true)
          this.focusInput()
        })
      } else {
        Row() {
          // 放大镜：字形本身不参与垂直居中（见 SearchGlyph 注释），
          // 点击沿用"提交搜索"，与输入框右侧的放大镜行为一致。
          // @Builder 调用返回 void，不能链式接 .onClick，必须外包一层容器接事件。
          Row() {
            this.SearchGlyph(TEXT_ICON_SEARCH)
          }
          .alignItems(VerticalAlign.Center)
          .margin({ right: 6 })
          .onClick(() => {
            this.submit()
          })

          TextInput({
            placeholder: this.placeholder,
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
              // 聚焦不弹历史：点搜索框的目的是打字，先弹一屏历史会挤掉地图和
              // 键盘之间的可视区域。历史等用户真正开始输入后再作为补全出现。
              if (this.text.trim().length > 0 && this.historyItems.length > 0) {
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
            .fontSize(13)
            .fontColor(COLOR_TEXT_MUTED)
            .width(22)
            .height(22)
            .textAlign(TextAlign.Center)
            .margin({ left: 6 })
            .borderRadius(11)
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
            .onClick(() => {
              this.collapse()
            })
        }
      }
      .width('100%')
      .height(SIZE_SEARCH_HEIGHT)
      .padding({ left: 14, right: 14 })
      .backgroundColor(COLOR_CARD_BACKGROUND)
      .borderRadius(SIZE_INPUT_RADIUS)
      // 整行垂直居中：放大镜方框与输入框同高，容器居中即可对齐
      .alignItems(VerticalAlign.Center)
      // 点在框内空白处（图标外的内边距、行尾空白）也算"点搜索框"：
      // 抢回焦点而不是让这次点击落空。输入框自己有 onClick 时会被它先吃掉，
      // 这里只兜住"点到了框但没点到输入框"的情况。
      .onClick(() => {
        this.focusKeepExpanded()
      })
      // 【双击不再这里拦】地图 SDK 自带双击放大且无关闭开关，而 TextInput
      // 内部消费触摸序列，挂在它或它父容器上的 TapGesture(count:2) 都拿不到
      // 完整的第二次点击（实测双击后地图照样放大）。改由父页面在搜索展开时
      // 叠一层全屏透明屏蔽层把触摸挡在地图之外，见 MapPage.SearchTouchMask。
      }

      // 历史下拉面板：紧贴搜索框下方
      if (this.panelVisible()) {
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
              // "⌕" 作为历史条目前缀，和上方输入框视觉统一（同一个 Builder 保证对齐一致）
              this.SearchGlyph(13)

              Text(item.text)
                .fontSize(TEXT_INPUT)
                .fontColor(COLOR_TEXT_PRIMARY)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
                .margin({ left: 8 })

              Text('✕')
                .fontSize(12)
                .fontColor(COLOR_TEXT_MUTED)
                .width(24)
                .height(24)
                .textAlign(TextAlign.Center)
                .borderRadius(12)
                .onClick(() => {
                  this.onRemoveHistory(item.key)
                })
            }
            .width('100%')
            .height(38)
            .padding({ left: 14, right: 8 })
            .alignItems(VerticalAlign.Center)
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
        .width('100%')
        .margin({ top: 6 })
        .backgroundColor(COLOR_CARD_BACKGROUND)
        .borderRadius(SIZE_INPUT_RADIUS)
        .alignItems(HorizontalAlign.Start)
        // 面板本身滚动不了（Column），条目数已限制在 8 条内，高度可控
      }
    }
    // 折叠态不写 width('100%')：胶囊按钮会被 Column 拉满整行、撑到顶栏左侧，
    // 变成"右边空一大片"的怪样子。只有展开态才需要占满整行。
    .width(this.iconOnly && !this.expanded ? undefined : '100%')
    .alignItems(this.iconOnly && !this.expanded ? HorizontalAlign.End : HorizontalAlign.Start)
  }
}

/** 供父页面在搜索框外部点击时收起面板时复用 */
export const SEARCH_BAR_MARGIN: number = SPACE_PAGE_PADDING

/** 历史条目的强调色（搜索词高亮预留） */
export const SEARCH_HISTORY_ACCENT: string = COLOR_ACCENT
