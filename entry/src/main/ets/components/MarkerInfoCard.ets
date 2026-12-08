/**
 * 京行 - 标记点信息卡
 *
 * 点击地图标记后在地图底部弹出，按点位类型分三种呈现：
 *   - 摄像头点位（CAMERA）：参考社区违章点位分享卡格式——
 *     头行"点位名称 [方向]---更新时间" + 执法属性标签 + 固定说明注 +
 *     "信息/内容"两列表格（点位名称、执法属性、当前状态、信息来源、最后核实）；
 *     来源未提供的字段如实显示"待录入"，不编造；
 *   - 普通标记（自定义点位、短信解析标注）：类型、核实状态、描述、来源、
 *     坐标、最后核实的默认内容；
 *   - 搜索结果卡（compact，由父页面按结果来源指定）：只展示名称、地址、
 *     来源与坐标的默认精简内容——地点/地标检索结果没有核实状态、执法属性
 *     这些字段，不渲染相关徽标，不能冒充已核实点位。
 * 数据由父页面传入（@Prop 深拷贝），关闭由父页面控制；
 * 点位订正已移到云端后台，这张卡只做展示与查看，不提供任何编辑入口。
 */

import {
  COLOR_BORDER_TEXT,
  COLOR_CAMERA_INNER_PERMIT,
  COLOR_CAMERA_OUTER_PERMIT,
  COLOR_CAMERA_PEAK_HOURS,
  COLOR_CAMERA_STOPPED,
  COLOR_CARD_BACKGROUND,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING,
  COLOR_BUTTON_BACKGROUND,
  COLOR_ACCENT,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_ON_COLOR,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  TEXT_BODY,
  TEXT_BUTTON,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'
import {
  CameraPointStatus,
  cameraPointStatusLabel,
  CoordSystem,
  EnforcementType,
  enforcementTypeLabel,
  isRecentlyAdded,
  isRegionHint,
  MapMarkerData,
  MarkerKind,
  markerKindLabel
} from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'

/** 执法属性标签的配色（与地图图标 A/B/D 主色一致） */
function enforcementChipColor(type: EnforcementType): ResourceColor {
  switch (type) {
    case EnforcementType.INNER_PERMIT:
      return COLOR_CAMERA_INNER_PERMIT
    case EnforcementType.OUTER_PERMIT:
      return COLOR_CAMERA_OUTER_PERMIT
    case EnforcementType.PEAK_HOURS:
      return COLOR_CAMERA_PEAK_HOURS
    default:
      return COLOR_TEXT_SECONDARY
  }
}

/** 点位执法状态徽标的配色 */
function statusChipColor(status: CameraPointStatus): ResourceColor {
  switch (status) {
    case CameraPointStatus.ACTIVE:
      return COLOR_STATUS_SUCCESS
    case CameraPointStatus.INACTIVE:
      return COLOR_CAMERA_STOPPED
    case CameraPointStatus.UNCERTAIN:
      return COLOR_STATUS_WARNING
    default:
      return COLOR_TEXT_SECONDARY
  }
}

/** 时间戳 → "2026/10/23 14:08"（月日不补零，时分补零） */
function formatVerifyTime(ts: number): string {
  const d: Date = new Date(ts)
  const h: string = d.getHours() < 10 ? '0' + d.getHours() : '' + d.getHours()
  const m: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : '' + d.getMinutes()
  return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate() + ' ' + h + ':' + m
}

/**
 * 时间戳 → "2026-11-10"（只到日，月日补零）。
 *
 * 【为什么不显示时分秒】点位记录时间是数据来源给出的日期，精度本来就到天。
 * 补上 00:00:00 反而像"精确核实到这一秒"，比不写更容易让人误解。
 */
function formatDateOnly(ts: number): string {
  const d: Date = new Date(ts)
  const month: number = d.getMonth() + 1
  const mo: string = month < 10 ? '0' + month : '' + month
  const dayNum: number = d.getDate()
  const day: string = dayNum < 10 ? '0' + dayNum : '' + dayNum
  return d.getFullYear() + '-' + mo + '-' + day
}

/**
 * 距离（米）→ 口语化文案，与主流地图一致：
 *   小于 1km 按整数米（<10 米就说「就在附近」，避免"0 米"这种没信息量的读数）
 *   1~10km 一位小数
 *   10km 以上取整
 */
export function formatDistance(meters: number): string {
  if (meters < 10) {
    return '就在附近'
  }
  if (meters < 1000) {
    return Math.round(meters) + ' 米'
  }
  const km: number = meters / 1000
  return km < 10 ? km.toFixed(1) + ' 公里' : Math.round(km) + ' 公里'
}

/**
 * 两个底图坐标之间的球面距离（米），Haversine 公式。
 *
 * 【为什么不用 site 的算路接口】这里只需要"当前位置到该地点多远"这一个数，
 * 算路是网络请求且会带出驾车绕行距离，与地图上的直线标距不一致。
 * 底图坐标已是 GCJ02 同一坐标系，直接代入即可。
 */
export function haversineMeters(lat1: number, lon1: number, lat2: number, lon2: number): number {
  const R: number = 6371000
  const toRad: (d: number) => number = (d: number): number => d * Math.PI / 180
  const dLat: number = toRad(lat2 - lat1)
  const dLon: number = toRad(lon2 - lon1)
  const a: number = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLon / 2) * Math.sin(dLon / 2)
  return 2 * R * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))
}

