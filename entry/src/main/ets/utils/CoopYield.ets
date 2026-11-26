/**
 * 京行 - 主线程让帧工具 + 长块检测
 *
 * 【为什么需要】路线规划里的"点位比对 / 图搜索 / 规避评估"都是同步纯计算。
 * ArkUI 的 LoadingProgress 是主线程驱动的属性动画：主线程在跑这些循环时
 * 一帧都产不出来，用户看到的就是"转圈图标卡住 / 卡帧"。
 * 唯一能让动画继续转的办法，是把同步块拆断，把控制权交回事件循环一次。
 *
 * 【为什么是 setTimeout 不是 Promise.resolve】后者只是微任务，仍在同一轮
 * 事件循环里排队，渲染管线不会插进来；setTimeout 才是新的宏任务，能让出一帧。
 *
 * 【长块检测】"让了帧还是卡"通常意味着某一段仍然太长（>3 帧）。这里顺带记录
 * 每段从上次让出到本次让出的耗时，超过 SLOW_BLOCK_MS 就打一条 warn，
 * 带上该段的 tag——不用再靠猜是哪一段卡的，直接看日志。
 */

import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0100
const TAG: string = 'CoopYield'

/** 距上次让出不足这个值就不再让：低于一帧的间隔让了也画不出新帧，只会白付定时器开销 */
const MIN_YIELD_INTERVAL_MS: number = 16
/** 单段超过这个时长就打慢块日志（约 3 帧 @60Hz）：低于它的块用户基本感知不到 */
const SLOW_BLOCK_MS: number = 48

let lastYieldAt: number = 0
/** 上一次让出时登记的 tag：描述"从那一刻起开始跑的那一段" */
let lastTag: string = 'plan-start'

/**
 * 无条件让出一帧（用于"紧接着就是一大段同步计算"的位置）。
 * @param tag 这段计算的短标签，只用于慢块日志
 */
export function yieldToUi(tag: string = ''): Promise<void> {
  lastYieldAt = Date.now()
  lastTag = tag
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, 0)
  })
}

/**
 * 按帧预算让出：距上次让出已满一帧才真的让，同时检查上一段是否跑超。
 *
 * 【为什么要有这个版本】循环里每轮都调一次，但很多轮次本身只有几毫秒；
 * 无条件 setTimeout 的固定开销（几毫秒 × 几十轮）会把总时长明显拖长。
 * 这里用"累计够一帧才让"的方式，既保证每秒有足够多帧，又不为碎块付开销。
 *
 * @param tag 接下来这段计算的短标签（慢块日志会带上它）
 */
export async function yieldToUiIfDue(tag: string = ''): Promise<void> {
  const now: number = Date.now()
  const gap: number = now - lastYieldAt
  if (gap >= SLOW_BLOCK_MS) {
    hilog.warn(DOMAIN, TAG, '%{public}s', 'slow block ' + gap + 'ms in [' + lastTag + ']')
  }
  if (gap < MIN_YIELD_INTERVAL_MS) {
    return
  }
  await yieldToUi(tag)
}

/** 规划开始前重置计时基准，避免把两次规划之间的空闲算进第一段 */
export function resetYieldClock(tag: string): void {
  lastYieldAt = Date.now()
  lastTag = tag
}
