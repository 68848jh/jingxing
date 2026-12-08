/**
 * 京行 - 点位评论服务
 *
 * 评论挂在「点位稳定键」上（坐标 6 位小数），不区分"点位评论 / 实景图评论"：
 * 用户关心的只有"这个点位现在什么情况"，图换不换都不影响评论是否成立。
 *
 * 【失败一律静默】评论是附加功能，网络不通不该让卡片或地图出问题。
 * 所有方法都不抛异常，失败返回 ok=false + 可展示的 error。
 */

import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { remoteConfigService } from './RemoteConfigService'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('CommentService')

/** 一条评论 */
export class CommentItem {
  id: number = 0
  /** 服务端生成的昵称（如「京行用户20a4」），客户端无法指定 */
  nickname: string = ''
  content: string = ''
  /** 毫秒时间戳 */
  createdMs: number = 0
  /**
   * 审核状态：pending（待审核，只有作者本人看得到）/ visible（已公开）。
   *
   * 服务端不会把 hidden 的评论返回给客户端——被拒的评论对作者也不展示，
   * 避免"我说的话被偷偷删了"这种争议。所以这里只会有这两种值。
   */
  status: string = 'visible'
}

/** 拉列表的结果 */
export class CommentListResult {
  ok: boolean = false
  total: number = 0
  items: CommentItem[] = []
  error: string = ''
}

/** 发评论的结果 */
export class CommentPostResult {
  ok: boolean = false
  item: CommentItem | null = null
  error: string = ''
}

/** 服务端返回的原始结构（只声明用到的字段） */
interface RawComment {
  id: number
  nickname: string
  content: string
  createdMs: number
  status: string
}

interface RawListResp {
  ok: boolean
  total: number
  items: RawComment[]
  error: string
}

interface RawPostResp {
  ok: boolean
  comment: RawComment
  error: string
}

/** 发评论的请求体 */
interface PostPayload {
  key: string
  uid: string
  content: string
}

/** 举报的请求体 */
interface ReportPayload {
  id: number
}

export class CommentService {
  /**
   * 取某点位的评论（新的在前）。
   *
   * @param before 传上一页最后一条的 id 取更早的；0 表示第一页
   * @param unionId 当前登录账号。带上是让作者能看到自己那条"审核中"的评论；
   *   不带就只返回已公开的。**走请求头不走 query**——query 会写进 nginx
   *   access.log，等于把账号标识落在日志里。
   */
  async list(pointKey: string, before: number = 0, unionId: string = ''): Promise<CommentListResult> {
    const result: CommentListResult = new CommentListResult()
    const cfg = remoteConfigService.get().comment
    if (!remoteConfigService.isCommentEnabled() || pointKey === '') {
      result.error = '评论未开启'
      return result
    }
    const url: string = cfg.baseUrl + '/api/comments?key=' + pointKey +
      '&limit=' + cfg.pageSize + '&before=' + before
    const body: string = await this.get(url, unionId)
    if (body === '') {
      result.error = '网络不可用'
      return result
    }
    try {
      const raw: RawListResp = JSON.parse(body) as RawListResp
      if (raw.ok !== true) {
        result.error = raw.error !== undefined && raw.error !== '' ? raw.error : '读取失败'
        return result
      }
      result.ok = true
      result.total = typeof raw.total === 'number' ? raw.total : 0
      result.items = CommentService.toItems(raw.items)
      return result
    } catch (err) {
      log.e('parse comment list failed: ' + String(err))
      result.error = '数据解析失败'
      return result
    }
  }

  /**
   * 发一条评论。
   *
   * 【为什么 uid 由客户端传】本应用没有后端会话体系，登录态就是华为账号
   * unionID 存在本地。服务端只能信这个值，靠 IP + 账号双维度限流兜底——
   * 这一点在隐私政策和代码注释里都要如实说明，不能假装它是可靠身份。
   */
  async post(pointKey: string, content: string, unionId: string): Promise<CommentPostResult> {
    const result: CommentPostResult = new CommentPostResult()
    const cfg = remoteConfigService.get().comment
    if (!remoteConfigService.isCommentEnabled()) {
      result.error = '评论未开启'
      return result
    }
    if (unionId === '') {
      result.error = '请先登录后再评论'
      return result
    }
    const payload: PostPayload = {
      key: pointKey,
      uid: unionId,
      content: content
    }
    const body: string = await this.postJson(cfg.baseUrl + '/api/comments', JSON.stringify(payload))
    if (body === '') {
      result.error = '网络不可用，请稍后再试'
      return result
    }
    try {
      const raw: RawPostResp = JSON.parse(body) as RawPostResp
      if (raw.ok !== true) {
        result.error = raw.error !== undefined && raw.error !== '' ? raw.error : '发布失败'
        return result
      }
      result.ok = true
      result.item = CommentService.toItem(raw.comment)
      return result
    } catch (err) {
      log.e('parse comment post failed: ' + String(err))
      result.error = '数据解析失败'
      return result
    }
  }

