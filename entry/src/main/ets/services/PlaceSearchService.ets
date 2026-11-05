/**
 * 京行地图 - 地点检索服务（Map Kit Site 搜索封装）
 *
 * 作用：搜索框输入任意地点（"天安门"、"中关村"、"五道口购物中心"等）时，
 * 调用 Map Kit 地点检索（site.searchByText）兜底查找，弥补内置点位/地标库
 * 覆盖面有限的不足——这是地图应用应有的默认搜索能力。
 *
 * 能力边界（如实）：
 *   - 依赖云端鉴权与网络，鉴权失败/断网时如实返回服务级失败，不伪造结果；
 *   - 无结果（错误码 1002603001）不是失败：服务正常执行了，只是没有命中；
 *   - 坐标为底图坐标系（与地图渲染一致），直接用于上图，不需要再对齐；
 *   - 只取首个命中：本应用信息卡为单结果交互，不做多候选列表。
 */

import { common } from '@kit.AbilityKit'
import { mapCommon, site } from '@kit.MapKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0600
const TAG: string = 'PlaceSearch'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

/** 把任意值安全转成可打印字符串，永不抛异常 */
function sv(value: Object): string {
  if (value === undefined) {
    return 'undef'
  }
  if (value === null) {
    return 'null'
  }
  return String(value)
}

/** 尽力而为地读取错误码，读不到返回空串 */
function safeErrCode(err: BusinessError): string {
  try {
    return '（错误码 ' + sv(err.code) + '）'
  } catch (e) {
    return ''
  }
}

/** 地点检索无结果错误码（服务正常，只是没有命中） */
const ERR_ZERO_RESULT: number = 1002603001

/** 检索半径（米）。北京城区跨度约 40km，50km 默认值足够覆盖 */
const SEARCH_RADIUS: number = 50000

/** 道路贴合检索半径（米）：以首次命中点为中心，就近找道路段 */
const ROAD_REFINE_RADIUS: number = 5000

/**
 * 从路段文本中提取道路名（最左匹配，以道路类后缀结尾）：
 * "回龙观西大街风雅园三区口" → "回龙观西大街"；"房山区六环路阎村桥北" → "房山区六环路"。
 * 提不出返回空串（如纯地标文本"天安门"）。
 */
const ROAD_NAME_PATTERN: RegExp = /[\u4e00-\u9fa5]{2,16}?(?:大街|大道|高速公路|快速路|高速|环路|辅路|街|路|道)/

function extractRoadName(text: string): string {
  const match: RegExpExecArray | null = ROAD_NAME_PATTERN.exec(text)
  return match === null ? '' : match[0]
}

/** 是否含中日韩汉字。SDK 的行政区字段可能是拼音，用它区分"能给人看的"和"不能的" */
function hasCjk(text: string): boolean {
  return /[\u4e00-\u9fa5]/.test(text)
}

/**
 * 从地址描述里抠「市 + 区」。
 * 实测描述串形如 "北京万里路西华智德饭店 漫心府(北京天安门故宫店), Donghuamen,
 * Dongcheng District, Beijing, BEIJING"——中文只有前半段的核心地址，
 * 行政区被拼成英文。这里在中文段里找"XX市""XX区"，抠不到就算了。
 *
 * 【为什么不用 {2,8} 加懒量词】懒匹配会从最左边开始凑够下限就收，
 * "北京万里路…" 会被抠成"京万里路"。直辖市/地级市名都在 2~6 字之间，
 * 用贪婪匹配并锚定到「省/市/区/县」这些后缀，才能吃掉完整的地名。
 */
const REGION_IN_DESC: RegExp =
  /([\u4e00-\u9fa5]{2,6}?市)?([\u4e00-\u9fa5]{2,6}?(?:新区|区|县|旗))/

/**
 * 从地址描述里抠街道/乡镇名。
 * 不用单条正则直接匹配：`[\u4e00-\u9fa5]{2,8}(?:街道|镇|乡)` 会把区名一起吞掉
 * （"东城区东华门街道" → "东城区东华门街道"）。先剥掉「市/区/县」及其前面，
 * 再在剩下的尾巴里找街道——描述里街道一定在区之后。
 */
const STREET_IN_DESC: RegExp = /[\u4e00-\u9fa5]{2,8}?(?:街道|镇|乡)/

