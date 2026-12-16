/**
 * 京行 - 全局主题配置
 *
 * 统一管理应用颜色、字号、尺寸与圆角。
 * 页面和组件通过 import 引用，禁止在页面中写死色值或字号。
 *
 * 深浅色双模式：
 *   - 界面色为 $r 资源引用，取自 base(浅色)/dark(深色) 的 color.json，
 *     随系统深浅色自动切换，属性用法（fontColor/backgroundColor 等）零改动兼容；
 *   - 不随模式切换的固定色（摄像头分类色、遮罩、Canvas 像素渲染色）保留 string，
 *     供 Canvas fillStyle / 像素合成等只接受 string 的场景使用。
 *
 * 命名规范：
 *   COLOR_*  颜色
 *   CANVAS_* Canvas 像素渲染专用颜色（string，不随深浅色切换）
 *   TEXT_*   字号（统一为 number，单位 fp）
 *   SPACE_*  间距
 *   SIZE_*   控件尺寸 / 圆角
 */

import {
  BlurStrategy,
  hdsMaterial,
  ScrollEffectType,
  TitleBarStyleOptions
} from '@kit.UIDesignKit'

// ==============================
// 颜色 - 背景层（随系统深浅色切换）
// ==============================

/** 页面底色 */
export const COLOR_PAGE_BACKGROUND: Resource = $r('app.color.page_background')

/** 卡片、输入框、设置组背景 */
export const COLOR_CARD_BACKGROUND: Resource = $r('app.color.card_background')

/** 地图容器背景（比卡片略偏青） */
export const COLOR_MAP_BACKGROUND: Resource = $r('app.color.map_background')

/** 品牌栏胶囊按钮背景 */
export const COLOR_BUTTON_BACKGROUND: Resource = $r('app.color.button_background')

/** 底部导航背景 */
export const COLOR_NAV_BACKGROUND: Resource = $r('app.color.nav_background')

/** 头像占位背景 */
export const COLOR_USER_AVATAR: Resource = $r('app.color.user_avatar')

/** 弹出面板背景 */
export const COLOR_PANEL_BACKGROUND: Resource = $r('app.color.panel_background')

/** 轻提示（Toast）背景 */
export const COLOR_TOAST_BACKGROUND: Resource = $r('app.color.toast_background')

/** 浮层顶栏底（半透明导航色） */
export const COLOR_SCRIM_NAV: Resource = $r('app.color.scrim_nav')

/** 分割线 */
export const COLOR_DIVIDER: Resource = $r('app.color.divider')

// ==============================
// 颜色 - 文字（随系统深浅色切换）
// ==============================

/** 标题、主文字 */
export const COLOR_TEXT_PRIMARY: Resource = $r('app.color.text_primary')

/** 页面副标题 */
export const COLOR_TEXT_SECONDARY: Resource = $r('app.color.text_secondary')

/** 说明文字、设置项描述 */
export const COLOR_TEXT_MUTED: Resource = $r('app.color.text_muted')

/** 空状态主文字 */
export const COLOR_TEXT_LIGHT: Resource = $r('app.color.text_light')

/** 品牌栏胶囊按钮文字 */
export const COLOR_TEXT_BRAND_BUTTON: Resource = $r('app.color.text_brand_button')

/** 搜索框内放大镜图标 */
export const COLOR_TEXT_SEARCH_ICON: Resource = $r('app.color.text_search_icon')

/** 地图占位区副标题 */
export const COLOR_TEXT_MAP_SUBTITLE: Resource = $r('app.color.text_map_subtitle')

/** 地图占位区角标 */
export const COLOR_TEXT_MAP_LABEL: Resource = $r('app.color.text_map_label')

/** 不可用的图标 / 操作文字（即将超出范围、未定位） */
export const COLOR_TEXT_DISABLED: Resource = $r('app.color.text_disabled')

/** 底部导航未选中文字与图标 */
export const COLOR_TEXT_NAV_INACTIVE: Resource = $r('app.color.text_nav_inactive')

/** 空状态的大号占位图标 */
export const COLOR_ICON_MUTED: Resource = $r('app.color.icon_muted')

/** 图例文字 */
export const COLOR_BORDER_TEXT: Resource = $r('app.color.border_text')

/**
 * 按压态蒙层：可点击行/卡片按下时叠一层极淡的黑色。
 * 用半透明黑而不是换一种实色，是为了在浅色卡片和深色卡片上都能用。
 */
export const COLOR_PRESSED: Resource = $r('app.color.press_overlay')

/**
 * 彩色实底上的文字（强调色按钮、红/绿标签里的白字）。
 * 与 COLOR_TEXT_BRAND_BUTTON 不是一回事：后者是品牌栏胶囊文字的深灰蓝，
 * 混用会把彩色底上的白字变成深色，直接不可读。
 */
