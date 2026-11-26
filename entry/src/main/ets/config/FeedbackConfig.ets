/**
 * 京行 - 意见反馈配置
 *
 * 反馈出口没有后端，走「系统邮件 + 剪贴板兜底」：
 * 应用只负责把结构化文本交给用户，发不发、发到哪由用户在邮件应用里决定。
 * 所以这里只需要一个收件地址和几个文案常量。
 */

/**
 * 反馈收件邮箱。
 *
 * 【只在这里改】隐私政策正文里的联系邮箱也要同步改（共 4 处），
 * 两处不一致会让用户以为是钓鱼邮件。
 */
export const FEEDBACK_EMAIL: string = 'ops.zen@petalmail.com'

/** 邮件主题前缀，便于在收件箱建过滤规则 */
export const FEEDBACK_SUBJECT_PREFIX: string = '[京行]'

/** 反馈类型 */
export interface FeedbackType {
  key: string
  label: string
}

/**
 * 反馈类型。
 *
 * 前三个是"我们数据错了"，后两个是"应用本身"——
 * 收到邮件先看类型，就知道该改数据还是改代码。
 */
export const FEEDBACK_TYPES: FeedbackType[] = [
  { key: 'location', label: '位置错误' },
  { key: 'attribute', label: '属性不符' },
  { key: 'removed', label: '已停用或拆除' },
  { key: 'suggestion', label: '功能建议' },
  { key: 'other', label: '其他' }
]

/** 描述字数上限，与页面上显示的计数器保持一致 */
export const FEEDBACK_DESC_MAX: number = 500

/**
 * 从点位卡带进来的上下文。
 *
 * 只有从点位卡进入反馈页时才存在；设置页进入的通用反馈没有这一块。
 * 有了它，用户不用手抄路名和坐标——这是反馈能不能被处理的前提。
 */
export interface FeedbackPointContext {
  /** 点位名称（路名 + 路口描述） */
  name: string
  /** 点位标识 */
  pointId: string
  /** 经度 */
  lng: number
  /** 纬度 */
  lat: number
  /** 点位上的补充说明（抓拍方向、执法属性等），可为空 */
  note: string
}

/** 按 key 取反馈类型名称，找不到时返回"其他" */
export function feedbackTypeLabel(key: string): string {
  const found: FeedbackType | undefined = FEEDBACK_TYPES.find((item: FeedbackType) => item.key === key)
  return found === undefined ? '其他' : found.label
}
