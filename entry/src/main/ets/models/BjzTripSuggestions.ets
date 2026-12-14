/** 公开自驾路线只用于提示。实际进京道路取决于出发地和路线，办证代码须另行核实。 */
export interface BjzTripSuggestion {
  district: string
  address: string
  roadName: string
}

// 参考北京市政府公开的景区自驾路线。只在首办表单中提供选择，不作为自动续办资料。
const DESTINATIONS: BjzTripSuggestion[] = [
  { district: '平谷区', address: '金海湖镇金海湖景区', roadName: '京平高速' },
  { district: '密云区', address: '古北口镇司马台村古北水镇', roadName: '京承高速' },
  { district: '大兴区', address: '榆垡镇北京野生动物园', roadName: '大广高速' }
]

export function suggestOuterTrip(previous: string = ''): BjzTripSuggestion {
  const choices = DESTINATIONS.filter((item: BjzTripSuggestion): boolean => item.address !== previous)
  return choices[Math.floor(Math.random() * choices.length)]
}

export function suggestedRoad(district: string, address: string): string {
  const hit = DESTINATIONS.find((item: BjzTripSuggestion): boolean => item.district === district.trim()
    && item.address === address.trim())
  return hit?.roadName ?? ''
}