/** 剥掉到「区/县」为止的前缀，只留其后的部分；没有区县则原样返回 */
const STRIP_TO_DISTRICT: RegExp = /^[\s\S]*?(?:新区|区|县|旗)/

/**
 * 北京市各区的中文名，按国标行政区划码索引。
 *
 * 【为什么需要这张表】Map Kit 的逆地理编码在中文系统下也只返回英文行政区：
 * adminCode=110101 时 adminLevel1=BEIJING、adminLevel2=Beijing、
 * adminLevel3=Dongcheng District、city.cityName=Beijing，locality / subLocality1
 * 全是 undefined，addressDescription 里也只有门牌那段是中文。
 * 直接把 adminLevel3 拼到卡片上就是"510 米 · Dongcheng District"这种中英混排。
 * SDK 未提供任何语言开关，adminCode 是它唯一给出的、能确定映射到中文的字段。
 *
 * 本应用是进京证场景，行政范围只有北京，16 个区的区划码稳定不变，
 * 所以这里只收北京。查不到（外埠/未覆盖）就返回空串，卡片那一行不渲染，
 * 绝不用英文硬凑。
 */
const BEIJING_DISTRICT_BY_CODE: Map<string, string> = new Map<string, string>([
  ['110101', '东城区'],
  ['110102', '西城区'],
  ['110105', '朝阳区'],
  ['110106', '丰台区'],
  ['110107', '石景山区'],
  ['110108', '海淀区'],
  ['110109', '门头沟区'],
  ['110111', '房山区'],
  ['110112', '通州区'],
  ['110113', '顺义区'],
  ['110114', '昌平区'],
  ['110115', '大兴区'],
  ['110116', '怀柔区'],
  ['110117', '平谷区'],
  ['110118', '密云区'],
  ['110119', '延庆区']
])

/** 命中的地点 */
export interface PlaceHit {
  /** 地点名称 */
  name: string
  /** 格式化详细地址 */
  address: string
  /** 纬度（底图坐标系） */
  latitude: number
  /** 经度（底图坐标系） */
  longitude: number
}

/** 一次地点检索的完整结果 */
export interface PlaceSearchResult {
  /** 检索服务是否成功调用。false 表示网络/鉴权等服务级失败，此时 message 有值 */
  serviceOk: boolean
  /** 命中的第一个地点；未命中时为 null */
  place: PlaceHit | null
  /** 服务级失败时的用户提示（serviceOk 为 true 时为空串） */
  message: string
  /** 是否已把命中点就近贴合到道路范围（仍为近似定位，非精确定位） */
  snappedToRoad?: boolean
}

/** 逆地理编码结果（拆成卡片要用的四段） */
export interface ReverseAddressInfo {
  /** 完整地址描述（原样，可读性最好） */
  description: string
  /** 地区：市 + 区，如「北京市 东城区」 */
  region: string
  /** 街道/乡镇，如「东华门街道」 */
  street: string
  /** 道路名 + 门牌，如「东华门大街 12号」 */
  road: string
}

/** 地点详情名称查询结果 */
export interface PoiDetailName {
  /** 详情服务是否成功返回且带名称 */
  ok: boolean
  /** 详情里的正式地点名称（如「西直门地铁站」）；失败时为空串 */
  name: string
}

/** 空结果：查不到时用它，卡片按字段为空决定不渲染对应行 */
export const EMPTY_REVERSE_ADDRESS: ReverseAddressInfo = {
  description: '',
  region: '',
  street: '',
  road: ''
}

export class PlaceSearchService {
  /**
   * 按关键词检索地点。
   *
   * @param context 应用上下文（searchByText 需要）
   * @param keyword 搜索关键词
   * @param bias 结果偏置位置（通常是当前地图中心），传 undefined 时由服务默认处理
   */
  async searchPlace(
    context: common.Context,
    keyword: string,
    bias: mapCommon.LatLng | undefined
  ): Promise<PlaceSearchResult> {
    const params: site.SearchByTextParams = {
      query: keyword,
      radius: SEARCH_RADIUS
    }
    if (bias !== undefined) {
      params.location = bias
    }
    try {
      const result: site.SearchByTextResult = await site.searchByText(context, params)
      const sites: Array<site.Site> | undefined = result.sites
      if (sites === undefined || sites.length === 0) {
        return { serviceOk: true, place: null, message: '' }
      }
      const first: site.Site = sites[0]
      const loc: mapCommon.LatLng | undefined = first.location
      if (loc === undefined) {
        return { serviceOk: true, place: null, message: '' }
      }
      const hit: PlaceHit = {
        name: first.name ?? keyword,
        address: first.formatAddress ?? '',
        latitude: loc.latitude,
        longitude: loc.longitude
      }
      return { serviceOk: true, place: hit, message: '' }
    } catch (err) {
      const e: BusinessError = err as BusinessError
      if (e.code === ERR_ZERO_RESULT) {
        return { serviceOk: true, place: null, message: '' }
      }
      logw('searchByText failed: ' + sv(e.code) + ' ' + sv(e.message))
      return { serviceOk: false, place: null, message: '地点检索服务暂不可用，请稍后重试' + safeErrCode(e) }
    }
  }

