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
  state.searchHistoryVisible = items.length > 0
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
