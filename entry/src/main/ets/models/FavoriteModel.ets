/**
 * 京行地图 - 收藏数据模型
 *
 * 收藏对象分三类：
 *   ROAD    一条真实道路
 *   CAMERA  一个经过核实的监控点位
 *   PLACE   一个地图底图地点（点 POI 或长按地图选中的临时地点）
 *
 * 注意：模型只是容器，不内置任何示例数据。只有真实数据接入后
 * 才会产生可收藏的对象；在此之前收藏列表保持为空。
 */

/** 收藏对象类型 */
export enum FavoriteType {
  ROAD = 'road',
  CAMERA = 'camera',
  PLACE = 'place'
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
}

/** 类型的中文名 */
export function favoriteTypeLabel(type: FavoriteType): string {
  if (type === FavoriteType.ROAD) {
    return '道路'
  }
  return type === FavoriteType.PLACE ? '地点' : '监控点位'
}

/** 生成收藏项的唯一标识 */
export function buildFavoriteId(type: FavoriteType, bizId: string): string {
  return type + ':' + bizId
}
