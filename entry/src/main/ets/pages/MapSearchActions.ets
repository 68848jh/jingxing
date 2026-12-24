import { MapEngine } from '../map/MapEngine'
import { BusinessError } from '@kit.BasicServicesKit'
import { BEIJING_ZOOM } from '../map/MapEngine'
import { GeoPoint, MapMarkerData, MapMarkerProvider, MarkerFetchResult } from '../models/MapDataSource'
import { BEIJING_LANDMARKS, LandmarkEntry, landmarkPoint } from '../models/ViolationSmsParser'
import { SearchHistoryItem, searchHistoryService } from '../services/SearchHistoryService'
import { usageAnalytics, UsageAction } from '../services/UsageAnalytics'
import { makeLogger } from '../utils/AppLog'
import { SearchUiState, updateSearchHistoryBoard, hideSearchHistory, resetSearchHistory } from './MapSearchState'
import { dismissSelectedMarkerState } from './MapSelectionState'
import {
  MapPlaceActionHost,
  buildLandmarkSearchResult,
  focusSearchResult,
  searchPlaceFallback
} from './MapPlaceActions'

const log = makeLogger('MapSearchActions')

/**
 * 搜索框输入与历史。
 * 继承 MapPlaceActionHost：搜索的兜底路径与结果聚焦都复用 MapPlaceActions 的实现，
 * 不继承就得把同一批字段再声明一遍（两处必然漂移）。
 */
export interface SearchActionHost extends SearchUiState, MapPlaceActionHost {
  markerProvider: MapMarkerProvider
  searchText: string
  selectMarker(data: MapMarkerData, compact: boolean, placeOnly?: boolean): void
  refreshSearchHistory(): void
  /** 收起搜索框 + 历史面板：搜索命中目标后由系统调用，把屏幕还给地图与信息卡 */
  collapseSearch(): void
}

/** 刷新搜索历史候选：输入为空 → 全部历史；有输入 → 匹配项（前缀优先） */
export function refreshHistory(host: SearchActionHost): void {
  updateSearchHistoryBoard(host, searchHistoryService.suggest(host.editingEnd ? host.editingText : host.searchText))
}

/**
 * 输入变化：历史候选跟着变（空输入回落到全部历史，而不是清空面板）。
 *
 * 【可见性由本函数显式控制】用户敲字 = 明确想看到候选：有匹配项就显示，
 * 没匹配项就收起（不能给用户看着一个空面板）。updateSearchHistoryBoard
 * 只更新数据，不再越权改 visible（避免异步 record 回调覆盖 collapseSearch）。
 */
export function changeSearchText(host: SearchActionHost, value: string): void {
  // 切换标签时清空关键词也会触发监听，不能打开历史或覆盖起终点候选。
  if (!host.searchExpanded || host.editingEnd) {
    hideSearchHistory(host)
    return
  }
  const items: SearchHistoryItem[] = searchHistoryService.suggest(value)
  updateSearchHistoryBoard(host, items)
  host.searchHistoryVisible = items.length > 0
}

/** 点选一条历史：立即按该词搜索 */
export function pickSearchHistory(host: SearchActionHost, item: SearchHistoryItem): void {
  hideSearchHistory(host)
  submitSearch(host, item.text)
}

/** 删除单条历史 */
export function removeSearchHistory(host: SearchActionHost, key: string): void {
  searchHistoryService.remove(key).then((ok: boolean): void => {
    if (ok) {
      host.refreshSearchHistory()
    } else {
      host.showToast('搜索历史删除失败，请重试', true)
    }
  }).catch((err: Object): void => {
    log.e('remove search history failed: ' + String(err))
    host.showToast('搜索历史删除失败，请重试', true)
  })
}

