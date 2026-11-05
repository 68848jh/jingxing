/**
 * 京行地图 - 角色服务（管理员模式）
 *
 * 管理员模式用于控制地图页写操作入口的可见性：
 * "加标记 / 违法短信解析 / 编辑标记点 / 删除标记点"仅管理员可见，
 * 普通用户不渲染这些入口。
 *
 * 【能力边界，请诚实看待】
 *   - 本应用无账号体系与服务器，管理员身份只能做客户端本地认定：
 *     口令核对通过后写入 AppStorage 并持久化到本地存储，重启后保持；
 *   - 口令硬编码在客户端，可被逆向提取。它能防止普通用户误触，
 *     不能防止有意破解——需要强安全时必须接入账号/后端体系做服务端校验；
 *   - 角色经 AppStorage('userRole') 广播，各页面用 @StorageProp 响应变化。
 */

import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0700
const TAG: string = 'RoleService'

function logi(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg)
}

function logw(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg)
}

/** 普通用户角色值 */
export const ROLE_USER: string = 'user'

/** 管理员角色值 */
export const ROLE_ADMIN: string = 'admin'

/** AppStorage 键：页面用 @StorageProp('userRole') 监听角色变化 */
const STORAGE_KEY: string = 'userRole'

/** Preferences 文件名 */
const PREF_NAME: string = 'role_store'

/**
 * 管理员口令。仅客户端核对，防误触不防破解；
 * 需要强安全时必须换成账号体系，不能继续用硬编码口令。
 */
const ADMIN_PASSWORD: string = 'admin2026'

export class RoleService {
  private store: preferences.Preferences | undefined = undefined

  /** 载入本地持久化的角色并广播到 AppStorage。应用入口调用一次。 */
  init(context: common.Context): void {
    preferences.getPreferences(context, PREF_NAME)
      .then((store: preferences.Preferences): void => {
        this.store = store
        const saved: preferences.ValueType = store.getSync(STORAGE_KEY, ROLE_USER)
        const role: string = typeof saved === 'string' ? saved : ROLE_USER
        AppStorage.setOrCreate<string>(STORAGE_KEY, role)
        logi('role loaded: ' + role)
      })
      .catch((): void => {
        logw('load role failed, fallback to user')
        AppStorage.setOrCreate<string>(STORAGE_KEY, ROLE_USER)
      })
  }

  /** 当前是否管理员 */
  isAdmin(): boolean {
    return AppStorage.get<string>(STORAGE_KEY) === ROLE_ADMIN
  }

  /**
   * 用口令开启管理员模式。
   * @returns 口令是否正确；正确时角色已切换并持久化
   */
  becomeAdmin(password: string): boolean {
    if (password !== ADMIN_PASSWORD) {
      return false
    }
    AppStorage.setOrCreate<string>(STORAGE_KEY, ROLE_ADMIN)
    this.persist(ROLE_ADMIN)
    logi('admin mode on')
    return true
  }

  /** 退出管理员模式（回到普通用户） */
  exitAdmin(): void {
    AppStorage.setOrCreate<string>(STORAGE_KEY, ROLE_USER)
    this.persist(ROLE_USER)
    logi('admin mode off')
  }

  /** 把角色写入本地存储（失败不影响当前会话，仅下次启动回退为普通用户） */
  private persist(role: string): void {
    const store: preferences.Preferences | undefined = this.store
    if (store === undefined) {
      logw('persist skipped: store not ready')
      return
    }
    store.put(STORAGE_KEY, role)
      .then((): Promise<void> => {
        return store.flush()
      })
      .catch((): void => {
        logw('persist role failed')
      })
  }
}

/** 全局单例 */
export const roleService: RoleService = new RoleService()
