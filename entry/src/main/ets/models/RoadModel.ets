/**
 * 京行地图 - 道路与监控点位数据模型
 *
 * 定义道路分类、筛选条件与查询结果的结构。
 * 当前无真实数据源，RoadService 只返回空结果。
 */

/** 道路分类。选项值需与后续真实数据源对齐后再扩充。 */
export enum RoadCategory {
  /** 全部（不筛选） */
  ALL = 'all',
  /** 城市主干路 */
  ARTERIAL = 'arterial',
  /** 快速路 */
  EXPRESSWAY = 'expressway',
  /** 环路 */
  RING = 'ring',
  /** 支路与胡同 */
  LOCAL = 'local'
}

/** 分类展示信息 */
export interface RoadCategoryOption {
  value: RoadCategory
  label: string
}

/** 筛选面板可选的分类列表（顺序即展示顺序） */
export const ROAD_CATEGORY_OPTIONS: RoadCategoryOption[] = [
  { value: RoadCategory.ALL, label: '全部' },
  { value: RoadCategory.ARTERIAL, label: '城市主干路' },
  { value: RoadCategory.EXPRESSWAY, label: '快速路' },
  { value: RoadCategory.RING, label: '环路' },
  { value: RoadCategory.LOCAL, label: '支路胡同' }
]

/** 信息核实状态 */
export enum VerifyStatus {
  /** 已核实 */
  VERIFIED = 'verified',
  /** 待核实 */
  PENDING = 'pending'
}

/** 道路记录 */
export interface RoadItem {
  /** 道路唯一标识 */
  id: string
  /** 道路名称 */
  name: string
  /** 分类 */
  category: RoadCategory
  /** 所属区域，例如"朝阳区" */
  district: string
  /** 信息核实状态 */
  verifyStatus: VerifyStatus
  /** 数据来源说明 */
  source: string
}

/**
 * 监控点位记录：摄像头坐标数据文件（resources/rawfile/cameras.json）的条目模型。
 *
 * 与渲染模型 MapMarkerData 的关系：本接口忠实描述数据文件字段（经原始校验后），
 * 上图渲染前由 CameraJsonService.toMarkerData 转成 MapMarkerData；
 * 数据文件中被丢弃的字段（如来源页 url）不进入本模型。
 */
export interface CameraPoint {
  /** 点位唯一标识（数据文件 id） */
  id: number
  /** 道路名称（含区名、路口等原始描述；数据文件 roadName 字段） */
  roadName: string
  /** 经度（数据文件原始值；坐标系见 CameraJsonService 的声明与验证说明） */
  lng: number
  /** 纬度（数据文件原始值） */
  lat: number
  /** 地图图标类型（数据文件 aa 字段原值，如 "2"；取值含义待与数据源约定，不做解释） */
  iconType: string
  /**
   * 抓拍方向（数据文件原始值，如 "南向北" / "南北双向" / ""）。
   * 空串表示数据源未确认拍向——保留原值不在加载时改写，异常项见 docs/captureDirection_异常清单.csv。
   * 归一与合法性判定统一在 CameraJsonService.resolveCaptureDirection 做。
   */
  captureDirection: string
  /** 数据时间（如 "2026-10-29"）；来源未提供为空串，界面如实省略 */
  time: string
  /** 编辑时间；来源未提供为空串 */
  edittime: string
}

/** 查询条件 */
export interface RoadQuery {
  /** 关键词，空串表示不限 */
  keyword: string
  /** 分类筛选 */
  category: RoadCategory
}

/** 查询结果。total 为真实结果数，用于区分"无数据"与"无匹配"。 */
export interface RoadQueryResult {
  items: RoadItem[]
  total: number
}