  /**
   * 面向短信/路段标注的道路优先检索：
   * 摄像头位于道路上，普通 POI 检索返回的往往是路侧小区/单位的锚点（在院里，不在路上）。
   * 策略（结果仍为近似定位，非精确定位）：
   *   1. 先按原文检索；命中名称已含道路名（如路口类 POI）时直接采用；
   *   2. 命中为路侧 POI 时，提取道路名就近检索道路段，把 POI 点夹取
   *      （clamp）到道路范围（viewport）内——即"该 POI 门前的道路"；
   *   3. 原文未命中时退回道路名单独检索；
   *   4. 贴合失败不是整体失败：如实退回第 1 步结果，绝不编造坐标。
   */
  async searchRoadOriented(
    context: common.Context,
    query: string,
    bias: mapCommon.LatLng | undefined
  ): Promise<PlaceSearchResult> {
    const roadName: string = extractRoadName(query)
    const base: PlaceSearchResult = await this.searchPlace(context, query, bias)
    if (!base.serviceOk) {
      return base
    }
    if (roadName === '' || roadName === query) {
      return base
    }
    if (base.place === null) {
      // 原文未命中：用道路名单独检索兜底
      return await this.searchPlace(context, roadName, bias)
    }
    if (base.place.name.indexOf(roadName) >= 0) {
      // 命中已与道路相关（路口/道路类 POI），直接采用
      return base
    }
    // 命中为路侧 POI：向道路就近贴合
    try {
      const params: site.SearchByTextParams = {
        query: roadName,
        location: { latitude: base.place.latitude, longitude: base.place.longitude },
        radius: ROAD_REFINE_RADIUS
      }
      const result: site.SearchByTextResult = await site.searchByText(context, params)
      const sites: Array<site.Site> | undefined = result.sites
      if (sites === undefined || sites.length === 0) {
        return base
      }
      let roadNameHit: string = ''
      let roadBounds: mapCommon.LatLngBounds | undefined = undefined
      for (let i: number = 0; i < sites.length; i++) {
        const s: site.Site = sites[i]
        if (s.viewport !== undefined) {
          roadBounds = s.viewport
          roadNameHit = s.name ?? roadName
          break
        }
      }
      if (roadBounds === undefined) {
        // 没有道路范围数据，无法可靠贴合，退回首次命中
        return base
      }
      const ne: mapCommon.LatLng = roadBounds.northeast
      const sw: mapCommon.LatLng = roadBounds.southwest
      const hit: PlaceHit = {
        name: base.place.name,
        address: base.place.address + '（临近' + roadNameHit + '）',
        latitude: Math.min(Math.max(base.place.latitude, sw.latitude), ne.latitude),
        longitude: Math.min(Math.max(base.place.longitude, sw.longitude), ne.longitude)
      }
      return { serviceOk: true, place: hit, message: '', snappedToRoad: true }
    } catch (err) {
      const e: BusinessError = err as BusinessError
      if (e.code !== ERR_ZERO_RESULT) {
        logw('road refine failed: ' + sv(e.code) + ' ' + sv(e.message))
      }
      // 贴合失败不是整体失败，如实退回首次命中
      return base
    }
  }
  /**
   * 按 POI ID 查询地点详情，取正式名称。
   *
   * 【为什么需要这一步】底图 poiClick 事件只带 id/name/position，name 是
   * 底图标注短名（地铁站就是「西单」这种，不带「地铁站」后缀，也没有
   * 类别字段）。花瓣地图点击后展示的全称（「西直门地铁站」）是拿 POI ID
   * 再查地点详情（site.searchById）得到的，这里补齐同一环。
   * 查不到（网络失败 / ID 不互认 / 无名称）时如实返回 ok=false，
   * 调用方保持短名，不伪造后缀。
   */
  async poiDetailName(context: common.Context, poiId: string): Promise<PoiDetailName> {
    try {
      const params: site.SearchByIdParams = {
        siteId: poiId,
        language: 'zh-CN'
      }
      const result: site.SearchByIdResult = await site.searchById(context, params)
      const detail: site.Site | undefined = result.site
      if (detail === undefined || detail.name === undefined || detail.name === '') {
        logw('searchById returned no site name, poiId=' + poiId)
        return { ok: false, name: '' }
      }
      logi('searchById ok: ' + detail.name)
      return { ok: true, name: detail.name }
    } catch (err) {
      const e: BusinessError = err as BusinessError
      logw('searchById failed: ' + sv(e.code) + ' ' + sv(e.message))
      return { ok: false, name: '' }
    }
  }

