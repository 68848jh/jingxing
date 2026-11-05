/**
 * 京行地图 - 道路数据服务
 *
 * 当前阶段没有任何真实数据源，所有查询一律返回空结果。
 * 这里刻意返回空数组而不是构造示例数据：界面上的空状态必须反映真实情况。
 *
 * 后续接入真实数据时，只需替换 queryRoads 内部实现，页面层无需改动。
 */

import { RoadItem, RoadQuery, RoadQueryResult } from '../models/RoadModel'

/** 数据源是否已接入。未接入时页面按"暂无数据"处理。 */
export const ROAD_DATA_AVAILABLE: boolean = false

export class RoadService {
  /**
   * 按条件查询道路。
   * @param query 关键词与分类筛选
   * @returns 结果集；数据源未接入时 items 为空、total 为 0
   */
  static async queryRoads(query: RoadQuery): Promise<RoadQueryResult> {
    if (!ROAD_DATA_AVAILABLE) {
      return { items: [], total: 0 }
    }
    // 预留位置：接入真实数据源后在此实现筛选逻辑
    const placeholder: RoadItem[] = []
    return { items: placeholder, total: placeholder.length }
  }
}
