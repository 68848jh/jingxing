import {
  LandmarkEntry,
  SmsViolationParse,
  extractDirection,
  maskVehicleInfo
} from '../models/ViolationSmsParser'

/** 时间戳 → "2024/4/11 13:12:10"（月日不补零，时分秒补零） */
export function formatTimestamp(ts: number): string {
  const d: Date = new Date(ts)
  const h: string = d.getHours() < 10 ? '0' + d.getHours() : '' + d.getHours()
  const m: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : '' + d.getMinutes()
  const s: string = d.getSeconds() < 10 ? '0' + d.getSeconds() : '' + d.getSeconds()
  return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate() + ' ' + h + ':' + m + ':' + s
}

/**
 * 组装短信/路段标注点的描述文本，格式参考社区违章点位分享文案：
 *   【六环外】房山区六环路阎村桥北 双向 ---更新时间：2024/4/11 13:12:10
 *   违法行为：…
 *   车辆：…（车牌已脱敏）
 *   违法时间：…
 *   注：更新时间系首次添加时间；位置按地标"…"近似解析，非精确定位。
 * 抓拍方向优先级：分享文本解析 > 地标库整理值 > "方向未知"；
 * 更新时间优先级：分享文本提供 > 首次添加时间；
 * landmark 为 null 表示走地点检索定位，此时不标注六环内外与地标名；
 * roadSnapped 表示检索命中点已就近贴合道路范围。
 */
export function buildSmsDescription(parse: SmsViolationParse, landmark: LandmarkEntry | null,
  isFullSms: boolean, addedAt: number, roadSnapped: boolean): string {
  // 抓拍方向：分享文本 > 地标库整理值 > 方向未知
  let captureDir: string = '方向未知'
  let captureDirFromShare: boolean = false
  if (parse.captureDirection !== undefined && parse.captureDirection !== '') {
    captureDir = parse.captureDirection
    captureDirFromShare = true
  } else if (landmark !== null && landmark.captureDirection !== undefined &&
    landmark.captureDirection !== '') {
    captureDir = landmark.captureDirection
  }
  // 更新时间：分享文本提供 > 首次添加时间
  const hasShareTime: boolean = parse.updatedAtText !== undefined && parse.updatedAtText !== ''
  const updatedLine: string = hasShareTime
    ? ' ---更新时间：' + parse.updatedAtText
    : ' ---更新时间：' + formatTimestamp(addedAt)
  const ringLabel: string = landmark !== null ? (landmark.withinSixRing ? '【六环内】' : '【六环外】') : ''
  let desc: string = ringLabel + parse.locationText + ' ' + captureDir + updatedLine
  if (parse.violation !== '') {
    desc += '\n违法行为：' + parse.violation
  }
  if (parse.travelDirection !== '') {
    desc += '\n行车方向：' + parse.travelDirection + '（短信解析）'
  }
  if (parse.vehicleText !== '') {
    desc += '\n车辆：' + maskVehicleInfo(parse.vehicleText) + '（车牌已脱敏）'
  }
  if (parse.timeText !== '') {
    desc += '\n违法时间：' + parse.timeText
  }
  let note: string = '注：' + (hasShareTime ? '更新时间来自分享文本' : '更新时间系首次添加时间')
  if (captureDirFromShare) {
    note += '；抓拍方向来自分享文本'
  } else if (landmark !== null && landmark.captureDirection !== undefined &&
    landmark.captureDirection !== '') {
    note += '；抓拍方向为网友提供的整理值'
  }
  if (!isFullSms) {
    note += '；未提供完整短信，违法行为等要素未知'
  }
  if (landmark !== null) {
    const direction: string = extractDirection(parse.locationText, landmark.name)
    note += '；位置按地标"' + landmark.name + direction + '"近似解析，非精确定位'
  } else if (roadSnapped) {
    note += '；位置按地点检索并就近贴合道路近似解析，非精确定位'
  } else {
    note += '；位置按地点检索结果近似解析，非精确定位'
  }
  desc += '\n' + note + '。'
  return desc
}
