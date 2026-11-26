/**
 * 京行 - 违法告知短信解析 / 内置地标库
 *
 * 【本文件现在的实际用途】只有地标库部分（BEIJING_LANDMARKS + landmarkPoint）
 * 还在被搜索功能使用（MapSearchActions 用它兜底"按地名找位置"）。
 * 下面的 parseViolationSms / parseLocationOnly / parseSharedPointText 三个解析函数
 * 目前**没有调用方**：短信解析改在后台录入时做（tools/admin_server.py 的
 * parse_violation_sms，规则与本文件一致，改动时两处一起改）。
 *
 * 【能力边界，请诚实看待】
 * 系统地图服务（Map Kit）不提供中文地名 → 坐标的地理编码能力，
 * 所以这里不做假 geocoding，而是：
 *   1. 从短信原文解析出"告知路段"（如"房山区六环路阎村桥北"）；
 *   2. 在内置地标库（BEIJING_LANDMARKS，整理的近似坐标）中匹配地标名；
 *   3. 直接锚定地标近似坐标（摄像头在道路上，不做人为方位偏移）；
 *   4. 标注结果一律标记"待核实"，来源注明"近似定位"。
 * 地标库没有的路段如实告知"暂无该点位"，绝不编坐标。
 *
 * 解析失败的可能：短信格式变化、路段不在地标库中。
 * 此时返回 null / 不匹配，由界面如实提示，不猜测。
 */

import { CoordSystem, GeoPoint } from './MapDataSource'

/** 从违法告知短信解析出的要素 */
export interface SmsViolationParse {
  /** 车辆描述（车型+车牌片段），如"小型新能源汽车京A12345"；未识别为空字符串 */
  vehicleText: string
  /** 违法时间描述，如"2026年11月2日08:15"；未识别为空字符串 */
  timeText: string
  /** 告知路段/位置原文，如"房山区六环路阎村桥北"；这是标注点位的必要条件 */
  locationText: string
  /** 违法行为描述（『』/「」/引号内）；未识别为空字符串 */
  violation: string
  /** 行政区（如"房山区"）；未识别为空字符串 */
  district: string
  /** 行车方向（如"西向东"，来自"由西向东行驶"）；短信未提供为空字符串 */
  travelDirection: string
  /** 抓拍方向（如"东向西"/"双向"），来自分享点位文本；未提供为 undefined */
  captureDirection?: string
  /** 分享点位文本提供的更新时间原文（如"2022/1/19 0:16:19"）；未提供为 undefined */
  updatedAtText?: string
}

/**
 * 解析违法告知短信。
 *
 * 典型格式（北京交警告知短信）：
 *   【北京交警】您的<车型+车牌>于<时间>在<位置>，被交通技术监控设备
 *   记录了『<违法行为>』的违法行为…
 *
 * 位置识别不到时返回 null——没有位置就没有可标注的点，如实失败。
 */
export function parseViolationSms(raw: string): SmsViolationParse | null {
  if (raw === undefined || raw === null) {
    return null
  }
  // 短信常带换行与多余空格，统一成单个空格便于匹配
  const text: string = raw.replace(/\s+/g, ' ')

  // 告知路段：优先取"在…，被"之间的内容；短信格式变化时退化为"在…"到首个断句符
  let locationText: string = ''
  let match: RegExpExecArray | null = /在([^，,。;；]{2,40}?)[，,]?\s*被/.exec(text)
  if (match !== null) {
    locationText = match[1]
  } else {
    match = /在([^，,。;；]{2,40})/.exec(text)
    if (match !== null) {
      locationText = match[1]
    }
  }
  if (locationText === '') {
    return null
  }

  // 违法行为：『』、「」或弯引号内
  let violation: string = ''
  match = /『(.+?)』/.exec(text)
  if (match === null) {
    match = /「(.+?)」/.exec(text)
  }
  if (match === null) {
    match = /“(.+?)”/.exec(text)
  }
  if (match !== null) {
    violation = match[1]
  }

  // 车辆：您的<车型+车牌>于
  let vehicleText: string = ''
  match = /您的(.{1,24}?)于/.exec(text)
  if (match !== null) {
    vehicleText = match[1]
  }

  // 时间：于<时间>在
  let timeText: string = ''
  match = /于(.{1,32}?)在/.exec(text)
  if (match !== null) {
    timeText = match[1]
  }

  // 行车方向：由/自 + 东西南北 + 向 + 东西南北（如"由西向东行驶"→"西向东"）
  let travelDirection: string = ''
  match = /(?:由|自)(东|南|西|北)向(东|南|西|北)/.exec(text)
  if (match !== null) {
    travelDirection = match[1] + '向' + match[2]
  }

  // 行政区：位置中的"xx区/县"
  let district: string = ''
  match = /([\u4e00-\u9fa5]{1,4}(?:区|县))/.exec(locationText)
  if (match !== null) {
    district = match[1]
  }

  return {
    vehicleText: vehicleText,
    timeText: timeText,
    locationText: locationText,
    violation: violation,
    district: district,
    travelDirection: travelDirection
  }
}