  /**
   * 坐标反查地址（逆地理编码），拆成卡片要展示的几段。
   *
   * 用在底图 POI 的地标卡上：Map Kit 的 poiClick 事件只带 id / name / position，
   * 没有地址，只能拿坐标再问一次服务。查不到就返回空串字段——卡片会直接省略
   * 那一行，不要用"未知地址"之类的假文案填充。
   *
   * 为什么不用 addressDescription 直接顶所有行：它是中英混排的一长串
   * （"北京万里路西华智德饭店 漫心府(北京天安门故宫店), Donghuamen, Dongcheng
   * District, Beijing, BEIJING"），拿它当"地区"或"街道"填进去既超长又不合语义。
   * addressComponent 里有 city / subLocality / streetNumber 这些结构化字段，
   * 按语义取，拿不到才回退到解析 description。
   *
   * @param context 应用上下文
   * @param latitude 纬度（底图坐标系）
   * @param longitude 经度（底图坐标系）
   * @param title 该地点的名称（POI 名），用于把地址里重复的地点名去掉；无名称传空串
   */
  async reverseAddressInfo(
    context: common.Context,
    latitude: number,
    longitude: number,
    title: string = ''
  ): Promise<ReverseAddressInfo> {
    try {
      const params: site.ReverseGeocodeParams = {
        location: { latitude: latitude, longitude: longitude },
        // 1000 米内取最近的一条描述即可，底图地点不需要跨区兜底
        radius: 1000
      }
      const result: site.ReverseGeocodeResult = await site.reverseGeocode(context, params)
      const rawDesc: string = result.addressDescription === undefined ? '' : result.addressDescription
      const comp: site.AddressComponent | undefined = result.addressComponent
      const info: ReverseAddressInfo = {
        description: PlaceSearchService.buildDescription(rawDesc, title),
        region: PlaceSearchService.buildRegion(comp, rawDesc),
        street: PlaceSearchService.buildStreet(comp, rawDesc),
        road: PlaceSearchService.buildRoad(comp)
      }
      logi('reverseGeocode ok: region=' + info.region + ' street=' + info.street +
        ' road=' + info.road + ' desc=' + info.description)
      return info
    } catch (err) {
      const e: BusinessError = err as BusinessError
      logw('reverseGeocode failed: ' + sv(e.code) + ' ' + sv(e.message))
      return EMPTY_REVERSE_ADDRESS
    }
  }

  /**
   * 掐出地址描述里的中文段。
   *
   * 原始串是 "北京万里路西华智德饭店 漫心府(北京天安门故宫店), Donghuamen,
   * Dongcheng District, Beijing, BEIJING"——后半截是行政区拼音，
   * 既超长又和卡片的「地区」行重复，还会把整个地址行挤成两行。
   *
   * 三步处理：
   *   1. 只保留第一个英文逗号之前的部分（行政区一定在逗号之后）；
   *   2. 按空格切词，逐个丢掉不含汉字的英文词——实测还有
   *      "老舍故居 Fengfu Hu Tong" 这种逗号内混拼音的形态；
   *   3. 去掉与标题重复的前缀——描述以地点名开头很常见
   *      （"老舍故居"），标题已经占了那一行，地址再重复一遍就是废话。
   * 一个汉字都不剩就返回空串，卡片不渲染地址行。
   *
   * @param desc 原始 addressDescription
   * @param title 卡片标题（POI 名称），用于去重
   */
  private static buildDescription(desc: string, title: string): string {
    if (!hasCjk(desc)) {
      return ''
    }
    const head: string = desc.split(',')[0].trim()
    const words: Array<string> = head.split(' ').filter((w: string) => hasCjk(w))
    let cleaned: string = words.join(' ').replace(/[,，\s]+$/, '')
    // 描述以标题开头 → 去掉标题，避免标题行与地址行显示同一句话
    if (title !== '' && hasCjk(title) && cleaned.startsWith(title)) {
      cleaned = cleaned.substring(title.length).trim()
    }
    return cleaned
  }

