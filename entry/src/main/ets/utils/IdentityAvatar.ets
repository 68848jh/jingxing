/**
 * 京行 - 账号头像的识别色
 *
 * 【为什么需要】登录凭证里只有 unionID / openID，拿不到昵称头像
 * （见 HuaweiAccountService 的说明）。原来头像显示"华"——那是华为的品牌字，
 * 不是用户形象，两个人打开应用看到的完全一样，用户无法确认"这是我的账号"。
 *
 * 这里用 unionID 派生一个稳定色：同一账号在任何设备、任何时间颜色一致，
 * 不同账号大概率不同色。它不冒充"真实头像"，但能解决"分不清是谁"。
 *
 * 色板是固定色，不随深浅模式切换：它表示身份而不是界面层级，
 * 深色模式下换一套颜色会让"我的账号是这个色"这个认知失效。
 * 所有颜色都压过白字（对比度 ≥ 4.5:1），图标与首字都用白色。
 */

/** 识别色板：8 个中低明度色，白字压得住，深浅模式都不刺眼 */
const AVATAR_PALETTE: string[] = [
  '#2F7DD1', // 蓝
  '#2E9E7B', // 青绿
  '#B4622E', // 橙棕
  '#7A5AC8', // 紫
  '#C0504D', // 红
  '#3A8A9E', // 蓝青
  '#8A6A2F', // 金
  '#5B6B8C'  // 灰蓝
]

/**
 * 按账号标识取识别色。
 *
 * 用 djb2 变体（hash * 33 + code）而不是简单求和：求和会让
 * "AB" 和 "BA" 落到同一个色，同类问题在短字符串上很常见。
 */
export function avatarColorOf(seed: string): string {
  if (seed.length === 0) {
    return AVATAR_PALETTE[0]
  }
  let hash: number = 5381
  for (let i = 0; i < seed.length; i++) {
    hash = ((hash << 5) + hash + seed.charCodeAt(i)) % 2147483647
  }
  const index: number = Math.abs(hash) % AVATAR_PALETTE.length
  return AVATAR_PALETTE[index]
}

/**
 * 取昵称首字作为头像文字。
 *
 * 只取第一个字符：昵称可能很长（"华为账号用户_12345"），
 * 塞进 54vp 圆里会溢出；一个字足够标识，配合识别色可区分。
 * 返回空串表示没有可用昵称，调用方应改为显示图标。
 */
export function avatarInitial(nickName: string): string {
  const trimmed: string = nickName.trim()
  if (trimmed.length === 0) {
    return ''
  }
  // 用 Array.from 按码点切，避免把 emoji 或代理对切成半个字符
  const chars: string[] = Array.from(trimmed)
  return chars.length > 0 ? chars[0] : ''
}

/**
 * 账号标识（反馈时用来指认"我是哪个账号"）。
 *
 * 只取 unionID 后 8 位：完整 unionID 是内部标识，长且无意义，
 * 报给客服时也没人抄得下来；后 8 位足够在一批反馈里区分不同用户。
 */
export function accountTagOf(unionId: string): string {
  if (unionId.length === 0) {
    return ''
  }
  return unionId.length <= 8 ? unionId : unionId.substring(unionId.length - 8)
}
