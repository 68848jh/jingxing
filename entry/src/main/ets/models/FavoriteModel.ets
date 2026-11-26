/**
 * 京行 - 收藏数据模型
 *
 * 收藏对象分三类：
 *   ROAD    一条真实道路（已废弃：道路页 v1.0.0(5) 下线，此类型仅作历史数据兼容）
 *   CAMERA  一个经过核实的监控点位
 *   PLACE   一个地图底图地点（点 POI 或长按地图选中的临时地点）
 *
 * 注意：模型只是容器，不内置任何示例数据。只有真实数据接入后
 * 才会产生可收藏的对象；在此之前收藏列表保持为空。
 */

import { GeoPoint } from './MapDataSource'

/** 收藏对象类型 */
export enum FavoriteType {
  ROAD = 'road',
  CAMERA = 'camera',
  PLACE = 'place',
  /** 一条规划好的路线（终点 + 结果摘要），收藏后可直接重算 */
  ROUTE = 'route'
}

/**
 * 路线收藏的附加数据。
 *
 * 【为什么单独挂一个字段】路线要能"直接使用"就必须记住终点坐标与坐标系，
 * 光有 title/subtitle 只能展示、不能重算。挂在 FavoriteItem 上而不是另建一套
 * 存储，是为了让收藏页只有一个列表——用户不会想在两个地方找收藏。
 */
export interface RouteFavoritePayload {
  /** 终点纬度 */
  destLat: number
  /** 终点经度 */
  destLng: number
  /** 终点坐标系（'wgs84' / 'gcj02'），重算时要按原样对齐 */
  destCoord: string
  /** 规划结果摘要 */
  summary: string
  distanceMeters: number
  durationSeconds: number
  /**
   * 路线快照的文件名（存在 filesDir/route-snap/ 下）。
   * 有它才能"直接导航"——折线本体太大，塞不进 Preferences。
   */
  snapshot: string
}

/** 收藏项 */
export interface FavoriteItem {
  /** 唯一标识，建议使用 类型:业务id，例如 road:bj-changan-01 */
  id: string
  type: FavoriteType
  /** 展示名称 */
  title: string
  /** 补充说明，例如所属区域或路段 */
  subtitle: string
  /** 收藏时间戳（毫秒） */
  createdAt: number
  /**
   * 收藏点位置（可选）。
   *
   * 【为什么是可选】早期版本（管理员模式上线前）的收藏项没有 position 字段，
   * 这些历史数据读出来 position 是 undefined。对老数据不强行补位置——
   * 摄像头/POI 可以从原始数据集反查，但代价是每次启动都得做一次 join，
   * 性价比低；不如让老项自然淘汰（用户取消收藏再重新加即可带上位置）。
   *
   * 【没 position 时】收藏页只显示标题 + 取消按钮，不显示「定位/路线/导航」。
   */
  position?: GeoPoint

  /** 路线收藏的附加数据（仅 type = ROUTE 时存在） */
  route?: RouteFavoritePayload
}

/** 类型的中文名 */
export function favoriteTypeLabel(type: FavoriteType): string {
  if (type === FavoriteType.ROAD) {
    return '道路'
  }
  if (type === FavoriteType.ROUTE) {
    return '路线'
  }
  return type === FavoriteType.PLACE ? '地点' : '监控点位'
}

/** 生成收藏项的唯一标识 */
export function buildFavoriteId(type: FavoriteType, bizId: string): string {
  return type + ':' + bizId
}