/**
 * 把整段输入当作告知路段解析（如"房山区六环路阎村桥北"）。
 *
 * 用于用户不贴完整短信、只输入路段文本的场景：
 * 去掉多余空白与"在"前缀，截断到首个断句符后整段作为位置原文；
 * 车辆/时间/违法行为等要素留空。空文本返回 null。
 * 调用方应先尝试 parseViolationSms（完整短信），失败再走本函数兜底。
 */
export function parseLocationOnly(raw: string): SmsViolationParse | null {
  if (raw === undefined || raw === null) {
    return null
  }
  const text: string = raw.replace(/\s+/g, ' ').trim()
  if (text.length === 0) {
    return null
  }

  let locationText: string = text
  if (locationText.charAt(0) === '在') {
    locationText = locationText.substring(1)
  }
  // 用户可能粘贴整句话，截断到首个断句符
  const cut: number = locationText.search(/[，,。;；]/)
  if (cut >= 0) {
    locationText = locationText.substring(0, cut)
  }
  if (locationText.length < 2 || locationText.length > 40) {
    return null
  }

  let district: string = ''
  const match: RegExpExecArray | null = /([\u4e00-\u9fa5]{1,4}(?:区|县))/.exec(locationText)
  if (match !== null) {
    district = match[1]
  }

  return {
    vehicleText: '',
    timeText: '',
    locationText: locationText,
    violation: '',
    district: district,
    travelDirection: ''
  }
}

/**
 * 解析分享点位文本（社区违章点位分享格式）。
 *
 * 典型格式（本应用描述卡同款文案，支持回贴）：
 *   【六环外】房山区六环路阎村桥北 双向 ---更新时间：2024/4/11 13:12:10
 *   回龙观西大街风雅园三区口 东向西---更新时间：2022/1/19 0:16:19
 *
 * 要素：可选行首【…】标签；"---/—/——"分隔符；左侧末尾方向词
 * （东西南北互向或"双向"，前置空格可选）；右侧"更新时间：<时间>"。
 * 不能确认是分享文本（既无"分隔符+更新时间"结构、也无末尾方向词）
 * 时返回 null，由调用方继续走 parseLocationOnly 兜底，
 * 避免吞掉普通路段输入。
 */
export function parseSharedPointText(raw: string): SmsViolationParse | null {
  if (raw === undefined || raw === null) {
    return null
  }
  let text: string = raw.replace(/\s+/g, ' ').trim()
  if (text.length === 0) {
    return null
  }
  // 剥离行首【…】标签（如【六环内】/【六环外】）
  const tagMatch: RegExpExecArray | null = /^【[^】]{1,8}】/.exec(text)
  if (tagMatch !== null) {
    text = text.substring(tagMatch[0].length).trim()
  }
  // 分隔符（---/—/——）：左侧"位置 方向"，右侧"更新时间：…"
  const sepMatch: RegExpExecArray | null = /(?:-{2,}|—{1,2})/.exec(text)
  let left: string = text
  let right: string = ''
  if (sepMatch !== null) {
    left = text.substring(0, sepMatch.index).trim()
    right = text.substring(sepMatch.index + sepMatch[0].length).trim()
  }
  if (left.length === 0) {
    return null
  }
  // 末尾方向词：东西南北互向或"双向"（前置空格可选）
  let locationText: string = left
  let captureDirection: string = ''
  const dirMatch: RegExpExecArray | null = /\s?((?:[东南西北]向[东南西北])|双向)$/.exec(left)
  if (dirMatch !== null) {
    captureDirection = dirMatch[1]
    locationText = left.substring(0, dirMatch.index).trim()
  }
  // 右侧更新时间
  let updatedAtText: string = ''
  if (right !== '') {
    const timeMatch: RegExpExecArray | null = /更新时间\s*[：:]\s*(.+)$/.exec(right)
    if (timeMatch !== null) {
      updatedAtText = timeMatch[1].trim()
    }
  }
  // 必须能确认是分享文本：有"分隔符+更新时间"结构，或带末尾方向词
  if (updatedAtText === '' && captureDirection === '') {
    return null
  }
  if (locationText.length < 2 || locationText.length > 40) {
    return null
  }
  // 行政区：位置中的"xx区/县"
  let district: string = ''
  const districtMatch: RegExpExecArray | null = /([\u4e00-\u9fa5]{1,4}(?:区|县))/.exec(locationText)
  if (districtMatch !== null) {
    district = districtMatch[1]
  }
  return {
    vehicleText: '',
    timeText: '',
    locationText: locationText,
    violation: '',
    district: district,
    travelDirection: '',
    captureDirection: captureDirection,
    updatedAtText: updatedAtText
  }
}

