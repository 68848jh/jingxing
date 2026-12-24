import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { makeLogger } from '../utils/AppLog'
import { diagFlush, initDiag } from '../utils/DiagnosticLog'
import { startCrashWatch } from '../utils/CrashGuard'
import { remoteConfigService } from '../services/RemoteConfigService'
import { usageAnalytics } from '../services/UsageAnalytics'
import { fontScaleService } from '../services/FontScaleService'
import { bjzRenewService } from '../services/BjzRenewService'

const log = makeLogger('EntryAbility')

export default class EntryAbility extends UIAbility {
  /**
   * 诊断日志必须在最前面初始化：后面的任何一次 log 都要能落盘。
   * 崩溃 watcher 紧随其后——注册越早，越不容易漏掉上一次的崩溃事件。
   */
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    initDiag(this.context)
    startCrashWatch()
    fontScaleService.init(this.context)
    // 前后台信号初值：进程刚起来必然在前台。地图页 @StorageProp 监听这个槽位，
    // 退后台时据此关掉连续定位与方向传感器（见 MapEngine.setForeground）。
    AppStorage.setOrCreate('appForeground', true)
    // 启动事件必记：判断"是不是每次冷启动都崩"、复现时间点对不对，全靠它
    log.evt('launch', 'reason=' + String(launchParam.launchReason))
  }

  onDestroy(): void {
    log.i('onDestroy')
    // 退出前把缓冲写掉，否则最后几秒的日志会丢
    diagFlush()
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    log.i('onWindowStageCreate')

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        log.e('load content failed: ' + err.code + ' ' + String(err.message))
        return
      }
      log.i('content loaded')
    })

    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET)
    } catch (err) {
      const e = err as Error
      log.e('set colorMode failed: ' + String(e.message))
    }
  }

  onWindowStageDestroy(): void {
    log.i('onWindowStageDestroy')
    diagFlush()
  }

  onForeground(): void {
    log.i('onForeground')
    // 回前台：恢复地图的连续定位图层（退后台时被关掉）
    AppStorage.setOrCreate('appForeground', true)
    // 已同意隐私政策后，回前台按 ttlSeconds 冷却静默刷新远程配置
    if (AppStorage.get<boolean>('privacyAgreed') === true) {
      remoteConfigService.init(this.context)
        .then((): Promise<boolean> => remoteConfigService.refresh(false))
        .catch((err: Object): boolean => {
          log.w('foreground remote config refresh failed: ' + String(err))
          return false
        })
        .then((): void => {
          usageAnalytics.foreground(this.context)
          if (AppStorage.get<boolean>('bjzServicesReady') === true && remoteConfigService.isPermitEnabled()) {
            bjzRenewService.autoRenewIfDue().then((result): void => {
              log.i('bjz foreground check outcome=' + String(result.outcome))
            }).catch((err: Object): void => {
              log.w('bjz foreground check failed: ' + String(err))
            })
          }
        })
    }
  }

  onBackground(): void {
    log.i('onBackground')
    // 退后台：先广播前后台状态，地图页据此关掉"我的位置"图层——
    // 连续定位与方向跟随会持有定位/传感器资源，无长时任务保活时属于审核红线
    AppStorage.setOrCreate('appForeground', false)
    usageAnalytics.background()
    // 切后台是最安全的落盘时机：用户走了，进程随时可能被回收
    diagFlush()
  }
}
