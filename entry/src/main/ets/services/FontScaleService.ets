import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { makeLogger } from '../utils/AppLog'

const log = makeLogger('FontScale')
const KEY = 'largeFont'
const LARGE_SCALE = 1.45

class FontScaleService {
  private app?: common.ApplicationContext
  private systemScale: number = 1
  private active: boolean = false
  private overridden: boolean = false

  get enabled(): boolean {
    return this.active
  }

  init(context: common.UIAbilityContext): void {
    if (this.app) {
      return
    }
    const app = context.getApplicationContext()
    this.app = app
    this.systemScale = context.config.fontSizeScale ?? 1
    try {
      // 应用覆盖字号后仍需记录系统变化，关闭时恢复最新的系统字号。
      app.onSystemConfigurationUpdated({
        onFontSizeScaleUpdated: (scale: number): void => {
          this.systemScale = scale
          if (this.overridden) {
            try {
              app.setFontSizeScale(this.active ? LARGE_SCALE : scale)
            } catch (err) {
              log.w('system font update failed ' + String(err))
            }
          }
        }
      })
    } catch (err) {
      log.w('font observer failed ' + String(err))
    }
    try {
      if (preferences.getPreferencesSync(app, { name: 'display' }).getSync(KEY, false) === true) {
        app.setFontSizeScale(LARGE_SCALE)
        this.active = true
        this.overridden = true
      }
    } catch (err) {
      log.w('restore font failed ' + String(err))
    }
  }

  setEnabled(enabled: boolean): boolean {
    if (!this.app || enabled === this.active) {
      return enabled === this.active
    }
    try {
      const prefs = preferences.getPreferencesSync(this.app, { name: 'display' })
      prefs.putSync(KEY, enabled)
      try {
        prefs.flushSync()
        this.app.setFontSizeScale(enabled ? LARGE_SCALE : this.systemScale)
      } catch (err) {
        prefs.putSync(KEY, this.active)
        prefs.flushSync()
        throw new Error(String(err))
      }
      this.active = enabled
      this.overridden = true
      return true
    } catch (err) {
      log.w('change font failed ' + String(err))
      return false
    }
  }
}

export const fontScaleService = new FontScaleService()
