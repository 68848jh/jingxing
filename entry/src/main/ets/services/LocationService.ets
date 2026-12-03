/**
 * 京行 - 定位服务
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
import { privacyConsentService } from './PrivacyConsentService'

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

/**
 * 定位权限申请策略：按目标等级申请，精确位置"两个权限一次申请"。
 *
 * 【审核合规，改这里前先读完】应用市场审核 7.20 两条红线：
 * 1) 首次启动禁止申请权限（启动阶段只允许静默检查）；
 * 2) 权限申请必须由用户在对应功能场景内主动触发。
 *
 * 【精确定位为什么不能只申请 LOCATION】官方规则（FAQ/安全
 * faqs-access-control-3）：ohos.permission.LOCATION 不可单独申请，必须与
 * ohos.permission.APPROXIMATELY_LOCATION 在同一次 requestPermissionsFromUser
 * 中同时携带。实测（2026-11-06 模拟器）单独申请 LOCATION 系统直接返回
 * authResults=[2]（请求无效），不弹任何框。
 *
 * 【同时携带 = 一次弹框，不是两次】一次带两个权限系统只弹一个"位置权限"框，
 * 默认选中"精确位置"，用户可在框内改选"大致位置"再允许；若模糊权限已授予，
 * 系统自动只弹"从大致位置改为精确位置"的升级框（同样一次申请，不会重复弹
 * 模糊框）。之前"先单独申请模糊、再单独申请精确"的逐级写法会导致两次弹框，
 * 已废弃。
 *
 *   场景                        申请动作
 *   ── 首次启动静默定位           不申请，只查已授权状态，不够直接跳过
 *   ── 点击"定位到我的位置"按钮   APPROXIMATELY_LOCATION + LOCATION 一次申请
 *                               （单框，默认精确位置，可改选大致）
 *   ── 路线规划 / 开始导航        同上，一次携带两个权限
 *   ── 导航过程中的持续定位       不申请，静默检查精确位置，不够则暂停进度
 */
export enum LocationPermLevel {
  /** 未授予任何定位权限 */
  NONE = 0,
  /** 已授予模糊位置（APPROXIMATELY_LOCATION） */
  APPROX = 1,
  /** 已授予精确位置（LOCATION + APPROXIMATELY_LOCATION） */
  PRECISE = 2
}

/** 模糊位置：单权限，仅需大致位置的场景申请 */
const APPROX_PERMISSIONS: Permissions[] = [
  'ohos.permission.APPROXIMATELY_LOCATION'
]

/** 精确位置：LOCATION 不可单独申请，必须与 APPROXIMATELY_LOCATION 在同一次
 *  申请中同时携带；一次弹框，系统默认"精确位置"选项，用户可改选"大致位置" */
const PRECISE_GROUP_PERMISSIONS: Permissions[] = [
  'ohos.permission.APPROXIMATELY_LOCATION',
  'ohos.permission.LOCATION'
]

export class LocationService {
  /**
   * 静默检查定位权限等级（不弹任何弹窗）。
   * 应用市场审核 7.20：启动阶段只允许用本方法检查权限，
   * 弹申请框只允许发生在用户主动触发的功能场景内。
   */
  static async getPermLevel(context: common.Context): Promise<LocationPermLevel> {
    try {
      const atManager = abilityAccessCtrl.createAtManager()
      const appContext: common.Context = context.getApplicationContext()
      const tokenId: number = appContext.applicationInfo.accessTokenId
      const coarse = await atManager.checkAccessToken(tokenId, 'ohos.permission.APPROXIMATELY_LOCATION')
      if (coarse !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        return LocationPermLevel.NONE
      }
      const precise = await atManager.checkAccessToken(tokenId, 'ohos.permission.LOCATION')
      return precise === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED
        ? LocationPermLevel.PRECISE
        : LocationPermLevel.APPROX
    } catch (err) {
      loge('checkAccessToken failed: ' + sv(err))
      return LocationPermLevel.NONE
    }
  }

  /** 是否已获得任一定位权限（模糊或精确）。 */
  static async hasLocationPermission(context: common.Context): Promise<boolean> {
    return (await LocationService.getPermLevel(context)) !== LocationPermLevel.NONE
  }

