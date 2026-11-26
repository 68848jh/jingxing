/**
 * 京行 - 法务正文的块模型
 *
 * 【为什么单独一个文件】《用户协议》与《隐私政策》都从「设置」里进，
 * 用同一个渲染容器。两份正文各自一个文件维护，类型与构造函数放在这里，
 * 谁也不用反过来 import 对方（否则 Settings ↔ PrivacyPolicy 会形成循环依赖）。
 */

/**
 * 正文块。
 *
 * 【为什么要分类型】协议模板要求"重要条款加粗提醒"，而说明类页面是普通段落
 * 加列表项。改成一条有序的块列表，类型决定渲染样式，顺序即原文顺序。
 */
export interface SettingBlock {
  text: string
  /** p = 普通段落；b = 加粗强调（重要条款）；i = 列表项（前面带圆点） */
  kind: string
}

/** 内容区块 */
export interface SettingSection {
  heading: string
  blocks: SettingBlock[]
}

/** 普通段落 */
export function p(text: string): SettingBlock {
  return { text: text, kind: 'p' }
}

/** 加粗强调段落：需要用户特别注意的条款 */
export function b(text: string): SettingBlock {
  return { text: text, kind: 'b' }
}

/** 列表项：前面带一个圆点，用于并列短句 */
export function li(text: string): SettingBlock {
  return { text: text, kind: 'i' }
}
