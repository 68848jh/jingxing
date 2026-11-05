/**
 * 京行地图 - 标记点信息卡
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
 * 编辑/删除入口仅管理员且仅用户添加的点位（kind=CUSTOM）可见。
 */

import {
  COLOR_BORDER_TEXT,
  COLOR_CAMERA_INNER_PERMIT,
  COLOR_CAMERA_OUTER_PERMIT,
  COLOR_CAMERA_PEAK_HOURS,
  COLOR_CAMERA_STOPPED,
  COLOR_CARD_BACKGROUND,
  COLOR_SCRIM_LIGHT,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_SUCCESS,
  COLOR_STATUS_WARNING,
  COLOR_BUTTON_BACKGROUND,
  COLOR_ACCENT,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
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
  isRegionHint,
  MapMarkerData,
  MarkerKind,
  markerKindLabel
} from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import { image } from '@kit.ImageKit'

/** 执法属性标签的配色（与地图图标 A/B/D 主色一致） */
function enforcementChipColor(type: EnforcementType): string {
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
function statusChipColor(status: CameraPointStatus): string {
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

/** 时间戳 → "2022/2/16 23:52:54"（月日不补零，时分秒补零，分享卡头行格式） */
function formatTimeWithSeconds(ts: number): string {
  const d: Date = new Date(ts)
  const h: string = d.getHours() < 10 ? '0' + d.getHours() : '' + d.getHours()
  const m: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : '' + d.getMinutes()
  const s: string = d.getSeconds() < 10 ? '0' + d.getSeconds() : '' + d.getSeconds()
  return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate() + ' ' + h + ':' + m + ':' + s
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
   * 是否为管理员模式（父页面按角色传入，控制编辑/删除入口可见性）。
   *
   * 【必须 @Prop】理由同 compact/placeOnly：纯展示开关，不能只在创建时定死。
   */
  @Prop adminMode: boolean = false

  /** 编辑当前标记点（仅 adminMode 为 true 时可见） */
  onEdit: () => void = () => {}

  /** 删除当前标记点（仅 adminMode 为 true 时可见） */
  onDelete: () => void = () => {}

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
   * 实景图缩略图（已缩到 480px 以内）。父组件解码后传入，undefined 表示没图。
   *
   * 【为什么用普通属性而不是 @Prop】PixelMap 是 native 对象句柄，@Prop 会对传入值
   * 做深拷贝，拷出来是个空壳——实测按钮判空能过，但 Image 拿到后不建节点，
   * dumpLayout 里连 Image 节点都不存在。普通属性拿同一个引用，Image 才画得出来。
   */
  shotPixel: image.PixelMap | undefined = undefined

  /**
   * 实景图版本号。普通属性不会触发重建，靠这个 @Prop 数字变化把新图刷上去。
   * 每次上传/删除都 +1（不能只靠 shotPixel 引用变，引用变了但版本没变同样不刷新）。
   */
  @Prop @Watch('onShotVersionChange') shotVersion: number = 0

  /**
   * 卡片内真正喂给 Image 的缩略图。
   *
   * 【为什么绕一层】@Prop shotVersion 变化只保证 build 重跑，但 shotPixel 是普通
   * 属性，build 重跑时读到的还是创建那一刻的旧引用（父组件换图时卡片没重建）。
   * 这里在版本号回调里把新引用搬进 @State，Image 才拿到新图。
   */
  @State shotImage: image.PixelMap | undefined = undefined

  private onShotVersionChange(): void {
    // 用 setTimeOut 推到下一轮事件循环：@Watch 回调触发的那一刻，父组件刚写进来的
    // shotPixel 还没同步到这个组件实例（实测直接读会读到上一张，甚至 undefined），
    // 延后一拍再读，拿到的才是新引用。
    setTimeout(() => {
      this.shotImage = this.shotPixel
    }, 0)
  }

  /** 首次创建时 @Watch 不触发，补一次初始同步 */
  aboutToAppear(): void {
    this.shotImage = this.shotPixel
  }

  /** 上传/更新实景图（仅管理员） */
  onUploadShot: () => void = () => {}

  /** 删除实景图（仅管理员） */
  onRemoveShot: () => void = () => {}

  /** 点缩略图看全屏大图（所有用户） */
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
      // 标题行：名称 + 关闭按钮
      Row() {
        Text(this.cardTitle())
          .fontSize(TEXT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor(COLOR_TEXT_PRIMARY)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text('✕')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .padding({ left: 10, right: 2, top: 4, bottom: 4 })
          .onClick(() => {
            this.onClose()
          })
      }
      .width('100%')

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
      //   摄像头点位 —— 看实景 / 管理员上传。
      //       用户点摄像头是"看看这里拍什么、限什么"，看完就关，所以不给路线/导航
      //       （把摄像头当目的地导航没有意义）。普通人只有一个动作：点实景图看大图。
      //       补照片（上传/更新/删除）是管理员职责——实景图代表这根杆子的客观状态，
      //       人人都能改就失去了参考价值，所以入口仅管理员可见。
      //
      //   底图地标 —— 路线 + 收藏。
      //       本软件的核心用途就是"查沿途摄像头、规划躲避路线"，
      //       点任意一个地点都该能规划出路线（规划面板会比对途经摄像头）。
      //       导航交给花瓣地图，不是这里的主动作，去掉。
      //
      //   自定义标记 / 短信标注 —— 路线 + 导航。
      //       这些是用户自己标的点，导航到它脚下是有意义的。
      if (this.data.kind === MarkerKind.CAMERA && this.adminMode) {
        Row({ space: 10 }) {
          Text(this.shotImage !== undefined ? '更新实景' : '上传实景')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_ACCENT)
            .fontWeight(FontWeight.Medium)
            .padding({ top: 7, bottom: 7 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.onUploadShot()
            })

          // 删除只在有图时出现，避免"空卡片还挂着删除"的困惑
          if (this.shotImage !== undefined) {
            Text('删除图片')
              .fontSize(TEXT_BUTTON)
              .fontColor(COLOR_STATUS_ERROR)
              .fontWeight(FontWeight.Medium)
              .padding({ top: 7, bottom: 7 })
              .backgroundColor(COLOR_BUTTON_BACKGROUND)
              .borderRadius(SIZE_BUTTON_RADIUS)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .onClick(() => {
                this.onRemoveShot()
              })
          }
        }
        .width('100%')
        .margin({ top: 12 })
      }

      if (this.data.kind !== MarkerKind.CAMERA) {
        if (this.placeOnly) {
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
              .onClick(() => {
                this.onNavigate()
              })
          }
          .width('100%')
          .margin({ top: 12 })
        }
      }

      // 管理员操作：编辑 / 删除。仅限已保存的用户点位（非 compact 精简卡且 kind=CUSTOM）；
      // POI/长按/搜索结果卡是临时展示，不是已保存标记，不提供管理入口
      if (this.adminMode && !this.compact && !this.placeOnly && this.data.kind === MarkerKind.CUSTOM) {
        Row() {
          Text('编辑标记')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_ACCENT)
            .padding({ left: 16, right: 16, top: 7, bottom: 7 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .onClick(() => {
              this.onEdit()
            })

          Text('删除标记')
            .fontSize(TEXT_BUTTON)
            .fontColor(COLOR_STATUS_ERROR)
            .padding({ left: 16, right: 16, top: 7, bottom: 7 })
            .backgroundColor(COLOR_BUTTON_BACKGROUND)
            .borderRadius(SIZE_BUTTON_RADIUS)
            .margin({ left: 10 })
            .onClick(() => {
              this.onDelete()
            })

          Blank()
        }
        .width('100%')
        .margin({ top: 12 })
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

  /** 摄像头点位卡：参考社区违章点位分享卡格式 */
  @Builder
  CameraCardBody() {
    // 头行：点位名称 [方向]---更新时间（方向来源未提供时如实省略）
    Text(this.cameraHeaderLine())
      .fontSize(TEXT_CAPTION_SMALL)
      .fontColor(COLOR_TEXT_SECONDARY)
      .width('100%')
      .margin({ top: 8 })

    // 执法属性标签（如【六环内进京证】，可多标签并存）
    if (this.data.enforcementTypes !== undefined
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

    // 固定说明（与参考卡一致）
    Text('注：更新时间系首次添加的时间，为了更具参考价值，下方违章图片如在后期有更清晰的会随时更换，所以会出现违章截图日期晚于更新日期的情况，并非未卜先知。')
      .fontSize(TEXT_CAPTION_SMALL - 1)
      .fontColor(COLOR_TEXT_MUTED)
      .width('100%')
      .margin({ top: 6 })

    // D 类点位提示：区域通行要求，不代表该位置一定存在实际摄像头执法
    if (isRegionHint(this.data)) {
      Text('该区域办理六环外进京证即可通行（区域通行提示，不代表该位置存在实际摄像头执法）')
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_CAMERA_OUTER_PERMIT)
        .margin({ top: 8 })
        .width('100%')
    }

    // "信息/内容"两列表格
    Column() {
      Row() {
        Text('信息')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .width(76)

        Text('内容')
          .fontSize(TEXT_CAPTION_SMALL)
          .fontColor(COLOR_TEXT_MUTED)
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 8, bottom: 2 })

      this.InfoRow('点位名称', this.data.title)
      this.InfoRow('执法属性', this.enforcementText())
      this.InfoRow('当前状态', this.statusText())
      this.InfoRow('信息来源', this.data.sourceLabel !== ''
        ? this.data.sourceLabel : '待录入【支持上传违章图片】')
      this.InfoRow('最后核实', this.data.updatedAt > 0
        ? formatVerifyTime(this.data.updatedAt) : '待录入')
    }
    .width('100%')
  }

  /**
   * 摄像头实景图区块。
   *
   * 没图：不渲染任何东西（不留空位占高度）。
   * 有图：显示缩略图，点击进全屏看大图（这是卡片里主要的"看"的入口）。
   *
   * 【为什么由父组件传 PixelMap 而不是直接传沙箱路径】实测 Image 传
   * file:///data/storage/el2/base/... 这类沙箱绝对路径时 backgroundImage 是
   * "empty source"，图完全不显示。Image 组件只认 media 库 uri 或资源引用，
   * 应用沙箱文件必须先解成 PixelMap。父组件用 CameraShotService.loadThumbnail
   * 解码（顺带缩到 480px 以内），这里只负责画。
   */
  @Builder
  CameraShotBlock() {
    if (this.shotImage !== undefined) {
      Column() {
        // 缩略图就是"看实景"的入口：点一下弹全屏大图。
        // 卡片里塞不下原图细节（杆子上到底几个镜头、朝哪边），必须能放大看。
        Stack({ alignContent: Alignment.BottomEnd }) {
          Image(this.shotImage)
            .width('100%')
            .height(140)
            .objectFit(ImageFit.Cover)
            .borderRadius(SIZE_BUTTON_RADIUS)

          // 右下角提示可放大：不给提示的话，用户不会想到缩略图能点
          Text('查看大图')
            .fontSize(TEXT_CAPTION_SMALL - 2)
            .fontColor(Color.White)
            .padding({ left: 7, right: 7, top: 3, bottom: 3 })
            .backgroundColor(COLOR_SCRIM_LIGHT)
            .borderRadius(4)
            .margin({ right: 6, bottom: 6 })
        }
        .width('100%')
        .onClick(() => {
          this.onOpenShot()
        })

        Text(this.adminMode ? '实景图 · 管理员可更新' : '实景图 · 点击查看大图')
          .fontSize(TEXT_CAPTION_SMALL - 1)
          .fontColor(COLOR_TEXT_MUTED)
          .margin({ top: 4 })
          .width('100%')
      }
      .width('100%')
      .margin({ top: 10 })
    }
  }

  /** 表格行：标签列固定宽 + 内容列自适应 */
  @Builder
  InfoRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_MUTED)
        .width(76)

      Text(value)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(COLOR_TEXT_PRIMARY)
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .margin({ top: 6 })
  }

  /** 普通标记卡：类型、核实状态、描述、来源、坐标、最后核实的默认内容 */
  @Builder
  DefaultCardBody() {
    // 类型 + 可信度标识（独立核实状态）+ 点位执法状态徽标
    Row() {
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
      Text('该区域办理六环外进京证即可通行（区域通行提示，不代表该位置存在实际摄像头执法）')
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

  /** 分享卡头行："点位名称 [方向]---更新时间：…"（方向未知如实省略，时间未知待录入）
   *  数据文件的 title 本身就可能已含方向（如"梨园路与梨园北街交口北 北向南"），
   *  此时不再追加，避免出现"…北向南 北向南"。 */
  private cameraHeaderLine(): string {
    const dir: string = this.appendDirection()
    const time: string = this.data.updatedAt > 0
      ? formatTimeWithSeconds(this.data.updatedAt) : '待录入'
    return this.data.title + dir + '---更新时间：' + time
  }

  /** 需要额外拼出的方向文本；title 里已包含同一方向时返回空串 */
  private appendDirection(): string {
    const d: string | undefined = this.data.captureDirection
    if (d === undefined || d === '') {
      return ''
    }
    if (this.data.title.indexOf(d) >= 0) {
      return ''
    }
    return ' ' + d
  }

  /** 执法属性行：多标签用" + "连接；未提供如实显示"待录入" */
  private enforcementText(): string {
    const types: EnforcementType[] | undefined = this.data.enforcementTypes
    if (types === undefined || types.length === 0) {
      return '待录入'
    }
    let text: string = ''
    for (let i: number = 0; i < types.length; i++) {
      text += (i > 0 ? ' + ' : '') + enforcementTypeLabel(types[i])
    }
    return text
  }

  /** 当前状态行：核实状态（+执法状态，如"已核实 · 在拍"） */
  private statusText(): string {
    let text: string = this.data.verifyStatus === VerifyStatus.VERIFIED ? '已核实' : '待核实'
    if (this.data.pointStatus !== undefined) {
      text += ' · ' + cameraPointStatusLabel(this.data.pointStatus)
    }
    return text
  }
}