  /**
   * 把定位权限补齐到 target。
   *
   * @param silent true 时静默检查，等级不够直接返回 DENIED，不弹申请框；
   *               false 时为用户主动触发场景，未授予时按目标等级申请。
   * @param target 需要达到的权限等级，默认模糊位置（够用即可，不主动升精确）；
   *               PRECISE 时一次携带 APPROXIMATELY_LOCATION + LOCATION 两个权限
   *               申请（LOCATION 不可单独申请），只弹一个框。
   * @returns null 表示权限已达标；否则为阻断原因。
   */
  static async ensurePermission(context: common.Context, silent: boolean = false,
    target: LocationPermLevel = LocationPermLevel.APPROX): Promise<LocateResult | null> {
    // 0. 【隐私门禁，必须放在最前面】用户同意隐私政策前，连"查权限状态"
    //    都不做——审核 7.5 判的是"同意前获取个人信息/申请权限"，
    //    这里是最外层唯一入口（getCurrentLocation 与导航流程都经过它）。
    //    放在 isLocationEnabled 之前，是为了让未同意状态下不碰任何定位 API。
    if (!privacyConsentService.isAgreed()) {
      logi('permission check blocked: privacy not agreed')
      return {
        state: LocateState.DENIED,
        message: '需先同意隐私政策'
      }
    }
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

    // 2. 当前已授权等级
    const level: LocationPermLevel = await LocationService.getPermLevel(context)

    // 3. 静默模式：只查不申请，等级不够直接跳过
    if (silent) {
      if (level < target) {
        return {
          state: LocateState.DENIED,
          message: '未获得定位权限'
        }
      }
      return null
    }

    // 4. 用户主动触发：按目标等级申请（审核 7.20：申请只发生在用户主动触发的
    //    功能场景内；LOCATION 必须与 APPROXIMATELY_LOCATION 在同一次申请中
    //    同时携带，不能单独申请，也不是拆成两次弹框）。
    const atManager = abilityAccessCtrl.createAtManager()
    try {
      if (target === LocationPermLevel.PRECISE && level !== LocationPermLevel.PRECISE) {
        // 一次携带两个权限：未授权过时系统弹单个"位置权限"框（默认精确位置，
        // 用户可改选"大致位置"再允许）；模糊权限已授予时系统只弹
        // "从大致位置改为精确位置"的升级框，不会重复弹模糊框。
        const precise = await atManager.requestPermissionsFromUser(context, PRECISE_GROUP_PERMISSIONS)
        const approxGranted: boolean = precise.authResults.length > 0 && precise.authResults[0] === 0
        const locationGranted: boolean = precise.authResults.length > 1 && precise.authResults[1] === 0
        if (!approxGranted) {
          logi('location permission denied: ' + sv(precise.authResults))
          return {
            state: LocateState.DENIED,
            message: '未获得定位权限，无法获取当前位置'
          }
        }
        if (!locationGranted) {
          // 用户在弹框里改选了"大致位置"，或拒绝了升级框
          logi('precise location not granted: ' + sv(precise.authResults))
          return {
            state: LocateState.DENIED,
            message: '未获得精确定位权限，无法用于路线规划'
          }
        }
      } else if (level === LocationPermLevel.NONE && target === LocationPermLevel.APPROX) {
        // 只需要大致位置：单独申请模糊权限，系统弹"大致位置"框
        const coarse = await atManager.requestPermissionsFromUser(context, APPROX_PERMISSIONS)
        const coarseGranted: boolean = coarse.authResults.every((code: number) => code === 0)
        if (!coarseGranted) {
          logi('approximate location denied: ' + sv(coarse.authResults))
          return {
            state: LocateState.DENIED,
            message: '未获得定位权限，无法获取当前位置'
          }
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
   * 获取当前位置。内部会先把权限补齐到 target。
   *
   * @param silent true 时不弹权限申请框（权限不够则直接失败返回）
   * @param target 需要达到的权限等级：APPROX 单独申请模糊权限；
   *   PRECISE 一次携带 APPROXIMATELY_LOCATION + LOCATION 两个权限申请
   *   （LOCATION 不可单独申请），只弹一个框，默认"精确位置"。
   *   返回的坐标是 WGS84。
   */
  static async getCurrentLocation(context: common.Context, silent: boolean = false,
    target: LocationPermLevel = LocationPermLevel.APPROX): Promise<LocateResult> {
    // 【隐私门禁】与 ensurePermission 里的同一道闸，这里再挡一次：
    // 万一将来有调用方绕过权限检查直接进来，也不会把位置发出去。
    if (!privacyConsentService.isAgreed()) {
      logi('getCurrentLocation blocked: privacy not agreed')
      return {
        state: LocateState.DENIED,
        message: '需先同意隐私政策'
      }
    }
    const blocked: LocateResult | null = await LocationService.ensurePermission(context, silent, target)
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

  /**
   * 订阅连续定位（导航场景），返回 true 表示订阅成功。
   *
   * 【为什么导航用连续订阅而不是每秒一次的单次请求】单次 getCurrentLocation
   * 每次都是独立的定位会话，GNSS 反复"发起-结束"，功耗高于连续订阅；
   * 且 8 秒超时远大于 1 秒的导航 tick，弱信号场景（隧道、高楼间）tick 会被
   * 防重入锁连续跳过，进度断续。连续订阅由系统按导航场景调度，
   * 会话保持、上报稳定，导航结束退订即可。
   *
   * 【隐私/权限】订阅必须在权限已达标后发起（导航开始前已申请过）；
   * 停止导航、退后台、页面销毁的路径都必须与 stopLocationWatch 成对调用。
   */
  static startNavLocationWatch(callback: (location: geoLocationManager.Location) => void): boolean {
    try {
      geoLocationManager.on('locationChange', {
        scenario: geoLocationManager.LocationRequestScenario.NAVIGATION
      }, callback)
      logi('nav location watch started')
      return true
    } catch (err) {
      loge('on locationChange failed: ' + sv(err))
      return false
    }
  }

  /** 退订连续定位。与 startNavLocationWatch 成对调用，重复调用安全。 */
  static stopLocationWatch(callback: (location: geoLocationManager.Location) => void): void {
    try {
      geoLocationManager.off('locationChange', callback)
      logi('nav location watch stopped')
    } catch (err) {
      loge('off locationChange failed: ' + sv(err))
    }
  }
}
