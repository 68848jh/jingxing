/**
 * 京行 - cameras.json 解析任务（TaskPool 线程）
 *
 * 【为什么挪出主线程】六千余条点位的 JSON.parse + 逐条校验拷贝在
 * 主线程实测要几十到上百毫秒。这段时间主线程产不出任何一帧，
 * 用户的所有点击都被排队——应用市场「点击响应时延」检测不通过
 * 就是撞在这上面。解析是纯计算、入参与结果全部可序列化，
 * 天然适合放 TaskPool；主线程只收结果。
 *
 * 【语义保持】与原 CameraJsonService.parsePoints 完全一致：
 *   - 顶层既可能是点位对象，也可能是"批次数组"（[[...]]），两种都展平；
 *   - 必填字段缺失/类型不符/经纬度越界的条目跳过并计数；
 *   - 解析失败 / 顶层不是数组 / 零有效条目都返回 null，交调用方回退。
 */

import { taskpool } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { CameraPoint } from '../models/RoadModel'

const DOMAIN: number = 0x0100
const TAG: string = 'CameraJsonParse'

/**
 * 数据文件条目的原始结构（与 JSON 字段一一对应）。
 * JSON.parse 结果先按此结构读取校验，再拷贝进 CameraPoint。
 */
interface CameraPointRaw {
  id: number
  roadName: string
  lng: number
  lat: number
  iconType: string
  captureDirection: string
  /** 方向原文（源站写法）；仅当 captureDirection 无法规范化时有值 */
  captureDirectionText?: string
  time: string
  edittime: string
  /** 首次抓到该点位的日期（YYYY-MM-DD，抓取脚本写入；老数据没有） */
  firstSeenAt?: string
  firstSeenSource?: string
  /** 后台订正后的执法状态（ACTIVE/INACTIVE/UNCERTAIN）；内置基线没有这个字段 */
  status?: string
}

/**
 * 在 TaskPool 线程解析 cameras.json 文本。
 *
 * 【@Concurrent 的限制】函数体不能引用模块级的运行期绑定（不能闭包捕获，
 * 也不引用本文件的辅助函数），所以校验与拷贝逻辑全部内联在函数体内；
 * 类型引用（CameraPoint / CameraPointRaw）是编译期概念，不受限。
 * 返回的点位数组是普通可序列化对象，跨线程回传后由主线程接手。
 */
@Concurrent
function parseCameraPoints(text: string): CameraPoint[] | null {
  let parsed: object
  try {
    parsed = JSON.parse(text) as object
  } catch (err) {
    hilog.error(0x0100, 'CameraJsonParse', 'json parse failed: %{public}s', String(err))
    return null
  }
  if (!Array.isArray(parsed)) {
    hilog.warn(0x0100, 'CameraJsonParse', 'top-level is not an array, skip')
    return null
  }
  const top: Object[] = parsed as Object[]
  const points: CameraPoint[] = []
  let skipped: number = 0
  for (let i = 0; i < top.length; i++) {
    const element: Object = top[i]
    // 批次数组 [[...点位...]] 展平；单个点位对象直接校验
    const candidates: Object[] = Array.isArray(element) ? element as Object[] : [element]
    for (let j = 0; j < candidates.length; j++) {
      const p: CameraPointRaw = candidates[j] as CameraPointRaw
      // 必填字段校验：id/roadName/lng/lat 缺失或类型不符即整条跳过。
      // captureDirection 允许空串（数据源未确认拍向的 220 条），不做必填校验——
      // 不能因为拍向待确认就把点位整条丢掉。
      const valid: boolean = typeof p.id === 'number' && isFinite(p.id)
        && typeof p.roadName === 'string' && p.roadName.length > 0
        && typeof p.lng === 'number' && isFinite(p.lng) && Math.abs(p.lng) <= 180
        && typeof p.lat === 'number' && isFinite(p.lat) && Math.abs(p.lat) <= 90
      if (!valid) {
        skipped += 1
        continue
      }
      points.push({
        id: p.id,
        roadName: p.roadName,
        lng: p.lng,
        lat: p.lat,
        iconType: typeof p.iconType === 'string' ? p.iconType : '',
        captureDirection: typeof p.captureDirection === 'string' ? p.captureDirection : '',
        captureDirectionText: typeof p.captureDirectionText === 'string' ? p.captureDirectionText : '',
        time: typeof p.time === 'string' ? p.time : '',
        edittime: typeof p.edittime === 'string' ? p.edittime : '',
        firstSeenAt: typeof p.firstSeenAt === 'string' ? p.firstSeenAt : '',
        firstSeenSource: typeof p.firstSeenSource === 'string' ? p.firstSeenSource : '',
        status: typeof p.status === 'string' ? p.status : ''
      })
    }
  }
  // 全部非法不能当成"加载成功"：否则空数据会阻止后续重试，
  // 且被上层当成"已加载但附近无摄像头"的数据源。
  if (points.length === 0) {
    hilog.error(0x0100, 'CameraJsonParse', 'parsed but no valid points (skipped=%{public}d)', skipped)
    return null
  }
  if (skipped > 0) {
    hilog.warn(0x0100, 'CameraJsonParse', 'skipped %{public}d invalid records', skipped)
  }
  return points
}

/**
 * 主线程入口：把解析任务投递到 TaskPool 并等待结果。
 * 任务调度失败（极少见）按解析失败处理，返回 null 交调用方回退，
 * 不阻塞不抛错——调用方（CameraJsonService.doLoad）有自己的兜底链。
 */
export async function parseCameraJsonText(text: string): Promise<CameraPoint[] | null> {
  try {
    const result: CameraPoint[] | null =
      await taskpool.execute(parseCameraPoints, text) as CameraPoint[] | null
    return result
  } catch (err) {
    const e: BusinessError = err as BusinessError
    hilog.warn(DOMAIN, TAG, 'parse task rejected: %{public}s', String(e.message))
    return null
  }
}
