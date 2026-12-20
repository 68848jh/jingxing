/**
 * 京行 - 摄像头点位数据模型
 *
 * 历史上这个文件还装过"道路查询"业务的类型（RoadCategory/RoadItem/RoadQuery 等），
 * 那条业务线因为一直没接真实数据源已于 v1.0.0(5) 整体下线。
 * 当前只保留摄像头业务在用的两个类型：VerifyStatus 与 CameraPoint。
 *
 * 【文件名仍为 RoadModel】是历史遗留——VerifyStatus/CameraPoint 早期与道路业务
 * 同文件，删道路业务时改名会触发十几个 import 一起改，与"清理"动作相比性价比低。
 * 后续如果做整体重构，可考虑改名为 CameraModel.ets。
 */

/** 信息核实状态 */
export enum VerifyStatus {
  /** 已核实 */
  VERIFIED = 'verified',
  /** 待核实 */
  PENDING = 'pending'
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
   * 空串表示数据源未确认拍向——保留原值不在加载时改写，异常项见数据源侧的拍向异常清单。
   * 归一与合法性判定统一在 CameraJsonService.resolveCaptureDirection 做。
   */
  captureDirection: string
  /**
   * 抓拍方向原文（源站写法，如 "（方向待确认）" / "北向北" / "南北双向（下图为南向北）"）。
   * 只在 captureDirection 无法规范化时有值，供界面按原文展示；
   * 算法侧一律不看这个字段，避免把不能解析的写法当成方向去算。
   */
  captureDirectionText: string
  /** 数据时间（如 "2026-10-29"）；来源未提供为空串，界面如实省略 */
  time: string
  /** 编辑时间；来源未提供为空串 */
  edittime: string
  /**
   * 首次抓到该点位的日期（如 "2026-11-11"）。
   * 由数据源抓取脚本在第一次见到该坐标时写入，之后每次抓取原样保留，
   * 必须配合 firstSeenSource 使用。未知留空，不以来源时间或编辑时间回填。
   */
  firstSeenAt: string
  /** observed=与上一版坐标集比对发现；manual=人工创建；legacy/缺失=历史导入未知。 */
  firstSeenSource?: string
  /**
   * 后台订正后的执法状态：ACTIVE / INACTIVE / UNCERTAIN。
   * 空串表示后台没订正过（老数据、内置基线），此时按 iconType 推导默认态。
   * 这个字段是后台改「已停拍」能生效的唯一通路，别在解析时丢掉。
   */
  status: string
}
