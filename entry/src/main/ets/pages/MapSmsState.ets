/**
 * 违法短信/路段标注的页面状态。
 *
 * 单独抽出来是为了让 MapSmsActions 的 host 接口能 extends 它，
 * 而不是把字段在 MapPage 与动作模块里各写一遍（写两遍必然漂移）。
 */
export interface SmsPanelState {
  /** 解析面板是否展开 */
  smsPanelVisible: boolean
  /** 标注点序号：id 必须每次唯一，连续标注同一路段不能撞 id */
  smsMarkerSeq: number
}

export function resetSmsPanelState(state: SmsPanelState): void {
  state.smsPanelVisible = false
}