@Component
export struct MarkerInfoCard {
  @Prop data: MapMarkerData = {
    id: '',
    title: '',
    subtitle: '',
    position: { latitude: 0, longitude: 0, coord: CoordSystem.GCJ02 },
    kind: MarkerKind.CAMERA,
    verifyStatus: VerifyStatus.PENDING,
    description: '',
    sourceLabel: '',
    updatedAt: 0
  }

  /** 关闭信息卡 */
  onClose: () => void = () => {}

  /** 导航到当前点位（拉起花瓣地图，起点默认当前位置） */
  onNavigate: () => void = () => {}

  /** 应用内路线规划（Map Kit navi 路径规划 + 途经拍摄点比对） */
  onPlanRoute: () => void = () => {}

  /**
   * 反馈点位问题（位置错了 / 属性不符 / 已拆除）。
   *
   * 【为什么是小字链接而不是按钮】这张卡的按钮行已经有路线 / 导航 / 收藏，
   * 用户来这儿是看点位的，不是来反馈的；反馈加成第四个按钮会稀释主操作。
   */
  onFeedback: () => void = () => {}

  /**
   * 打开当前点位的评论列表。
   *
   * 【为什么与实景图无关】评论回答的是"这个点位现在什么情况"，
   * 有没有照片都能说。实景图由运营维护，绝大多数点位一开始就没图，
   * 若评论要等有图才开放，九成点位永远没有评论入口。
   */
  onOpenComments: () => void = () => {}

  /** 当前点位的评论条数。0 表示还没有评论（或还没加载到） */
  @Prop commentCount: number = 0

  /** 评论功能是否启用（远程配置可关闭） */
  @Prop commentEnabled: boolean = true

  /**
   * 搜索结果精简模式：只显示名称、地址、来源与坐标（父页面按结果来源指定）。
   *
   * 【必须 @Prop】普通属性只在组件创建时取一次值。父页面切换点位时如果
   * 走的是"改 selectedMarker"而不是先销毁这张卡，普通属性不会跟着变——
   * 实测点完底图 POI 再长按地图，卡片仍带着上一个点位的"路线/导航"按钮。
   */
  @Prop compact: boolean = false

  /**
   * 仅展示地图底图要素（底图 POI、长按选点）。
   *
   * 与开发卡片（本应用点位）的区别：
   *   - 不显示核实状态徽标：底图要素没有"已核实/待核实"这个概念，
   *     硬套一个徽标会让人以为它和点位库里的摄像头是同一类数据；
   *   - 不显示"路线 / 导航"按钮：底图要素是查看看，不是导航目的地；
   *   - 不显示执法属性、点位状态等业务字段：底图给不了，也不该编。
   * 只保留名称、地址、坐标三样地图自己就有的信息。
   *
   * 【必须 @Prop】理由同 compact：这个开关决定底部"路线/导航"按钮和核实徽标
   * 是否渲染，一旦不跟随父页面变化，就会出现"底图要素却带着导航按钮"。
   */
  @Prop placeOnly: boolean = false

  /**
   * 底图要素的地址（仅 placeOnly 时有意义；底图未提供时为空串，不显示该行）。
   *
   * 【必须 @Prop，不能是普通属性】地址是异步反查回来的：卡片先按"无地址"弹出，
   * 网络回来后才把串写进父组件的 @State。普通属性只在组件创建时取一次值，
   * 父组件这次并没有重建卡片（selectedMarker 没变），于是新地址永远不显示——
   * 实测 dumpLayout 里坐标行在、地址行始终缺席，而日志里 reverseGeocode 明明成功。
   */
  @Prop placeAddress: string = ''