/** 内置地标条目（近似坐标，WGS84，整理值） */
export interface LandmarkEntry {
  /** 地标名称，如"阎村桥" */
  name: string
  /** 所在行政区，如"房山区" */
  district: string
  /** 是否位于六环路（不含）以内（整理值，用于【六环内/外】标签） */
  withinSixRing: boolean
  /** 抓拍方向（如"双向"/"西向东"），网友提供的整理值；无数据为空/缺省 */
  captureDirection?: string
  /** 近似纬度 */
  latitude: number
  /** 近似经度 */
  longitude: number
}

/**
 * 北京内置地标库。
 *
 * 覆盖环路桥、主要路口、进京检查站等违法告知短信的高频地点。
 * 坐标为整理的近似值（WGS84），withinSixRing 为整理的六环内外标注，
 * captureDirection 为网友提供的抓拍方向整理值（可缺省），
 * 仅供粗略标注，不代表精确定位。
 * 后续接入真实地理编码服务时替换 resolveLandmark 即可，界面不用改。
 */
export const BEIJING_LANDMARKS: LandmarkEntry[] = [
  { name: '阎村桥', district: '房山区', withinSixRing: false, captureDirection: '双向', latitude: 39.7350, longitude: 116.1080 },
  { name: '良乡桥', district: '房山区', withinSixRing: false, latitude: 39.7310, longitude: 116.1550 },
  { name: '窦店检查站', district: '房山区', withinSixRing: false, latitude: 39.6350, longitude: 116.1480 },
  { name: '天安门东路口', district: '东城区', withinSixRing: true, latitude: 39.9075, longitude: 116.4010 },
  { name: '东单路口', district: '东城区', withinSixRing: true, latitude: 39.9068, longitude: 116.4180 },
  { name: '天坛东门路口', district: '东城区', withinSixRing: true, latitude: 39.8822, longitude: 116.4170 },
  { name: '西单路口', district: '西城区', withinSixRing: true, latitude: 39.9066, longitude: 116.3740 },
  { name: '复兴门桥', district: '西城区', withinSixRing: true, latitude: 39.9066, longitude: 116.3563 },
  { name: '西直门桥', district: '西城区', withinSixRing: true, latitude: 39.9404, longitude: 116.3480 },
  { name: '马甸桥', district: '西城区', withinSixRing: true, latitude: 39.9690, longitude: 116.3770 },
  { name: '建国门桥', district: '朝阳区', withinSixRing: true, latitude: 39.9069, longitude: 116.4355 },
  { name: '朝阳门桥', district: '朝阳区', withinSixRing: true, latitude: 39.9240, longitude: 116.4350 },
  { name: '国贸桥', district: '朝阳区', withinSixRing: true, latitude: 39.9087, longitude: 116.4600 },
  { name: '三元桥', district: '朝阳区', withinSixRing: true, latitude: 39.9600, longitude: 116.4570 },
  { name: '中关村大街北口', district: '海淀区', withinSixRing: true, latitude: 39.9830, longitude: 116.3160 },
  { name: '杜家坎收费站', district: '丰台区', withinSixRing: true, latitude: 39.8480, longitude: 116.2010 },
  { name: '榆垡检查站', district: '大兴区', withinSixRing: false, latitude: 39.4730, longitude: 116.3530 },
  { name: '永乐检查站', district: '通州区', withinSixRing: false, latitude: 39.6770, longitude: 116.8130 },
  { name: '白庙检查站', district: '通州区', withinSixRing: false, latitude: 39.9550, longitude: 116.8280 },
  { name: '昌平政府街路口', district: '昌平区', withinSixRing: false, latitude: 40.2190, longitude: 116.2310 },
  { name: '康庄检查站', district: '延庆区', withinSixRing: false, latitude: 40.3570, longitude: 115.9520 },
  { name: '司马台检查站', district: '密云区', withinSixRing: false, latitude: 40.6520, longitude: 117.2780 }
]