/** 清空全部历史 */
export function clearSearchHistory(host: SearchActionHost): void {
  searchHistoryService.clear().then((ok: boolean): void => {
    if (ok) {
      resetSearchHistory(host)
    } else {
      host.showToast('搜索历史清空失败，请重试', true)
    }
  }).catch((err: Object): void => {
    log.e('clear search history failed: ' + String(err))
    host.showToast('搜索历史清空失败，请重试', true)
  })
}

/**
 * 搜索提交：三级查找。
 * 1) 内置点位数据集（监控/检查站）→ 弹信息卡并移动相机；
 * 2) 内置地标库 → 移动相机；
 * 3) Map Kit 地点检索（site.searchByText）兜底 → 支持任意地点输入，
 *    这是地图应用的默认搜索能力，不再局限于内置数据；
 * 未命中如实提示。空关键字视为清空：收起信息卡，不提示。
 */
export function submitSearch(host: SearchActionHost, keyword: string): void {
  const kw: string = keyword.trim()
  if (kw.length === 0) {
    dismissSelectedMarkerState(host)
    return
  }
  // 用户按下搜索就已经表达完意图：地图视野与信息卡是主角，搜索框与历史面板
  // 没必要再压屏。系统替用户收起（用户也可在搜索框 ✕ 手动清空内容）。
  // 注意：搜索词不清空——用户可能只是想看看结果，再点回搜索还想继续编辑。
  host.collapseSearch()
  usageAnalytics.record(UsageAction.SEARCH)

  // 有实际搜索动作才记历史：空词、纯空格不算（清空搜索框不该污染历史）
  searchHistoryService.record(kw).then((ok: boolean): void => {
    if (ok) {
      host.refreshSearchHistory()
    } else {
      host.showToast('搜索历史保存失败', true)
    }
  }).catch((err: Object): void => {
    log.e('record search history failed: ' + String(err))
    host.showToast('搜索历史保存失败', true)
  })
  if (!host.engine.isReady()) {
    host.showToast('地图尚未就绪，暂时无法搜索', true)
    return
  }
  host.markerProvider.fetchMarkers(null, BEIJING_ZOOM)
    .then((result: MarkerFetchResult): void => {
      if (result.available) {
        for (let i = 0; i < result.markers.length; i++) {
          const m: MapMarkerData = result.markers[i]
          if (m.title.indexOf(kw) >= 0 || m.subtitle.indexOf(kw) >= 0) {
            host.selectMarker(m, false)
            host.showToast('已定位点位：' + m.title, false)
            focusSearchResult(host, m.position, 14)
            return
          }
        }
      }
      const lm: LandmarkEntry | null = searchLandmarkByKeyword(kw)
      if (lm !== null) {
        host.selectMarker(buildLandmarkSearchResult(lm), true)
        host.showToast('已定位地标：' + lm.name, false)
        focusSearchResult(host, landmarkPoint(lm, ''), 13)
        return
      }
      // 内置数据未命中：Map Kit 地点检索兜底（任意地点）
      searchPlaceFallback(host, kw).catch((err: BusinessError): void => {
        log.e('place search unexpected: ' + String(err))
        host.showToast('搜索失败，请重试', true)
      })
    })
    .catch((err: BusinessError): void => {
      log.e('search fetch unexpected: ' + String(err))
      host.showToast('搜索失败，请重试', true)
    })
}

/** 在内置地标库中按关键字匹配（双向子串，长名优先） */
function searchLandmarkByKeyword(kw: string): LandmarkEntry | null {
  let best: LandmarkEntry | null = null
  for (let i = 0; i < BEIJING_LANDMARKS.length; i++) {
    const lm: LandmarkEntry = BEIJING_LANDMARKS[i]
    if (kw.indexOf(lm.name) >= 0 || lm.name.indexOf(kw) >= 0) {
      if (best === null || lm.name.length > best.name.length) {
        best = lm
      }
    }
  }
  return best
}

/** 搜索结果位置（供外部按需要取用，避免各处重复构造） */
export function landmarkPosition(lm: LandmarkEntry): GeoPoint {
  return landmarkPoint(lm, '')
}