export const COLOR_TEXT_ON_COLOR: Resource = $r('app.color.text_on_color')

// ==============================
// 颜色 - 强调与状态（随系统深浅色切换）
// ==============================

/** 主题强调色（导航选中、可点击文字） */
export const COLOR_ACCENT: Resource = $r('app.color.accent')

/** 强调色浅色（定位等次级操作） */
export const COLOR_ACCENT_LIGHT: Resource = $r('app.color.accent_light')

/** 已核实 */
export const COLOR_STATUS_SUCCESS: Resource = $r('app.color.status_success')

/** 待核实 */
export const COLOR_STATUS_WARNING: Resource = $r('app.color.status_warning')

/** 危险操作 / 错误提示 */
export const COLOR_STATUS_ERROR: Resource = $r('app.color.status_error')

/** 选中态填充（筛选标签、分段控件选中） */
export const COLOR_ACCENT_FILL: Resource = $r('app.color.accent_fill')

// ==============================
// 颜色 - 固定色（不随深浅色切换）
// ==============================

/** 遮罩层 */
export const COLOR_MASK: string = '#99000000'

/** 轻遮罩：卡片暗化层、"查看大图"角标、悬浮圆钮底、点位名底 */
export const COLOR_SCRIM_LIGHT: string = '#66000000'

/**
 * 地图上无底板文字的描边光环。
 *
 * 浅色模式给深色字描一圈白（压深色卫星图时边缘不丢），
 * 深色模式给白字描一圈暗（压浅灰路面时边缘不丢）——
 * 描边色必须和正文色相反，所以它是 $r 资源、跟着深浅模式走，
 * 不能用一个固定色糊弄两种模式。
 */
export const COLOR_TEXT_HALO: Resource = $r('app.color.text_halo')

// ==============================
// 颜色 - 摄像头点位分类（A/B/C/D 图标主色，与可信度标识互相独立）
// 地图标记与界面共用，两种模式下保持一致
// ==============================

/** A类：六环内进京证执法点（红，可能同时拍摄高峰期限行） */
export const COLOR_CAMERA_INNER_PERMIT: string = '#E5534B'

/** B类：高峰期限行执法点（橙，不涉及六环内进京证） */
export const COLOR_CAMERA_PEAK_HOURS: string = '#E98A3C'

/** C类：停拍或个例点位（灰，保留查询能力） */
export const COLOR_CAMERA_STOPPED: string = '#8A97A5'

/** D类：六环外进京证区域点位（蓝，区域通行提示） */
export const COLOR_CAMERA_OUTER_PERMIT: string = '#5A9BF0'

// ==============================
// 颜色 - Canvas 像素渲染专用（fillStyle/像素合成只接受 string，不随深浅色切换）
// ==============================

/** 标记前景色（自定义点位、路线端点） */
export const CANVAS_ACCENT_LIGHT: string = '#8FC5FF'

/** 已核实标记 */
export const CANVAS_STATUS_SUCCESS: string = '#36C98F'

/** 待核实标记 */
export const CANVAS_STATUS_WARNING: string = '#E9B65C'

/**
 * 路线端点图钉。取色与路线面板的「起 / 终」徽标完全一致（status_success / status_error），
 * 面板说去哪、图上就有一个同色落点，不用二次解释。
 * 注意 CANVAS_STATUS_SUCCESS(#36C98F) 是点位圆点用的浅绿，比徽标绿浅一档，
 * 图钉不沿用它——白描边已经负责拉开层次，主体色该跟徽标对齐。
 */
export const CANVAS_ENDPOINT_START: string = '#128A5F'
export const CANVAS_ENDPOINT_DEST: string = '#D6362B'

// ==============================
// 字号（fp）
// ==============================

/** 页面大标题 / 头像文字 */
export const TEXT_PAGE_TITLE: number = 24

/** 地图品牌名 */
export const TEXT_BRAND_TITLE: number = 24

/** 卡片主标题（用户名） */
export const TEXT_CARD_TITLE: number = 17

/** 地图占位标题 / 空状态主文字 */
export const TEXT_SECTION_TITLE: number = 21
export const TEXT_EMPTY_TITLE: number = 16

/** 设置项标题 */
export const TEXT_BODY: number = 15

/** 输入框正文、品牌栏按钮 */
export const TEXT_INPUT: number = 14
export const TEXT_BUTTON: number = 13

/** 页面副标题、空状态描述、图例 */
export const TEXT_CAPTION: number = 13
export const TEXT_CAPTION_SMALL: number = 12

/** 导航文字、设置项描述、地图角标 */
export const TEXT_NAV: number = 11

/** 小号标签（筛选 chip） */
export const TEXT_CHIP: number = 13

