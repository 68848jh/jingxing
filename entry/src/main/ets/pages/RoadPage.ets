/**
 * 京行地图 - 道路查询页
 *
 * 搜索框与地图页共享关键词；支持分类筛选；结果来自 RoadService。
 * 数据源未接入时一律展示空状态，不伪造道路信息。
 */

import { PageHeader } from '../components/PageHeader'
import { SearchBar } from '../components/SearchBar'
import { EmptyState } from '../components/EmptyState'
import { RoadFilter } from '../components/RoadFilter'
import {
  ROAD_CATEGORY_OPTIONS,
  RoadCategory,
  RoadCategoryOption,
  RoadItem,
  RoadQueryResult
} from '../models/RoadModel'
import { ROAD_DATA_AVAILABLE, RoadService } from '../services/RoadService'
import {
  COLOR_ACCENT,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_TEXT_PRIMARY,
  SIZE_CARD_RADIUS,
  SIZE_INPUT_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_CHIP,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

@Component
export struct RoadPage {
  // 与地图页共享的搜索内容
  @Link searchText: string

  @State category: RoadCategory = RoadCategory.ALL
  @State filterVisible: boolean = false
  @State results: RoadItem[] = []

  aboutToAppear(): void {
    this.refresh()
  }

  private categoryLabel(): string {
    const found: RoadCategoryOption | undefined =
      ROAD_CATEGORY_OPTIONS.find((item: RoadCategoryOption) => item.value === this.category)
    return found ? found.label : ''
  }

  private async refresh(): Promise<void> {
    const result: RoadQueryResult = await RoadService.queryRoads({
      keyword: this.searchText.trim(),
      category: this.category
    })
    this.results = result.items
  }

  /** 根据数据状态生成空状态文案，区分"无数据源"与"无匹配结果" */
  private emptyTitle(): string {
    if (!ROAD_DATA_AVAILABLE) {
      return '道路数据尚未接入'
    }
    if (this.searchText.trim().length > 0 || this.category !== RoadCategory.ALL) {
      return '没有匹配的道路'
    }
    return '搜索你想了解的道路'
  }

  private emptyDescription(): string {
    if (!ROAD_DATA_AVAILABLE) {
      return '数据接入后将支持按名称搜索与分类筛选'
    }
    if (this.searchText.trim().length > 0 || this.category !== RoadCategory.ALL) {
      return '换个关键词或调整筛选条件再试试'
    }
    return '可输入道路名称，或使用筛选查看分类'
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        PageHeader({
          title: '道路查询',
          subtitle: '查询道路及公开交通监控信息'
        })

        SearchBar({
          placeholder: '请输入道路名称',
          text: this.searchText,
          onSubmit: () => {
            this.refresh()
          }
        })

        // 筛选入口
        Row() {
          Text('分类：' + this.categoryLabel())
            .fontSize(TEXT_CHIP)
            .fontColor(this.category === RoadCategory.ALL ? COLOR_TEXT_PRIMARY : COLOR_ACCENT)
            .padding({ left: 14, right: 14, top: 7, bottom: 7 })
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(999)
            .border({
              width: 0.5,
              color: this.category === RoadCategory.ALL ? COLOR_DIVIDER : COLOR_ACCENT
            })
            .onClick(() => {
              this.filterVisible = true
            })

          if (this.category !== RoadCategory.ALL) {
            Text('清除')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 4, top: 7, bottom: 7 })
              .onClick(() => {
                this.category = RoadCategory.ALL
                this.refresh()
              })
          }

          Blank()
        }
        .width('100%')
        .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 12, bottom: 4 })

        // 结果区
        if (this.results.length > 0) {
          List({ space: 10 }) {
            ForEach(this.results, (item: RoadItem) => {
              ListItem() {
                Column() {
                  Text(item.name)
                    .fontSize(15)
                    .fontColor(COLOR_TEXT_PRIMARY)

                  Text(item.district + ' · ' + item.source)
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(COLOR_DIVIDER)
                    .margin({ top: 4 })
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding(14)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_CARD_RADIUS)
              }
            }, (item: RoadItem) => item.id)
          }
          .width('calc(100% - ' + (SPACE_PAGE_PADDING * 2) + 'vp)')
          .layoutWeight(1)
          .margin({
            left: SPACE_PAGE_PADDING,
            right: SPACE_PAGE_PADDING,
            top: 8
          })
        } else {
          EmptyState({
            icon: '⌕',
            title: this.emptyTitle(),
            description: this.emptyDescription()
          })
        }
      }
      .width('100%')
      .layoutWeight(1)

      RoadFilter({
        visible: this.filterVisible,
        selected: this.category,
        onClose: () => {
          this.filterVisible = false
        },
        onSelect: (value: RoadCategory) => {
          this.category = value
          this.refresh()
          this.filterVisible = false
        },
        onClear: () => {
          this.category = RoadCategory.ALL
          this.refresh()
        }
      })
    }
    .width('100%')
    .layoutWeight(1)
    .borderRadius(SIZE_INPUT_RADIUS)
  }
}
