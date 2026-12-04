/**
 * 京行 - 一次性使用提示的开关
 *
 * 只记"这条提示给用户看过没有"，本机 Preferences 存一个布尔值。
 * 提示文案与卡片在页面里（components/StartupNoticeCard.ets），这里只管开关。
 *
 * 【为什么不并进 RouteLearningService】提示是"界面有没有打过招呼"，
 * 学习数据是"学到了什么"，两件事。混在一起会让一次 UI 操作改写学习记录。
 *
 * 【读盘失败宁可不打扰】store 为空（初始化失败）时一律当作"不给看"，
 * 否则会变成每次启动都弹一遍，比不提示更烦人。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0100
const TAG: string = 'OnboardingTip'

const STORE_NAME: string = 'jingxing_onboarding'
/** "规划失败可手动加途经点"提示是否已展示 */
const KEY_VIA_TIP: string = 'viaTipShown'

export class OnboardingTipService {
  private store: preferences.Preferences | null = null
  private ready: Promise<void> | null = null
  /** 内存态：本次启动内已展示过就不再给 */
  private viaTipShown: boolean = false

  init(context: common.Context): Promise<void> {
    if (this.ready !== null) {
      return this.ready
    }
    const task: Promise<void> = this.loadFromDisk(context)
    this.ready = task
    task.catch((): void => {
      if (this.ready === task) {
        this.ready = null
        this.store = null
      }
    })
    return task
  }

  private async loadFromDisk(context: common.Context): Promise<void> {
    try {
      this.store = await preferences.getPreferences(context, STORE_NAME)
      this.viaTipShown = await this.store.get(KEY_VIA_TIP, false) as boolean
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'init failed: %{public}s', JSON.stringify(err))
      this.store = null
      this.viaTipShown = true
      throw new Error(String(err))
    }
  }

  /** 是否该展示"规划失败可加途经点"的提示 */
  shouldShowViaTip(): boolean {
    return this.store !== null && !this.viaTipShown
  }

  /**
   * 记下"已看过"。
   * 内存态先置位：即使落盘失败也不会在同一次启动里反复弹。
   */
  async markViaTipShown(): Promise<void> {
    this.viaTipShown = true
    if (this.store === null) {
      return
    }
    try {
      await this.store.put(KEY_VIA_TIP, true)
      await this.store.flush()
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'persist failed: %{public}s', JSON.stringify(err))
    }
  }
}

export const onboardingTipService: OnboardingTipService = new OnboardingTipService()