  /** 地区（市 + 区），如「北京市 东城区」；底图要素专用，空串不渲染该行 */
  @Prop placeRegion: string = ''

  /** 街道/乡镇，如「东华门街道」；空串不渲染该行 */
  @Prop placeStreet: string = ''

  /** 道路名 + 门牌，如「东华门大街 12号」；空串不渲染该行 */
  @Prop placeRoad: string = ''

  /**
   * 与本机当前位置的直线距离（米）。
   * 负数表示"还不知道当前位置"——此时整行不渲染，绝不用 0 或"未知"充数。
   */
  @Prop placeDistanceM: number = -1

  /** 是否已收藏当前底图地点（父页面查 FavoriteService 后传入） */
  @Prop placeFavorite: boolean = false

  /** 收藏/取消收藏当前底图地点 */
  onToggleFavorite: () => void = () => {}

  /**
   * 路线选点模式：路线面板打开时长按地图/点底图要素，卡片从
   * "路线/收藏"切换成「设为起点/终点/途经点/避让点」四个路线角色动作。
   *
   * 【必须 @Prop】面板开合决定按钮组形态，普通属性只在创建时取一次值，
   * 卡片未重建时（selectedMarker 没变）不会跟随面板状态刷新。
   */
  @Prop routePickMode: boolean = false

  /** 路线选点卡：长按位置设为起点（起点优先级里属于"用户手改起点"） */
  onSetRouteOrigin: () => void = () => {}

  /** 路线选点卡：长按位置设为终点（包装成虚拟终点标记重规划） */
  onSetRouteDestination: () => void = () => {}

  /** 路线选点卡：长按位置添加为途经点（navi 固定途经点，按添加顺序经过） */
  onAddRouteViaWaypoint: () => void = () => {}

  /** 路线选点卡：长按位置添加为避让点（规划时绕开，不占 navi 途经点名额） */
  onAddRouteAvoidPoint: () => void = () => {}

  /**
   * 该点位是否已有实景图。父组件查 CameraShotService 后传入。
   *
   * 【为什么是布尔而不是 PixelMap】卡片里已经不显示缩略图了，只用一个按钮
   * 判断显隐。为了一次 true/false 去解码一张 480px 的图（约 700KB 内存 +
   * 几十毫秒）纯属浪费。
   *
   * 顺带解决了原来那套绕行：PixelMap 是 native 句柄，@Prop 深拷贝会拷成空壳，
   * 所以以前只能用"普通属性 + 版本号 @Watch + setTimeout 搬运"才刷得动。
   * 换成布尔值后 @Prop 直接生效，这些坑一个都不存在了。
   */
  @Prop hasShot: boolean = false

  /** 打开全屏实景图 */
  onOpenShot: () => void = () => {}

  /**
   * 卡片标题。
   *
   * 底图 POI 的 name 有时是 SDK 内部代号而不是人话——实测点地图上的交通事件图标，
   * name 直接返回 "TrafficIncidentPoi"，原样显示等于把枚举值糊到用户脸上。
   * 这类纯 ASCII 标识符（无中文、无空格）一律判为"不是给用户看的名字"，换成
   * 「地图地点」。
   *
   * 【不用地址兜底当标题】地址是异步反查回来的，拿它当标题会让标题先显示
   * 「地图地点」、一两秒后突然跳成街道名，比一直显示「地图地点」更糟。
   */
  private cardTitle(): string {
    const raw: string = this.data.title
    if (raw === '') {
      return this.placeOnly ? '地图地点' : raw
    }
    // 纯字母数字下划线 → SDK 内部代号（中文名、正常路名一定含非 ASCII 字符）
    const isCode: boolean = /^[A-Za-z][A-Za-z0-9_]*$/.test(raw)
    return isCode ? '地图地点' : raw
  }