  /** 举报一条评论。返回是否提交成功（是否隐藏由服务端判定，客户端不猜） */
  async report(id: number): Promise<boolean> {
    const cfg = remoteConfigService.get().comment
    if (!remoteConfigService.isCommentEnabled() || id <= 0) {
      return false
    }
    const payload: ReportPayload = { id: id }
    const body: string = await this.postJson(cfg.baseUrl + '/api/comments/report',
      JSON.stringify(payload))
    return body !== ''
  }

  private static toItems(raw: RawComment[]): CommentItem[] {
    const out: CommentItem[] = []
    if (raw === undefined || raw === null || !Array.isArray(raw)) {
      return out
    }
    for (let i = 0; i < raw.length; i++) {
      const item: CommentItem | null = CommentService.toItem(raw[i])
      if (item !== null) {
        out.push(item)
      }
    }
    return out
  }

  private static toItem(raw: RawComment): CommentItem | null {
    if (raw === undefined || raw === null) {
      return null
    }
    const item: CommentItem = new CommentItem()
    item.id = typeof raw.id === 'number' ? raw.id : 0
    item.nickname = raw.nickname !== undefined ? raw.nickname : ''
    item.content = raw.content !== undefined ? raw.content : ''
    item.createdMs = typeof raw.createdMs === 'number' ? raw.createdMs : 0
    item.status = raw.status !== undefined && raw.status !== '' ? raw.status : 'visible'
    return item
  }

  /** GET 返回字符串；任何失败返回空串 */
  private async get(url: string, unionId: string): Promise<string> {
    const timeoutMs: number = remoteConfigService.get().comment.timeoutMs
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        // 评论必须实时：缓存住旧列表会让用户以为自己的评论没发出去
        usingCache: false,
        // 未登录时传空串，服务端按"匿名读者"处理（只看已公开的）
        header: { 'X-User-Id': unionId }
      })
      if (resp.responseCode !== http.ResponseCode.OK) {
        log.w('comment GET ' + resp.responseCode)
        return ''
      }
      return typeof resp.result === 'string' ? resp.result : ''
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('comment GET failed: ' + String(e.code) + ' ' + String(e.message))
      return ''
    } finally {
      request.destroy()
    }
  }

  /** POST JSON 返回字符串；任何失败返回空串 */
  private async postJson(url: string, payload: string): Promise<string> {
    const timeoutMs: number = remoteConfigService.get().comment.timeoutMs
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.POST,
        header: { 'Content-Type': 'application/json' },
        extraData: payload,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        usingCache: false
      })
      // 4xx 也带 JSON 错误体（如"一小时内最多发 5 条"），必须读出来给用户看，
      // 不能只看状态码就当成网络失败
      const body: string = typeof resp.result === 'string' ? resp.result : ''
      if (resp.responseCode === http.ResponseCode.OK || body !== '') {
        return body
      }
      log.w('comment POST ' + resp.responseCode)
      return ''
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('comment POST failed: ' + String(e.code) + ' ' + String(e.message))
      return ''
    } finally {
      request.destroy()
    }
  }
}

/** 全局单例 */
export const commentService: CommentService = new CommentService()

/**
 * 评论时间 → 口语化文案。
 *
 * 评论区的价值在"最近"：三天前和三个月前对用户是同一件事（都不新鲜），
 * 所以一周以上直接给日期，不再算"几个月前"。
 */
export function formatCommentTime(ms: number): string {
  if (ms <= 0) {
    return ''
  }
  const diff: number = Date.now() - ms
  if (diff < 0) {
    // 服务端时间比手机快一点是常事，不显示"负几分钟前"
    return '刚刚'
  }
  const minute: number = 60 * 1000
  const hour: number = 60 * minute
  const day: number = 24 * hour
  if (diff < minute) {
    return '刚刚'
  }
  if (diff < hour) {
    return Math.floor(diff / minute) + ' 分钟前'
  }
  if (diff < day) {
    return Math.floor(diff / hour) + ' 小时前'
  }
  if (diff < 7 * day) {
    return Math.floor(diff / day) + ' 天前'
  }
  const d: Date = new Date(ms)
  const mo: string = (d.getMonth() + 1) < 10 ? '0' + (d.getMonth() + 1) : '' + (d.getMonth() + 1)
  const dd: string = d.getDate() < 10 ? '0' + d.getDate() : '' + d.getDate()
  return d.getFullYear() + '-' + mo + '-' + dd
}
