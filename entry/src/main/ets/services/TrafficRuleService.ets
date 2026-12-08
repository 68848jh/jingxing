/**
 * 京行 - 今日尾号限行提示
 *
 * 数据源：北京市交通委开放接口 getRuleWithWeek（只支持 GET，POST 返回 500）。
 * 返回体：{ code: 200, msg: '操作成功', data: { limitedTime: '2026年11月11日',
 * limitedWeek: '星期三', limitedNumber: '2和7' } }。响应头带 no-cache，
 * 说明规则按天变，不做任何缓存，每次进入地图页重新拉一次。
 *
 * 【背景透明、不压地图】整块不带任何底色（连半透明遮罩都不要），
 * 只有左侧一条品牌色竖线 + 淡阴影拖住文字，保证压在路网上仍可读，
 * 同时不遮住下方路口与 POI。任何底色都会在地图上切出一块"补丁"；
 * 为了在浅色/卫星底图上都读得清，文字加一层方向性的暗色投影当描边。
 *
 * 【失败就整块不渲染】拿不到规则时不显示占位文案：一条"限行信息加载中"常驻
 * 在地图上比没有更碍事，限行规则本身也不是导航必需信息。
 */

import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { makeLogger } from '../utils/AppLog'
import { FixedConfig } from '../config/FixedConfig'
import {
  COLOR_ACCENT,
  COLOR_STATUS_WARNING,
  COLOR_TEXT_HALO,
  COLOR_TEXT_PRIMARY,
  TEXT_CAPTION_SMALL,
  TEXT_NAV
} from '../utils/AppTheme'

const log = makeLogger('TrafficRule')

/** 接口成功码 */
const CODE_OK: number = 200

/** 接口响应外层结构 */
interface RuleResponse {
  code?: number
  msg?: string
  data?: RuleData
}

/** 接口 data 段 */
interface RuleData {
  /** 限行日期，如「2026年11月11日」 */
  limitedTime?: string
  /** 星期，如「星期三」 */
  limitedWeek?: string
  /** 受限尾号，如「2和7」；节假日不限行时可能为空 */
  limitedNumber?: string
}

/** 限行提示状态 */
export enum TrafficRuleState {
  /** 尚未取到（不渲染） */
  LOADING = 0,
  /** 今日限行 */
  LIMITED = 1,
  /** 今日不限行（含节假日接口返回空尾号） */
  FREE = 2,
  /** 取数失败（不渲染） */
  FAILED = 3
}

/**
 * 拉取今日限行规则。
 *
 * 永不抛异常：失败一律折成 FAILED，调用方按"不渲染"处理。
 */
export class TrafficRuleService {
  async fetchToday(): Promise<TrafficRuleData> {
    if (!FixedConfig.TRAFFIC_RULE_ENABLED || FixedConfig.TRAFFIC_RULE_URL === '') {
      return TrafficRuleData.failed()
    }
    const request: http.HttpRequest = http.createHttp()
    try {
      const resp: http.HttpResponse = await request.request(FixedConfig.TRAFFIC_RULE_URL, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: FixedConfig.TRAFFIC_RULE_TIMEOUT_MS,
        // 只有 connectTimeout 时，连接成功后读取可以无限挂起，必须补读超时
        readTimeout: FixedConfig.TRAFFIC_RULE_TIMEOUT_MS,
        // 接口是实时数据，允许走系统 HTTP 缓存反而会拿到过期规则
        usingCache: false
      })
      if (resp.responseCode !== http.ResponseCode.OK) {
        log.w('rule http code ' + resp.responseCode)
        return TrafficRuleData.failed()
      }
      const body: string = typeof resp.result === 'string' ? resp.result : ''
      return TrafficRuleData.parse(body)
    } catch (err) {
      const e: BusinessError = err as BusinessError
      log.w('rule request failed: ' + String(e.code) + ' ' + String(e.message))
      return TrafficRuleData.failed()
    } finally {
      request.destroy()
    }
  }
}

/** 一次取数的结果 */
export class TrafficRuleData {
  state: TrafficRuleState = TrafficRuleState.LOADING
  /** 受限尾号，如「2和7」；不限行时为空串 */
  numbers: string = ''
  /** 星期，如「星期三」 */
  week: string = ''

  static failed(): TrafficRuleData {
    const d: TrafficRuleData = new TrafficRuleData()
    d.state = TrafficRuleState.FAILED
    return d
  }

