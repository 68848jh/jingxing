/**
 * 京行地图 - 定位服务
 *
 * 封装 Location Kit：权限申请 + 取当前位置。
 *
 * 【坐标系说明，这一条非常关键】
 * 系统定位返回的是 **WGS84** 坐标（GPS 原始值）。
 * Map Kit 的 setMyLocation 接口明确要求 WGS84；
 * 但往底图上放标记、移相机所用的坐标必须与底图坐标系一致，
 * 本服务不做转换——对齐工作统一在 MapEngine.toMapCoord 里完成
 * （rectifyCoordinate 权威接口优先，convertCoordinate 本地换算兜底）。
 *
 * 这里刻意把坐标系标在返回值里（GeoPoint.coord），
 * 保证调用方拿到的每个点都自带坐标系标注，不会混用。
 */

import { geoLocationManager } from '@kit.LocationKit'
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { CoordSystem, GeoPoint } from '../models/MapDataSource'

const DOMAIN: number = 0x0200
const TAG: string = 'LocationService'

/**
 * 日志出口。见 MapEngine 文件头【日志约定】：
 * hilog 的 %{public}d / %{public}f 在参数不是合法数字时会抛异常。
 * 定位接口返回的 accuracy 等字段可能缺省，直接格式化有炸掉整条成功路径的风险，
 * 所以统一拼好字符串再单参数输出。
 */
function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function loge(msg: string): void {
  hilog.error(DOMAIN, TAG, '%{public}s', msg)
}

/** 任意值安全转字符串，永不抛异常 */
function sv(value: Object): string {
  if (value === undefined) {
    return 'undef'
  }
  if (value === null) {
    return 'null'
  }
  return String(value)
}

/** 定位结果状态 */
export enum LocateState {
  /** 成功拿到位置 */
  SUCCESS = 'success',
  /** 用户拒绝授权 */
  DENIED = 'denied',
  /** 系统定位开关关闭 */
  LOCATION_DISABLED = 'location_disabled',
  /** 设备不支持或没有定位能力 */
  NOT_SUPPORTED = 'not_supported',
  /** 其他错误 */
  ERROR = 'error'
}

export interface LocateResult {
  state: LocateState
  /** 仅在 SUCCESS 时有值，坐标系为 WGS84 */
  position?: GeoPoint
  /** 失败原因，用于直接展示给用户，不写技术术语 */
  message: string
}

/** 需要申请的定位权限：精确定位 + 模糊定位，系统要求成对申请 */
const LOCATION_PERMISSIONS: Permissions[] = [
  'ohos.permission.APPROXIMATELY_LOCATION',
  'ohos.permission.LOCATION'
]

export class LocationService {
  /**
   * 申请定位权限并使能定位开关。
   * @returns true 表示权限已授予且定位开关已打开
   */
  static async ensurePermission(context: common.Context): Promise<LocateResult | null> {
    // 1. 先看定位总开关
    let enabled: boolean = false
    try {
      enabled = geoLocationManager.isLocationEnabled()
    } catch (err) {
      loge('isLocationEnabled failed: ' + sv(err))
      return {
        state: LocateState.NOT_SUPPORTED,
        message: '当前设备不支持定位'
      }
    }
    if (!enabled) {
      return {
        state: LocateState.LOCATION_DISABLED,
        message: '系统定位服务已关闭，请先在系统设置中打开定位'
      }
    }

    // 2. 检查并申请权限
    const atManager = abilityAccessCtrl.createAtManager()
    try {
      const result = await atManager.requestPermissionsFromUser(context, LOCATION_PERMISSIONS)
      const granted: boolean = result.authResults.every((code: number) => code === 0)
      if (!granted) {
        logi('location permission denied: ' + sv(result.authResults))
        return {
          state: LocateState.DENIED,
          message: '未获得定位权限，无法获取当前位置'
        }
      }
    } catch (err) {
      const e = err as BusinessError
      loge('requestPermissions failed: ' + sv(e.code) + ' ' + sv(e.message))
      return {
        state: LocateState.ERROR,
        message: '定位权限申请失败'
      }
    }
    return null
  }

  /**
   * 获取当前位置。内部会先确保权限。
   * 返回的坐标是 WGS84。
   */
  static async getCurrentLocation(context: common.Context): Promise<LocateResult> {
    const blocked: LocateResult | null = await LocationService.ensurePermission(context)
    if (blocked !== null) {
      return blocked
    }

    try {
      const location: geoLocationManager.Location = await geoLocationManager.getCurrentLocation({
        priority: geoLocationManager.LocationRequestPriority.FIRST_FIX,
        scenario: geoLocationManager.LocationRequestScenario.UNSET,
        timeoutMs: 8000
      })
      logi('got location lat=' + sv(location.latitude) + ' lon=' + sv(location.longitude) +
        ' accuracy=' + sv(location.accuracy))
      return {
        state: LocateState.SUCCESS,
        position: {
          latitude: location.latitude,
          longitude: location.longitude,
          coord: CoordSystem.WGS84
        },
        message: ''
      }
    } catch (err) {
      const e = err as BusinessError
      loge('getCurrentLocation failed: ' + sv(e.code) + ' ' + sv(e.message))
      // 3301100 是定位开关关闭，其余一律按通用失败处理，不猜测具体原因
      if (e.code === 3301100) {
        return {
          state: LocateState.LOCATION_DISABLED,
          message: '系统定位服务已关闭，请先在系统设置中打开定位'
        }
      }
      return {
        state: LocateState.ERROR,
        message: '获取当前位置失败，请稍后重试'
      }
    }
  }
}
