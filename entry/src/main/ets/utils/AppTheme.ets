/**
 * 京行地图 - 全局主题配置
 *
 * 统一管理应用颜色、字号、尺寸与圆角。
 * 页面和组件通过 import 引用，禁止在页面中写死色值或字号。
 *
 * 命名规范：
 *   COLOR_*  颜色
 *   TEXT_*   字号（统一为 number，单位 fp）
 *   SPACE_*  间距
 *   SIZE_*   控件尺寸 / 圆角
 */

// ==============================
// 颜色 - 背景层
// ==============================

/** 页面底色 */
export const COLOR_PAGE_BACKGROUND: string = '#101923'

/** 卡片、输入框、设置组背景 */
export const COLOR_CARD_BACKGROUND: string = '#263442'

/** 地图容器背景（比卡片略偏青） */
export const COLOR_MAP_BACKGROUND: string = '#263B46'

/** 品牌栏胶囊按钮背景 */
export const COLOR_BUTTON_BACKGROUND: string = '#263747'

/** 底部导航背景 */
export const COLOR_NAV_BACKGROUND: string = '#1A2836'

/** 头像占位背景 */
export const COLOR_USER_AVATAR: string = '#344D61'

// ==============================
// 颜色 - 文字
// ==============================

/** 标题、主文字 */
export const COLOR_TEXT_PRIMARY: string = '#FFFFFF'

/** 页面副标题 */
export const COLOR_TEXT_SECONDARY: string = '#A8B6C5'

/** 说明文字、设置项描述 */
export const COLOR_TEXT_MUTED: string = '#8797A7'

/** 空状态主文字 */
export const COLOR_TEXT_LIGHT: string = '#DCE8F1'

/** 品牌栏胶囊按钮文字 */
export const COLOR_TEXT_BRAND_BUTTON: string = '#D9E8F5'

/** 搜索框内放大镜图标 */
export const COLOR_TEXT_SEARCH_ICON: string = '#9EAFBF'

/** 地图占位区副标题 */
export const COLOR_TEXT_MAP_SUBTITLE: string = '#A8B8C7'

/** 地图占位区角标 */
export const COLOR_TEXT_MAP_LABEL: string = '#7792A8'

/** 不可用的图标 / 操作文字（即将超出范围、未定位） */
export const COLOR_TEXT_DISABLED: string = '#5F7789'

/** 底部导航未选中文字与图标 */
export const COLOR_TEXT_NAV_INACTIVE: string = '#AAB6C2'

/** 空状态的大号占位图标 */
export const COLOR_ICON_MUTED: string = '#536B7F'

/** 图例文字 */
export const COLOR_BORDER_TEXT: string = '#D1DDE6'

// ==============================
// 颜色 - 强调与状态
// ==============================

/** 主题强调色（导航选中、可点击文字） */
export const COLOR_ACCENT: string = '#65B8FF'

/** 强调色浅色（定位等次级操作） */
export const COLOR_ACCENT_LIGHT: string = '#8FC5FF'

/** 已核实 */
export const COLOR_STATUS_SUCCESS: string = '#36C98F'

/** 待核实 */
export const COLOR_STATUS_WARNING: string = '#E9B65C'

/** 危险操作 / 错误提示 */
export const COLOR_STATUS_ERROR: string = '#E5736B'

/** 选中态填充（筛选标签、分段控件选中） */
export const COLOR_ACCENT_FILL: string = '#1E3D55'

// ==============================
// 颜色 - 摄像头点位分类（A/B/C/D 图标主色，与可信度标识互相独立）
// ==============================

/** A类：六环内进京证执法点（红，可能同时拍摄高峰期限行） */
export const COLOR_CAMERA_INNER_PERMIT: string = '#E5534B'

/** B类：高峰期限行执法点（橙，不涉及六环内进京证） */
export const COLOR_CAMERA_PEAK_HOURS: string = '#E98A3C'

/** C类：停拍或个例点位（灰，保留查询能力） */
export const COLOR_CAMERA_STOPPED: string = '#8A97A5'

/** D类：六环外进京证区域点位（蓝，区域通行提示） */
export const COLOR_CAMERA_OUTER_PERMIT: string = '#5A9BF0'

/** 弹出面板背景 */
export const COLOR_PANEL_BACKGROUND: string = '#1F2C39'

/** 遮罩层 */
export const COLOR_MASK: string = '#99000000'

/** 轻遮罩：卡片暗化层、"查看大图"角标、悬浮圆钮底、点位名底 */
export const COLOR_SCRIM_LIGHT: string = '#66000000'

/** 浮层顶栏底（半透明导航色） */
export const COLOR_SCRIM_NAV: string = '#F21A2836'

/** 分割线 */
export const COLOR_DIVIDER: string = '#31424F'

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

/** 图例圆点 */
export const TEXT_DOT: number = 10

/** 图标字号 */
export const TEXT_ICON_SEARCH: number = 23
/** 顶栏内的小号图标（搜索胶囊里的放大镜、底栏操作按钮） */
export const TEXT_ICON_SEARCH_SMALL: number = 16
export const TEXT_ICON_NAV: number = 23
export const TEXT_ICON_ARROW: number = 23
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

/** 搜索框高度 */
export const SIZE_SEARCH_HEIGHT: number = 44

/** 头像直径 */
export const SIZE_AVATAR: number = 54

/** 底部导航图标字号 */
export const SIZE_NAV_ICON: number = 23