  build() {
    Column() {
      // 摄像头卡的标题行（名称 + 方向 + 状态 + ✕）在 CameraCardBody 里画，
      // 外层不再重复画标题，否则名称会出现两次。
      if (!this.isCameraCard()) {
        Row() {
          Text(this.cardTitle())
            .fontSize(TEXT_BODY)
            .fontWeight(FontWeight.Medium)
            .fontColor(COLOR_TEXT_PRIMARY)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          Text('✕')
            .fontSize(SIZE_ICON)
            .fontColor(COLOR_TEXT_MUTED)
            .width(SIZE_ICON_TOUCH)
            .height(SIZE_ICON_TOUCH)
            .textAlign(TextAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
            .onClick(() => {
              this.onClose()
            })
        }
        .width('100%')
      }

      if (this.placeOnly) {
        this.PlaceBody()
      } else if (this.compact) {
        this.CompactBody()
      } else if (this.data.kind === MarkerKind.CAMERA) {
        this.CameraCardBody()
        this.CameraShotBlock()
      } else {
        this.DefaultCardBody()
      }

      // 底部操作。按"这张卡是干什么用的"分三种：
      //
      //   摄像头点位 —— 只看实景。
      //       用户点摄像头是"看看这里拍什么、限什么"，看完就关，所以不给路线/导航
      //       （把摄像头当目的地导航没有意义）。唯一动作是点实景图看大图；
      //       补照片由后台维护，实景图代表这根杆子的客观状态，不能让人人改。
      //
      //   底图地标 —— 路线 + 收藏。
      //       本软件的核心用途就是"查沿途摄像头、规划躲避路线"，
      //       点任意一个地点都该能规划出路线（规划面板会比对途经摄像头）。
      //       导航交给花瓣地图，不是这里的主动作，去掉。
      //
      //   自定义标记 —— 路线 + 导航。
      //       收藏地点等自定义点，导航到它脚下是有意义的。
      if (this.data.kind !== MarkerKind.CAMERA) {
        if (this.routePickMode && this.placeOnly) {
          // 路线选点卡：2×2 角色动作。四个动作都是"把这个位置放进当前路线"，
          // 只不过角色不同：起点/终点是端点，途经点要经过，避让点要躲开。
          // 按钮文案直说角色（"设为起点"），不搞图标隐喻——选错了角色的代价
          // 是整条线重算，宁可文案长一点也不能让人猜。
          Column({ space: 10 }) {
            Row({ space: 10 }) {
              Text('设为起点')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_ACCENT)
                .fontWeight(FontWeight.Medium)
                .padding({ top: 7, bottom: 7 })
                .backgroundColor(COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                .onClick(() => {
                  this.onSetRouteOrigin()
                })

              Text('设为终点')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_ACCENT)
                .fontWeight(FontWeight.Medium)
                .padding({ top: 7, bottom: 7 })
                .backgroundColor(COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                .onClick(() => {
                  this.onSetRouteDestination()
                })
            }
            .width('100%')

            Row({ space: 10 }) {
              Text('设为途经点')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_ACCENT)
                .fontWeight(FontWeight.Medium)
                .padding({ top: 7, bottom: 7 })
                .backgroundColor(COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                .onClick(() => {
                  this.onAddRouteViaWaypoint()
                })

              Text('设为避让点')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_ACCENT)
                .fontWeight(FontWeight.Medium)
                .padding({ top: 7, bottom: 7 })
                .backgroundColor(COLOR_BUTTON_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                .onClick(() => {
                  this.onAddRouteAvoidPoint()
                })
            }
            .width('100%')
          }
          .width('100%')
          .margin({ top: 12 })
        } else if (this.placeOnly) {
          Row({ space: 10 }) {
            Text('路线')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_ACCENT)
              .fontWeight(FontWeight.Medium)
              .padding({ top: 7, bottom: 7 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => {
                this.onPlanRoute()
              })

            // 收藏：已收藏时文案变「已收藏」、颜色转实心强调，再点即取消
            Text(this.placeFavorite ? '已收藏' : '收藏')
              .fontSize(TEXT_BUTTON)
              .fontColor(this.placeFavorite ? COLOR_TEXT_PRIMARY : COLOR_ACCENT)
              .fontWeight(FontWeight.Medium)
              .padding({ top: 7, bottom: 7 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => {
                this.onToggleFavorite()
              })
          }
          .width('100%')
          .margin({ top: 12 })
        } else if (this.compact) {
          // 搜索结果卡：不是已保存点位，没有稳定的 bizId 可收藏，只给路线
          Text('路线')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_ACCENT)
            .fontWeight(FontWeight.Medium)
            .padding({ top: 7, bottom: 7 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 12 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
            .onClick(() => {
              this.onPlanRoute()
            })
        } else {
          Row({ space: 10 }) {
            Text('路线')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_ACCENT)
              .fontWeight(FontWeight.Medium)
              .padding({ top: 7, bottom: 7 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => {
                this.onPlanRoute()
              })

            Text('导航')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_ACCENT)
              .fontWeight(FontWeight.Medium)
              .padding({ top: 7, bottom: 7 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => {
                this.onNavigate()
              })
          }
          .width('100%')
          .margin({ top: 12 })
        }
      }

      // 底部两个轻量入口：评论 + 反馈。
      //
      // 【评论为什么不用按钮】这张卡的主操作是"看这个点位"，评论是"看别人怎么说"，
      // 属于次级动作。做成小字链接既不抢视线，也不会让卡片按钮行变成四个按钮。
      //
      // 【评论只对有稳定键的点位开放】底图 POI、长按选点没有 pointKey，
      // 评论存了也没人能看到第二次，直接不给入口。
      if (this.data.kind === MarkerKind.CAMERA && !this.routePickMode) {
        Row({ space: 16 }) {
          if (this.commentEnabled && this.data.pointKey !== undefined && this.data.pointKey !== '') {
            Text(this.commentLabel())
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(this.commentCount > 0 ? COLOR_ACCENT : COLOR_TEXT_SECONDARY)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => {
                this.onOpenComments()
              })
          }

          Text('信息有误？反馈')
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(COLOR_TEXT_MUTED)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
            .onClick(() => {
              this.onFeedback()
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .padding({ top: 10, bottom: 2 })
      }
    }
    .width('86%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .opacity(0.96)
  }

  /**
   * 底图地标卡：按主流地图的默认地标卡信息铺开——距离、地区、街道、地址、坐标。
   *
   * 信息排布（自上而下）：
   *   距离 · 地区          ← 一行元信息，最常看的两个数放最上面
   *   完整地址              ← 逆地理编码的 addressDescription
   *   街道 / 地区明细        ← 只在和上面不重复时补一行，避免"东城区"重复出现
   *   坐标                  ← 兜底，也是最不重要的，放最后、用最淡的色
   *
   * 不加"待核实/来源：地图底图"这类自研标签：底图要素本来就只是
   * "图上写着这里叫什么"，套一层核实状态会让人以为它进了点位库。
   */
  @Builder
  PlaceBody() {
    // 第一行：距离 · 地区。两者都可能缺，缺谁就只显示另一个；都缺整行不出现
    if (this.placeDistanceM >= 0 || this.placeRegion !== '') {
      Row({ space: 8 }) {
        if (this.placeDistanceM >= 0) {
          Text(formatDistance(this.placeDistanceM))
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_ACCENT)
            .fontWeight(FontWeight.Medium)
        }
        if (this.placeDistanceM >= 0 && this.placeRegion !== '') {
          Text('·')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
        }
        if (this.placeRegion !== '') {
          Text(this.placeRegion)
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_SECONDARY)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .margin({ top: 6 })
    }

    if (this.placeAddress !== '') {
      Text(this.placeAddress)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
        .margin({ top: 8 })
    }

    // 街道/道路：地址串里通常已包含，只在它带来新信息时才补这一行
    if (this.placeExtraLine() !== '') {
      Text(this.placeExtraLine())
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
        .margin({ top: 6 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }

    Text(this.data.position.latitude.toFixed(5) + ', ' + this.data.position.longitude.toFixed(5))
      .fontSize(TEXT_CAPTION_SMALL - 1)
      .fontColor(COLOR_TEXT_MUTED)
      .width('100%')
      .margin({ top: 6 })
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
  }

  /**
   * 街道 / 道路补充行。
   *
   * 去重规则：地址串里已经出现过的就不再重复。但地址串是
   * addressDescription 原样（"7号 灯笼库胡同, Donghuamen, ..."），
   * 语序和 road（"灯笼库胡同 7号"）不一样，字符串包含判断会漏掉，
   * 所以再按"道路名"单独比一次：路名已在地址里就不再单列这条路。
   * 两段都有且都是新信息就用「·」连起来；都没有返回空串（调用方据此不渲染）。
   */
  private placeExtraLine(): string {
    const parts: Array<string> = []
    if (this.placeStreet !== '' && this.placeAddress.indexOf(this.placeStreet) < 0) {
      parts.push(this.placeStreet)
    }
    if (this.placeRoad !== '' && !this.addressMentionsRoad()) {
      parts.push(this.placeRoad)
    }
    return parts.join(' · ')
  }

  /**
   * 地址串里是否已经提到了这条路。
   * 取 road 的路名部分（去掉门牌号），路名在就认为已覆盖——
   * 门牌号出现在地址里而路名没出现的情况实际不存在。
   */
  private addressMentionsRoad(): boolean {
    if (this.placeAddress.indexOf(this.placeRoad) >= 0) {
      return true
    }
    // "灯笼库胡同 7号" → "灯笼库胡同"
    const nameOnly: string = this.placeRoad.split(' ')[0]
    return nameOnly !== '' && this.placeAddress.indexOf(nameOnly) >= 0
  }

  /** 搜索结果卡：默认精简内容（地址、描述、来源、坐标），不带执法类字段 */
  @Builder
  CompactBody() {
    Text(this.data.subtitle)
      .fontSize(TEXT_CAPTION_SMALL - 1)
      .fontColor(COLOR_TEXT_MUTED)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
      .margin({ top: 6 })

    if (this.data.description !== '') {
      Text(this.data.description)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .margin({ top: 8 })
        .width('100%')
    }

    Text('来源：' + this.data.sourceLabel + ' · ' +
      this.data.position.latitude.toFixed(4) + ', ' + this.data.position.longitude.toFixed(4))
      .fontSize(TEXT_CAPTION_SMALL - 1)
      .fontColor(COLOR_TEXT_MUTED)
      .margin({ top: 6 })
      .width('100%')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
  }

  /**
   * 摄像头点位卡。
   *
   * 版式（自上而下）：
   *   标题行「点位名称 抓拍方向 [· 状态]  ✕」  ← 名称自动折行，方向紧跟名称
   *   记录时间：2026-11-10                  ← 独占一行，灰小字，只到日
   *   执法属性标签                          ← 彩色描边 chip
   *   固定说明                              ← 解释记录时间口径
   *   D 类区域提示（仅区域提示点位）
   *
   * 【为什么没有"点位名称/执法属性"明细表】名称已在标题行完整展示，
   * 执法属性上方已有彩色标签，再列一遍是重复信息，只占高度。
   *
   * 【为什么状态挪到名称旁边】停拍/待确认是"这根杆子现在管不管用"的一票否决
   * 信息，埋在表格里最容易漏看。做成名称后的小灰字（· 已停拍）既醒目又不抢戏，
   * 与白色地图图标里那个灰点是同一套语义。管理员点它即可改状态。
   */
  @Builder
  CameraCardBody() {
    // 标题行：名称 + 抓拍方向 + 状态小灰字，✕ 靠右
    Row({ space: 4 }) {
      // 名称与方向包在可换行的 Flex 里：一行放得下就并排，
      // 名字太长时方向自然落到第二行，既不会截断名称，也不会挤成一团。
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Baseline }) {
        Text(this.cardTitle())
          .fontSize(TEXT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor(COLOR_TEXT_PRIMARY)
        // 名称不设 maxLines：路口名动辄十几个字，截断后看不出是哪个路口

        if (this.data.captureDirectionText !== undefined
          && this.data.captureDirectionText !== '') {
          // 字号字重与名称一致，只靠颜色区分主次：
          // 方向是"这根杆子朝哪拍"的核心信息，比名称小一号会被当成附属说明略过。
          Text(this.data.captureDirectionText)
            .fontSize(TEXT_BODY)
            .fontWeight(FontWeight.Medium)
            .fontColor(COLOR_TEXT_SECONDARY)
            .margin({ left: 6 })
        }
        // 状态不再放在标题行：它和"管什么证"是同一层级的信息，
        // 统一挪到下方的标签行与执法类型并排（见 CameraCardBody 的标签区）。
      }
      .layoutWeight(1)

      Text('✕')
        .fontSize(SIZE_ICON)
        .fontColor(COLOR_TEXT_MUTED)
        .width(SIZE_ICON_TOUCH)
        .height(SIZE_ICON_TOUCH)
        .textAlign(TextAlign.Center)
        .alignSelf(ItemAlign.Start)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
        .onClick(() => {
          this.onClose()
        })
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)

    // 记录时间独占一行：名称折行后挤在同一行会变成"名称 北向南 时间：…"混在一起
    if (this.data.updatedAt > 0) {
      Text('记录时间：' + formatDateOnly(this.data.updatedAt))
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .width('100%')
        .margin({ top: 2 })
    }

    // 执法属性标签 + 点位状态并排（如【六环内进京证】【正常执法】）
    //
    // 【为什么状态和类型并排】两者回答的是同一类问题：
    //   "管什么证"（执法属性）和"现在管不管用"（停拍/待确认）都是这根杆子的属性，
    //   放在同一行视觉层级一致，比塞在标题行名称后面更好扫读。
    //   状态标签是纯展示，点击不响应。
    //
    // 【条件要带上状态】有些点位没有执法属性（iconType 4/5，位置待确认），
    //   只判 enforcementTypes 会让它们的状态标签一起消失。
    if ((this.data.enforcementTypes !== undefined
      && this.data.enforcementTypes.length > 0)
      || this.statusBadgeText() !== '') {
      Row() {
        if (this.data.enforcementTypes !== undefined) {
          ForEach(this.data.enforcementTypes, (type: EnforcementType) => {
            Text(enforcementTypeLabel(type))
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(enforcementChipColor(type))
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(4)
              .border({ width: 0.5, color: enforcementChipColor(type) })
              .margin({ right: 6 })
          }, (type: EnforcementType) => type)
        }

        if (this.statusBadgeText() !== '') {
          Text(this.statusBadgeText())
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(this.statusBadgeColor())
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .border({ width: 0.5, color: this.statusBadgeColor() })
            .margin({ right: 6 })
        }
      }
      .width('100%')
      .margin({ top: 8 })
    }

    // 记录时间口径说明：解释"记录时间"是什么、为什么可能和实景图日期不一致。
    // 原句「更新时间系首次添加的时间…并非未卜先知」有两个问题：一是还叫"更新时间"，
    // 与卡片头部的"记录时间"对不上；二是"并非未卜先知"像在辩解，读着别扭。
    // 拆成两句短句：先说清记录时间的含义，再说实景图为何可能更新。
    Text('注：记录时间为首次收录时间；实景图会持续更换，图中日期可能更晚。')
      .fontSize(TEXT_CAPTION_SMALL - 1)
      .fontColor(COLOR_TEXT_MUTED)
      .width('100%')
      .margin({ top: 6 })

    // D 类点位提示：区域通行要求，不代表该位置一定存在实际摄像头执法
    if (isRegionHint(this.data)) {
      Text('办六环外进京证即可通行（区域提示，非执法点位）')
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_CAMERA_OUTER_PERMIT)
        .margin({ top: 8 })
        .width('100%')
    }

    // 不再单列"点位名称 / 执法属性"两行：名称已在标题行完整展示，
    // 执法属性上方已有彩色标签，重复一遍只是占高度。
  }

  /**
   * 摄像头实景图入口。**有图才渲染，无图整块不出现。**
   *
   * 【为什么不做"待补充"占位】实景图由运营在云端后台上传，绝大多数点位一开始
   * 就没图。给每个没图的点位挂一行"待补充"，等于用一条永远兑现不了的承诺
   * 占满卡片，还把下面的评论、反馈入口往下压。没有就干脆不显示，
   * 用户也不会因为看不到一个空壳而困惑。
   *
   * 【为什么用一行按钮而不是缩略图】缩略图 140vp 会占掉卡片近一半高度，
   * 而卡片是底部浮层，用户主要还是在看名称、方向、执法属性。
   * 图的价值在于放大看清杆体和镜头，缩略图这个中间态反而两头不靠。
   * 现在卡片只用一个 hasShot 布尔值判断显隐，不再解码图片。
   */
  @Builder
  CameraShotBlock() {
    if (this.hasShot) {
      Row({ space: 8 }) {
        Text('实景图')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_ACCENT)
          .fontWeight(FontWeight.Medium)
        Blank()
        Text('查看大图')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .margin({ top: 10 })
      .borderRadius(SIZE_BUTTON_RADIUS)
      .backgroundColor(COLOR_BUTTON_BACKGROUND)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
      .onClick(() => {
        this.onOpenShot()
      })
    }
  }

  /** 普通标记卡：类型、核实状态、描述、来源、坐标、最后核实的默认内容 */
  @Builder
  DefaultCardBody() {
    // 类型 + 可信度标识（独立核实状态）+ 点位执法状态徽标
    Row() {
      // 「新增」标识排在最前：它回答的是"这个点我以前没见过"，
      // 比类型/核实状态更该被先看到。判定依据是首次抓取时间，见 isRecentlyAdded。
      if (isRecentlyAdded(this.data.firstSeenAt, Date.now())) {
        Text('新增')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_ON_COLOR)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .borderRadius(4)
          .backgroundColor(COLOR_ACCENT)
          .margin({ right: 8 })
      }

      Text(markerKindLabel(this.data.kind))
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_SECONDARY)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .borderRadius(4)
        .border({ width: 0.5, color: COLOR_BORDER_TEXT })

      Text(this.data.verifyStatus === VerifyStatus.VERIFIED ? '已核实' : '待核实')
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(this.data.verifyStatus === VerifyStatus.VERIFIED
          ? COLOR_STATUS_SUCCESS : COLOR_STATUS_WARNING)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .borderRadius(4)
        .border({
          width: 0.5,
          color: this.data.verifyStatus === VerifyStatus.VERIFIED
            ? COLOR_STATUS_SUCCESS : COLOR_STATUS_WARNING
        })
        .margin({ left: 8 })

      if (this.data.kind === MarkerKind.CAMERA && this.data.pointStatus !== undefined) {
        Text(cameraPointStatusLabel(this.data.pointStatus))
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(statusChipColor(this.data.pointStatus))
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .borderRadius(4)
          .border({ width: 0.5, color: statusChipColor(this.data.pointStatus) })
          .margin({ left: 8 })
      }

      Blank()

      Text(this.data.subtitle)
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_MUTED)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .margin({ top: 8 })

    // 执法属性标签（多标签并存，如 A 类"进京证 + 高峰期"、顺义"高峰期 + 六环外"）
    if (this.data.kind === MarkerKind.CAMERA
      && this.data.enforcementTypes !== undefined
      && this.data.enforcementTypes.length > 0) {
      Row() {
        ForEach(this.data.enforcementTypes, (type: EnforcementType) => {
          Text(enforcementTypeLabel(type))
            .fontSize(TEXT_CAPTION_SMALL - 1)
            .fontColor(enforcementChipColor(type))
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .border({ width: 0.5, color: enforcementChipColor(type) })
            .margin({ right: 6 })
        }, (type: EnforcementType) => type)
      }
      .width('100%')
      .margin({ top: 8 })
    }

    // D 类点位提示：区域通行要求，不代表该位置一定存在实际摄像头执法
    if (isRegionHint(this.data)) {
      Text('办六环外进京证即可通行（区域提示，非执法点位）')
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_CAMERA_OUTER_PERMIT)
        .margin({ top: 8 })
        .width('100%')
    }

    // 点位描述
    if (this.data.description !== '') {
      Text(this.data.description)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_SECONDARY)
        .margin({ top: 8 })
        .width('100%')
    }

    // 来源 + 坐标
    Text('来源：' + this.data.sourceLabel + ' · ' +
      this.data.position.latitude.toFixed(4) + ', ' + this.data.position.longitude.toFixed(4))
      .fontSize(TEXT_CAPTION_SMALL - 1)
      .fontColor(COLOR_TEXT_MUTED)
      .margin({ top: 6 })
      .width('100%')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })

    // 最后核实时间（来源未提供时不显示，不编一个）
    if (this.data.updatedAt > 0) {
      Text('最后核实：' + formatVerifyTime(this.data.updatedAt))
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_MUTED)
        .margin({ top: 4 })
        .width('100%')
    }
  }

  /**
   * 评论入口文案。
   *
   * 有条数就显示「评论 3」，没有就只显示「评论」——不写「评论 0」，
   * 那等于在卡片上告诉用户"这儿没人理"，反而劝退第一个想说话的人。
   */
  private commentLabel(): string {
    return this.commentCount > 0 ? '评论 ' + this.commentCount : '评论'
  }

  /**
   * 是否是摄像头卡（走 CameraCardBody 版式：名称+方向+时间同一行）。
   * 精简卡与底图要素卡不算，它们沿用「标题 + ✕」的通用头。
   */
  private isCameraCard(): boolean {
    return this.data.kind === MarkerKind.CAMERA && !this.compact && !this.placeOnly
  }

  /**
   * 名称后的小灰字状态。
   *
   * 【为什么只对"异常态"出字】正常执法是绝大多数，人人都标一句"· 正常执法"
   * 等于噪声；只有停拍、待确认才值得占一行小字。状态缺失（undefined）同样
   * 不显示——数据源没给，不编一个。
   */
  private statusBadgeText(): string {
    switch (this.data.pointStatus) {
      case CameraPointStatus.INACTIVE:
        return '已停拍'
      case CameraPointStatus.UNCERTAIN:
        return '个例待确认'
      default:
        // 正常执法不显示：它占绝大多数，人人都标一句只是噪声。
        // 状态缺失（undefined）同样不显示——数据源没给，不编一个。
        return ''
    }
  }

  /**
   * 状态小灰字的颜色。
   *
   * 已停拍用真正的灰（地图图标此时也是灰的，语义一致）；个例待确认用警示色——
   * 它既不是"能拍"也不是"不拍"，用灰会让人误以为已经没事了。
   */
  private statusBadgeColor(): ResourceColor {
    if (this.data.pointStatus === CameraPointStatus.UNCERTAIN) {
      return COLOR_STATUS_WARNING
    }
    if (this.data.pointStatus === CameraPointStatus.INACTIVE) {
      return COLOR_TEXT_MUTED
    }
    // 正常执法：绿色表示"这根杆子正在工作"。普通用户看不到这段文字，
    // 所以绿色只在管理员态出现，不会影响普通用户的信息层级。
    return COLOR_STATUS_SUCCESS
  }
}