  /**
   * 市 + 区，如「北京市 东城区」。
   *
   * 【坑】SDK 的 addressComponent 除 streetNumber 外全是英文/拼音。
   * 北京实测：adminLevel1=BEIJING、adminLevel2=Beijing、
   * adminLevel3=Dongcheng District、city.cityName=Beijing、
   * locality / subLocality1 = undefined。原样拼进卡片就是
   * "510 米 · Beijing" 这种中英混排，而 SDK 没有语言开关。
   *
   * 取值优先级：
   *   1. adminCode（国标区划码）→ 本地中文表。这是唯一能确定映射到中文的字段；
   *   2. 结构化字段本身含中文时直接用（换到别的城市 SDK 万一给中文，走这条）；
   *   3. 从 addressDescription 的**中文段**里抠「XX市 XX区」。
   *      只在中文字符范围内搜，避免把 ", Beijing" 这类英文尾巴再抠回来。
   * 都拿不到返回空串，卡片那一行不渲染——不用英文硬凑。
   */
  private static buildRegion(comp: site.AddressComponent | undefined, desc: string): string {
    if (comp !== undefined) {
      const byCode: string = BEIJING_DISTRICT_BY_CODE.get(comp.adminCode ?? '') ?? ''
      if (byCode !== '') {
        return '北京市 ' + byCode
      }
      const cityName: string = comp.city?.cityName ?? ''
      const district: string = comp.subLocality1 ?? ''
      const joined: string = cityName !== '' && district !== ''
        ? cityName + ' ' + district
        : (cityName !== '' ? cityName : district)
      if (hasCjk(joined)) {
        return joined
      }
    }
    const m: RegExpExecArray | null = REGION_IN_DESC.exec(desc)
    if (m === null) {
      return ''
    }
    return m[2] === undefined || m[2] === '' ? (m[1] ?? '') : (m[1] === undefined ? m[2] : m[1] + ' ' + m[2])
  }

  /**
   * 街道/乡镇，如「东华门街道」。
   *
   * SDK 的 subLocality2（街道办一级）在北京实测是 undefined，
   * adminLevel4 给的是 "Donghuamen"（拼音），都用不了。
   * 所以主要靠描述串抠——但描述串里往往只有门牌所在的那条胡同（"智德北巷"），
   * 没有街道办名，那就返回空串，卡片少一行，不编造。
   */
  private static buildStreet(comp: site.AddressComponent | undefined, desc: string): string {
    if (comp !== undefined) {
      const second: string = comp.subLocality2 ?? ''
      if (hasCjk(second)) {
        return second
      }
      const hoods: Array<string> | undefined = comp.neighborhoods
      if (hoods !== undefined && hoods.length > 0 && hasCjk(hoods[0])) {
        return hoods[0]
      }
    }
    const m: RegExpExecArray | null = STREET_IN_DESC.exec(desc.replace(STRIP_TO_DISTRICT, ' '))
    if (m === null) {
      return ''
    }
    // 抠出来的可能还带着区名前缀（"东城区东华门街道"），剥掉再返回
    return m[0].replace(/^[\s\S]*?(?:新区|区|县|旗)/, '')
  }

  /** 道路 + 门牌：streetName 与 streetNumber 拼起来，只有其一时显示其一 */
  private static buildRoad(comp: site.AddressComponent | undefined): string {
    if (comp === undefined) {
      return ''
    }
    const sn: site.StreetNumber | undefined = comp.streetNumber
    if (sn === undefined) {
      return ''
    }
    const name: string = sn.streetName ?? ''
    const num: string = sn.streetNumber ?? ''
    if (name !== '' && num !== '') {
      return name + ' ' + num
    }
    return name !== '' ? name : num
  }
}

/** 全局单例 */
export const placeSearchService: PlaceSearchService = new PlaceSearchService()
