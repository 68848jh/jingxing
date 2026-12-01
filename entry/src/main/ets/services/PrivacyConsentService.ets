/**
 * 京行 - 隐私政策同意状态
 *
 * 【为什么必须有这道门禁】应用市场审核 7.5：用户同意隐私政策前，应用不得
 * 申请权限、不得获取任何个人信息。地图的"我的位置"图层会驱动系统定位，
 * 所以定位能力必须等用户点了「同意」才允许打开。
 *
 * 【状态初值必须是"未同意"】Preferences 是异步读的，进程起来后几十毫秒内
 * 状态还没落定。这段时间一律按未同意处理——宁可少做（不定位），也不能抢跑，
 * 抢跑一次就够审核判违规。
 *
 * 【两道闸】本服务负责"状态"，真正的拦截在：
 *   1) LocationService.getCurrentLocation 最前面——所有定位请求的唯一入口；
 *   2) MapEngine.applyMyLocationLayer——定位图层会自己驱动系统定位。
 * 两处都必须查，只查一处会留缺口。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('PrivacyConsent')

/** AppStorage 键：隐私政策是否已同意。页面用 @StorageProp 监听它做联动。 */
export const KEY_PRIVACY_AGREED: string = 'privacyAgreed'

/**
 * AppStorage 键：同意状态是否已从磁盘读出。
 *
 * 【为什么需要它】privacyAgreed 初值是 false，读盘是异步的。若页面直接按
 * privacyAgreed 判断要不要弹窗，已同意的老用户每次启动都会看到弹窗闪一下。
 * 页面必须等这个标志为 true 再决定弹不弹。
 */
export const KEY_PRIVACY_READY: string = 'privacyReady'

/** 存储文件名与键名。键名带版本号：条款实质性变更时换 v2，老用户会被重新询问。 */
const PREF_NAME: string = 'privacy_consent'
const PREF_KEY: string = 'agreed_v1'

class PrivacyConsentServiceImpl {
  private ready: boolean = false
  private agreed: boolean = false
  private prefs: preferences.Preferences | null = null

  /** 同步读。初始化完成前恒为 false（见文件头说明）。 */
  isAgreed(): boolean {
    return this.agreed
  }

  /**
   * 读持久化状态。只应在启动早期调用一次，重复调用无副作用。
   * 失败不抛：读不出来就按未同意处理，用户重新同意一次即可。
   */
  async init(context: common.Context): Promise<void> {
    if (this.ready) {
      return
    }
    try {
      this.prefs = await preferences.getPreferences(context, PREF_NAME)
      this.agreed = this.prefs.getSync(PREF_KEY, false) as boolean
    } catch (err) {
      log.e('read consent failed, treat as not agreed: ' + String(err))
      this.agreed = false
    }
    this.ready = true
    // 无论读到什么都要广播一次：页面靠这个值决定要不要定位
    AppStorage.setOrCreate(KEY_PRIVACY_AGREED, this.agreed)
    // 最后置就绪标志：页面监听到它才会判断"要不要弹窗"，
    // 保证弹窗判断看到的一定是读盘后的真实值。
    AppStorage.setOrCreate(KEY_PRIVACY_READY, true)
    log.evt('consent', 'agreed=' + String(this.agreed))
  }

  /**
   * 用户点了「同意并继续」。
   *
   * 先写内存与 AppStorage 再落盘：落盘失败也不能让用户卡在弹窗里——
   * 内存态已同意，本次会话的定位能力正常，下次启动最多再问一次。
   */
  async agree(): Promise<void> {
    this.agreed = true
    AppStorage.setOrCreate(KEY_PRIVACY_AGREED, true)
    log.evt('consent', 'user agreed')
    const p: preferences.Preferences | null = this.prefs
    if (p === null) {
      return
    }
    try {
      await p.put(PREF_KEY, true)
      await p.flush()
    } catch (err) {
      log.e('persist consent failed: ' + String(err))
    }
  }
}

/** 全局单例 */
export const privacyConsentService: PrivacyConsentServiceImpl = new PrivacyConsentServiceImpl()
