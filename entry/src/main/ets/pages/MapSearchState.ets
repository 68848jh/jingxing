import { SearchHistoryItem } from '../services/SearchHistoryService'

export interface SearchUiState {
  searchHistoryVisible: boolean
  searchExpanded: boolean
  searchHistoryItems: SearchHistoryItem[]
  editingEnd: string
  editingText: string
  editSuggestions: Array<string>
}

export function updateSearchHistoryBoard(
  state: SearchUiState,
  items: Array<SearchHistoryItem>
): void {
  state.searchHistoryItems = items
  // 【不再顺手改 visible】可见性只能由用户意图决定：
  //   - 用户点开搜索框 → 显示面板
  //   - 用户提交搜索 / 点地图空白 / 选中点位 → 收起面板（collapseSearch）
  // 这里只更新数据。旧逻辑"有历史就显示"会在异步 record 完成回调里把
  // collapseSearch 刚设置的 false 覆盖回 true——历史面板关不掉的 bug 就来自这里。
}

export function hideSearchHistory(state: SearchUiState): void {
  state.searchHistoryVisible = false
}

export function resetSearchHistory(state: SearchUiState): void {
  state.searchHistoryItems = []
  state.searchHistoryVisible = false
}

export function setEndpointEditorState(
  state: SearchUiState,
  which: string,
  text: string,
  suggestions: Array<string>
): void {
  state.editingEnd = which
  state.editingText = text
  state.editSuggestions = suggestions
}

export function clearEndpointEditorState(state: SearchUiState): void {
  state.editingEnd = ''
  state.editingText = ''
  state.editSuggestions = []
}