  /** 解析响应体；结构不符按失败处理，不猜 */
  static parse(body: string): TrafficRuleData {
    const d: TrafficRuleData = new TrafficRuleData()
    if (body === '') {
      d.state = TrafficRuleState.FAILED
      return d
    }
    try {
      const resp: RuleResponse = JSON.parse(body) as RuleResponse
      if (resp.code !== CODE_OK || resp.data === undefined) {
        log.w('rule body unexpected: ' + body.substring(0, 120))
        d.state = TrafficRuleState.FAILED
        return d
      }
      const data: RuleData = resp.data
      // 必要字段缺失（{"code":200,"data":{}}）不能按"今日不限行"展示——
      // 接口异常时这样显示等于告诉用户一个没验证过的结论
      if (typeof data.limitedTime !== 'string' || typeof data.limitedWeek !== 'string'
        || typeof data.limitedNumber !== 'string' || data.limitedWeek.trim().length === 0) {
        log.w('rule data incomplete: ' + body.substring(0, 120))
        d.state = TrafficRuleState.FAILED
        return d
      }
      // 日期必须与当天一致：接口若返回旧日期的缓存数据，
      // "昨天限行 2 和 7"会被当成今天的规则展示。
      //
      // 【比较的是日期分量，不是整串】接口按月内两位补零返回「2026年12月01日」，
      // 本地按日期数字拼出「2026年12月1日」，整串相等比较在每月 1~9 日必然失配，
      // 表现为限行提示整块消失（12-01 实测命中）。归一化后只比年/月/日三个数。
      const gotKey: string = TrafficRuleData.dayKey(data.limitedTime)
      if (gotKey === '' || gotKey !== TrafficRuleData.dayKey(TrafficRuleData.todayText())) {
        log.w('rule date mismatch: got ' + data.limitedTime
          + ' expect ' + TrafficRuleData.todayText())
        d.state = TrafficRuleState.FAILED
        return d
      }
      d.week = data.limitedWeek.trim()
      const num: string = data.limitedNumber.trim()
      d.numbers = num
      // 尾号为空即今日不限行（节假日接口会给空）
      d.state = num === '' ? TrafficRuleState.FREE : TrafficRuleState.LIMITED
      log.i('rule ' + d.week + ' ' + num)
    } catch (e) {
      log.w('rule parse failed: ' + body.substring(0, 120))
      d.state = TrafficRuleState.FAILED
    }
    return d
  }

  /** 北京规则固定按 UTC+8 取日，避免设备跨时区后把昨天/明天当今天。 */
  private static todayText(): string {
    const beijing: Date = new Date(Date.now() + 8 * 60 * 60 * 1000)
    return beijing.getUTCFullYear() + '年' + (beijing.getUTCMonth() + 1) + '月'
      + beijing.getUTCDate() + '日'
  }

  /**
   * 日期归一化：抽出年/月/日三段数字，月日去掉前导零后拼成比较键。
   *
   * 接口补零（12月01日）、本地不补零（12月1日）都要落到同一个键上。
   * 拆不出三段返回空串，调用方按失配处理——宁可不出提示，也不展示没核实的规则。
   */
  private static dayKey(text: string): string {
    const parts: string[] = []
    let cur: string = ''
    for (let i = 0; i < text.length; i++) {
      const ch: string = text.charAt(i)
      if (ch >= '0' && ch <= '9') {
        cur += ch
      } else if (cur !== '') {
        parts.push(cur)
        cur = ''
      }
    }
    if (cur !== '') {
      parts.push(cur)
    }
    if (parts.length < 3) {
      return ''
    }
    const year: number = Number(parts[0])
    const month: number = Number(parts[1])
    const day: number = Number(parts[2])
    if (!Number.isFinite(year) || !Number.isFinite(month) || !Number.isFinite(day)) {
      return ''
    }
    return year + '-' + month + '-' + day
  }
}

/** 全局单例 */
export const trafficRuleService: TrafficRuleService = new TrafficRuleService()

@Component
export struct TrafficRuleTip {
  /** 受限尾号；空串表示不限行 */
  @Prop numbers: string = ''
  /** 星期文案，为空时不显示 */
  @Prop week: string = ''

  build() {
    Row() {
      // 品牌色竖线：既是视觉锚点，也代替底色把文字从路网上"拎"出来
      Row()
        .width(3)
        .height(14)
        .borderRadius(2)
        .backgroundColor(this.numbers === '' ? COLOR_STATUS_WARNING : COLOR_ACCENT)
        .margin({ right: 6 })

      Text(this.numbers === '' ? '今日不限行' : '今日限行 ' + this.numbers)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(this.numbers === '' ? COLOR_STATUS_WARNING : COLOR_TEXT_PRIMARY)
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textShadow(this.textHalo())

      if (this.week !== '') {
        Text(this.week)
          .fontSize(TEXT_NAV)
          .fontColor(COLOR_TEXT_PRIMARY)
          .opacity(0.8)
          .maxLines(1)
          .margin({ left: 6 })
          .textShadow(this.textHalo())
      }
    }
    .alignItems(VerticalAlign.Center)
    .padding({ left: 4, right: 2, top: 2, bottom: 2 })
    // 纯展示：不吃触摸，地图拖动照样能从这块区域开始
    .hitTestBehavior(HitTestMode.None)
  }

  /**
   * 光圈：给正文色文字描一圈与自身相反的浅环，代替底板。
   *
   * 【文字色必须跟着主题走】浅色模式正文是深色、深色模式正文是白色，
   * 两种模式下字的对比方向正好相反。所以这里不能用固定色——浅色模式压深色卫星图
   * 会糊、深色模式压浅灰路面同样会糊，只能各配各的光环：
   *   浅色模式：深字 → 描一圈白，压在深色卫星图/深绿植被上边缘不丢；
   *   深色模式：白字 → 描一圈暗，压在浅灰路面/浅色楼顶上边缘不丢。
   * 是"描边"而不是"阴影"，所以不带方向偏移，半径也压小，只勾轮廓不糊字。
   */
  private textHalo(): ShadowOptions {
    return { radius: 2.5, color: COLOR_TEXT_HALO, offsetX: 0, offsetY: 0 }
  }
}