/**
 * 在地标库中匹配告知路段。
 * 规则：名称出现在路段原文中才算命中；更长的名称优先（"阎村桥"优先于"村桥"类噪音），
 * 同长时行政 区一致的优先。匹配不到返回 null，由界面如实提示。
 */
export function resolveLandmark(locationText: string, district: string): LandmarkEntry | null {
  let best: LandmarkEntry | null = null
  for (let i = 0; i < BEIJING_LANDMARKS.length; i++) {
    const entry: LandmarkEntry = BEIJING_LANDMARKS[i]
    if (locationText.indexOf(entry.name) < 0) {
      continue
    }
    if (best === null) {
      best = entry
      continue
    }
    if (entry.name.length > best.name.length) {
      best = entry
    } else if (entry.name.length === best.name.length &&
      district !== '' && entry.district === district && best.district !== district) {
      best = entry
    }
  }
  return best
}

/**
 * 从路段原文中提取地标后的方位词（东/南/西/北），如"阎村桥北"提取出"北"。
 * 没有方位词返回空字符串。
 */
export function extractDirection(locationText: string, landmarkName: string): string {
  const idx: number = locationText.indexOf(landmarkName)
  if (idx < 0) {
    return ''
  }
  const rest: string = locationText.substring(idx + landmarkName.length)
  if (rest.length === 0) {
    return ''
  }
  const first: string = rest.charAt(0)
  if (first === '东' || first === '南' || first === '西' || first === '北') {
    return first
  }
  return ''
}

/**
 * 地标近似坐标（WGS84），MapEngine 上图前会经 rectifyCoordinate 对齐底图。
 * 方向词仅用于描述展示，不再参与坐标偏移：
 * 摄像头位于道路上，直接锚定地标坐标比人为偏移约 300 米更贴近真实位置。
 */
export function landmarkPoint(entry: LandmarkEntry, direction: string): GeoPoint {
  return { latitude: entry.latitude, longitude: entry.longitude, coord: CoordSystem.WGS84 }
}

/** 车牌号匹配：省份简称 + 发牌机关字母 + 序号（普通 5 位 / 新能源 6 位） */
const PLATE_SOURCE: string =
  '[京津冀晋蒙辽吉黑沪苏浙皖闽赣鲁豫鄂湘粤桂琼渝川贵云藏陕甘青宁新]' +
  '[A-HJ-NP-Z][A-HJ-NP-Z0-9]{5,6}'

/** 单个车牌脱敏：保留前 3 位（省+机关+序号首位，兼顾新能源 D/F 标识）与后 2 位，中间打码 */
function maskPlate(plate: string): string {
  if (plate.length < 6) {
    return plate
  }
  let masked: string = plate.substring(0, 3)
  for (let i = 3; i < plate.length - 2; i++) {
    masked += '*'
  }
  masked += plate.substring(plate.length - 2)
  return masked
}

/**
 * 车辆信息脱敏：把文本中出现的车牌号打码（保留前 2 后 2），
 * 车型等其余描述保留。如"小型新能源汽车京A12345"→"小型新能源汽车京A***45"。
 * 完整短信含用户车牌等隐私，展示前必须脱敏；解析结果（SmsViolationParse）
 * 保留原文，脱敏只在展示组装时做。
 */
export function maskVehicleInfo(vehicleText: string): string {
  if (vehicleText === undefined || vehicleText === null || vehicleText.length === 0) {
    return ''
  }
  const regex: RegExp = new RegExp(PLATE_SOURCE, 'g')
  let masked: string = ''
  let lastIndex: number = 0
  let match: RegExpExecArray | null = regex.exec(vehicleText)
  while (match !== null) {
    const plate: string = match[0]
    masked += vehicleText.substring(lastIndex, match.index)
    masked += maskPlate(plate)
    lastIndex = match.index + plate.length
    match = regex.exec(vehicleText)
  }
  masked += vehicleText.substring(lastIndex)
  return masked
}
