/** 公开自驾路线只用于提示。实际进京道路取决于出发地和路线，办证代码须另行核实。 */
export interface BjzTripSuggestion {
  district: string
  /** 进京地区代码（官方字典未公开，参考地不预填，由用户核对填写） */
  districtCode: string
  address: string
  /** 高德坐标（GCJ02） */
  longitude: number
  latitude: number
  /** 百度坐标（BD09） */
  mapLongitude: number
  mapLatitude: number
  reasonLabel: string
  reasonCode: string
  roadName: string
  /** 道路代码（官方字典未公开，参考地不预填，由用户核对填写） */
  roadCode: string
}

// 参考北京市政府公开的景区自驾路线。只在首办表单中提供选择，不作为自动续办资料。
// 坐标来源：腾讯地图 POI（GCJ02 高德）；百度坐标为 GCJ02→BD09 标准算法换算；
// 古北水镇为 WGS84→GCJ02→BD09 换算。坐标取景区中心点，仅供填表参考。
const DESTINATIONS: BjzTripSuggestion[] = [
  {
    district: '平谷区', districtCode: '', address: '金海湖镇金海湖景区',
    longitude: 117.300947, latitude: 40.180677, mapLongitude: 117.307551, mapLatitude: 40.186320,
    reasonLabel: '自驾旅游', reasonCode: '01', roadName: '京平高速', roadCode: ''
  },
  {
    district: '密云区', districtCode: '', address: '古北口镇司马台村古北水镇',
    longitude: 117.282771, latitude: 40.655139, mapLongitude: 117.289329, mapLatitude: 40.660914,
    reasonLabel: '自驾旅游', reasonCode: '01', roadName: '京承高速', roadCode: ''
  },
  {
    district: '大兴区', districtCode: '', address: '榆垡镇北京野生动物园',
    longitude: 116.334687, latitude: 39.495958, mapLongitude: 116.341315, mapLatitude: 39.501627,
    reasonLabel: '自驾旅游', reasonCode: '01', roadName: '大广高速', roadCode: ''
  }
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