/**
 * 塞进一行时的筛选 chip 字号。
 * 搜索胶囊 + 四个 chip（+ 管理员态再加"解析"）共处一行，每项宽度被压到 64vp 上下，
 * 四字标签用 13 号会换行或截断，降到 11 号刚好放得下。
 */
export const TEXT_CHIP_TIGHT: number = 11

/** 图例圆点：界面图标最小 12vp（上架检测必须项为 8vp，推荐 12vp） */
export const TEXT_DOT: number = 12

/** 功能图标不小于 24vp，图标按钮的独立点击区域不小于 40vp。 */
export const SIZE_ICON: number = 24
export const SIZE_ICON_TOUCH: number = 40

/** 图标字号 */
export const TEXT_ICON_SEARCH: number = SIZE_ICON
export const TEXT_ICON_SEARCH_SMALL: number = SIZE_ICON
export const TEXT_ICON_NAV: number = SIZE_ICON
export const TEXT_ICON_ARROW: number = SIZE_ICON
export const TEXT_ICON_EMPTY: number = 48
export const TEXT_ICON_EMPTY_LARGE: number = 52

// ==============================
// 间距
// ==============================

/** 页面左右留白 / 卡片内边距 */
export const SPACE_PAGE_PADDING: number = 16

/** 内容区通用间距 */
export const SPACE_SMALL: number = 8

/** 卡片内边距 */
export const SPACE_CARD_PADDING: number = 16

/** 区块之间 */
export const SPACE_SECTION: number = 20

// ==============================
// 尺寸与圆角
// ==============================

/** 卡片圆角 */
export const SIZE_CARD_RADIUS: number = 14

/** 输入框 / 搜索框圆角 */
export const SIZE_INPUT_RADIUS: number = 12

/** 地图容器圆角 */
export const SIZE_MAP_AREA_RADIUS: number = 16

/** 品牌栏胶囊按钮圆角 */
export const SIZE_BUTTON_RADIUS: number = 10

/** 搜索框高度同时容纳 40vp 的搜索与清空按钮热区。 */
export const SIZE_SEARCH_HEIGHT: number = 40

/** 头像直径 */
export const SIZE_AVATAR: number = 54

/** 底部导航图标字号 */
export const SIZE_NAV_ICON: number = SIZE_ICON

/** 底部悬浮胶囊导航栏高度（vp） */
export const SIZE_NAV_BAR_HEIGHT: number = 64

/** 底部悬浮胶囊距底部安全区边距（vp） */
export const SIZE_NAV_BOTTOM_MARGIN: number = 8

/** 底部悬浮胶囊占用的总避让高度（vp）：barOverlap 开启后内容穿透到底栏下，底部控件需让开此高度 */
export const SIZE_FLOATING_NAV_RESERVED: number = SIZE_NAV_BAR_HEIGHT + SIZE_NAV_BOTTOM_MARGIN

/** 系统底部手势导航条安全区高度（vp）：MapComponent 内部 XComponent 不传递 expandSafeArea，需显式向下延伸此高度铺满屏底 */
export const SIZE_BOTTOM_GESTURE_SAFE_AREA: number = 28

/** HDS MINI 标题栏高度（vp）：二级页 Scroll 顶部内边距需让开此高度，使内容静止不遮挡、上滑可穿透顶栏触发液态玻璃模糊 */
export const SIZE_HDS_MINI_TITLE_BAR: number = 56

// ==============================
// 液态玻璃（系统沉浸材质与自定义浮层玻璃令牌）
// ==============================

/** 液态玻璃胶囊/浮层高光描边色（随浅/深色切换镜面边缘亮度，匹配 HdsTabs 与 HdsNavigation 返回圆钮包边） */
export const COLOR_GLASS_BORDER: Resource = $r('app.color.glass_border')

/** 液态玻璃包边线宽（vp） */
export const SIZE_GLASS_BORDER_WIDTH: number = 0.6

/** 地图悬浮玻璃控件柔和投影 */
export const GLASS_FLOAT_SHADOW: ShadowOptions = {
  radius: 18,
  color: '#24000000',
  offsetX: 0,
  offsetY: 4
}

/** 二级页 HDS 标题栏统一液态玻璃样式：返回圆钮沉浸玻璃高光包边 + 滚动穿透沉浸渐变模糊 */
export const HDS_GLASS_TITLE_BAR_STYLE: TitleBarStyleOptions = {
  blurStrategy: BlurStrategy.ENABLE,
  scrollEffectOpts: {
    enableScrollEffect: true,
    scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR
  },
  systemMaterialEffect: {
    materialType: hdsMaterial.MaterialType.IMMERSIVE,
    materialLevel: hdsMaterial.MaterialLevel.EXQUISITE
  }
}
