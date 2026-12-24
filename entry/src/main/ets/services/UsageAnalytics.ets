import { common, bundleManager } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { util } from '@kit.ArkTS'
import { http } from '@kit.NetworkKit'
import { CAMERA_DATA_BASE_URL } from '../config/UpdateConfig'
import { remoteConfigService } from './RemoteConfigService'
import { privacyConsentService } from './PrivacyConsentService'

// 只接受预定义动作，不接收搜索词、点位、路线或账号参数。
export enum UsageAction {
  SEARCH = 'search',
  PLAN = 'plan',
  NAVIGATE = 'navigate',
  PERMIT = 'permit',
  FAVORITE = 'favorite',
  LARGE_FONT = 'largeFont'
}

interface UsageReport {
  installId: string
  day: string
  versionCode: number
  versionName: string
  counts: Record<string, number>
}

interface UsageState {
  current: UsageReport
  pending: boolean
  previous: UsageReport | null
}

const DAY_MS = 86400000
const OFFSET_MS = 8 * 3600000

function dayAt(ms: number): string {
  return new Date(ms + OFFSET_MS).toISOString().slice(0, 10)
}

class UsageAnalytics {
  private prefs: preferences.Preferences | null = null
  private state: UsageState | null = null
  private info: bundleManager.BundleInfo | null = null
  private opening: boolean = false
  private sending: boolean = false
  private timer: number = -1
  private midnight: number = -1
  private revision: number = 0

  private allowed(): boolean {
    return privacyConsentService.isAgreed() && remoteConfigService.isAnalyticsEnabled()
      && CAMERA_DATA_BASE_URL.startsWith('https://')
  }

  // 在启动、同意隐私政策和返回前台时，等配置刷新完成再判断是否可统计。
  foreground(ctx: common.Context): void {
    if (!this.allowed()) {
      this.stop()
      return
    }
    if (AppStorage.get<boolean>('appForeground') !== true || this.opening) {
      return
    }
    if (this.state !== null) {
      this.activate()
      return
    }
    this.opening = true
    this.open(ctx).finally((): void => { this.opening = false })
  }

  private async open(ctx: common.Context): Promise<void> {
    try {
      const prefs = await preferences.getPreferences(ctx, 'jingxing_usage')
      const info = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      if (!this.allowed() || info.versionCode <= 0 || AppStorage.get<boolean>('appForeground') !== true) {
        return
      }
      this.info = info
      this.prefs = prefs
      let id = prefs.getSync('install', '') as string
      if (!id) {
        id = util.generateRandomUUID().toLowerCase()
        prefs.putSync('install', id)
        await prefs.flush()
      }
      if (!this.allowed() || AppStorage.get<boolean>('appForeground') !== true) {
        return
      }
      const saved = prefs.getSync('daily', '') as string
      if (saved) {
        try {
          const data = JSON.parse(saved) as UsageState
          if (data.current.installId === id && data.current.counts) {
            this.state = data
          }
        } catch (_) {}
      }
      if (this.state === null) {
        this.state = { current: this.createReport(id, info), pending: true, previous: null }
      }
      this.activate()
    } catch (_) {
      // 统计不可用不能阻塞首屏，也不记录请求内容。
      this.stop()
    }
  }

  private createReport(id: string, info: bundleManager.BundleInfo): UsageReport {
    return { installId: id, day: dayAt(Date.now()), versionCode: info.versionCode,
      versionName: info.versionName, counts: {} }
  }

  private activate(): void {
    const state = this.state
    const info = this.info
    if (!state || !info || !this.allowed() || AppStorage.get<boolean>('appForeground') !== true) {
      return
    }
    const now = Date.now()
    if (state.current.day !== dayAt(now)) {
      state.previous = state.pending && state.current.day === dayAt(now - DAY_MS) ? state.current : null
      state.current = this.createReport(state.current.installId, info)
      state.pending = true
    } else if (state.current.versionCode !== info.versionCode) {
      state.current.versionCode = info.versionCode
      state.current.versionName = info.versionName
      state.pending = true
    }
    if (state.pending || state.previous) {
      this.save()
      this.schedule(800)
    }
    clearTimeout(this.midnight)
    this.midnight = setTimeout((): void => { this.activate() }, DAY_MS - (now + OFFSET_MS) % DAY_MS + 100)
  }

  record(action: UsageAction): void {
    const state = this.state
    if (!state || !this.allowed() || AppStorage.get<boolean>('appForeground') !== true) {
      return
    }
    if (state.current.day !== dayAt(Date.now())) {
      this.activate()
    }
    const counts = state.current.counts
    counts[action] = Math.min(10000, (counts[action] ?? 0) + 1)
    state.pending = true
    this.save()
    this.schedule(10000)
  }

  private save(): void {
    this.revision++
    if (this.prefs && this.state) {
      try {
        this.prefs.putSync('daily', JSON.stringify(this.state))
        this.prefs.flush().catch((): void => {})
      } catch (_) {}
    }
  }

  private schedule(delay: number): void {
    if (this.timer === -1 && !this.sending && this.allowed() && AppStorage.get<boolean>('appForeground') === true) {
      this.timer = setTimeout((): void => {
        this.timer = -1
        this.send().catch((): void => {})
      }, delay)
    }
  }

  background(): void {
    clearTimeout(this.midnight)
    clearTimeout(this.timer)
    this.timer = -1
    this.send().catch((): void => {})
  }

  private stop(): void {
    clearTimeout(this.midnight)
    clearTimeout(this.timer)
    this.timer = -1
    this.state = null
    this.revision++
  }

  private async send(): Promise<void> {
    const state = this.state
    if (this.sending || !state || !this.allowed() || (!state.pending && !state.previous)) {
      return
    }
    const previous = state.previous
    const revision = this.revision
    let request: http.HttpRequest | null = null
    this.sending = true
    let retry = 60000
    try {
      request = http.createHttp()
      const response = await request.request(CAMERA_DATA_BASE_URL + '/api/analytics/report', {
        method: http.RequestMethod.POST, header: { 'Content-Type': 'application/json' },
        extraData: JSON.stringify(previous ?? state.current), usingCache: false,
        connectTimeout: 4000, readTimeout: 4000, expectDataType: http.HttpDataType.STRING
      })
      if (this.state !== state || !this.allowed()) {
        return
      }
      if (previous && (response.responseCode === 400 || response.responseCode === 403)) {
        // 旧版本的补报可能超出新版本放量范围，不能挡住当天的正常上报。
        state.previous = null
        this.save()
        retry = 800
        return
      }
      if (response.responseCode === 403 || response.responseCode === 400) {
        this.stop()
        return
      }
      if (response.responseCode === 200) {
        if (previous && state.previous === previous) {
          state.previous = null
        } else if (revision === this.revision) {
          state.pending = false
        }
        this.save()
        retry = previous ? 800 : 10000
      }
    } catch (_) {
      // 离线时保留累计值，下次发送同一份快照也不会重复计数。
    } finally {
      request?.destroy()
      this.sending = false
      if (this.state && (this.state.pending || this.state.previous)) {
        this.schedule(retry)
      }
    }
  }
}

export const usageAnalytics = new UsageAnalytics()
