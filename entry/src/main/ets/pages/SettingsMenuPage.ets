/**
 * 京行地图 - 设置菜单页
 *
 * 「我的」页只留一个「设置」入口，四个设置项收进这一页逐级展开，
 * 再点进去才是具体内容（SettingPage 通用容器）。
 */

import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { SETTING_ENTRIES, SettingEntry } from '../config/Settings'
import { SettingItem } from '../components/SettingItem'
import {
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_PRIMARY,
  SIZE_CARD_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_SECTION_TITLE
} from '../utils/AppTheme'

@Entry
@Component
struct SettingsMenuPage {
  /** 进入具体设置项的内容页 */
  private openDetail(entry: SettingEntry): void {
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/SettingPage',
      params: {
        key: entry.key,
        title: entry.pageTitle,
        description: entry.description,
        sections: entry.sections,
        footer: entry.footer
      }
    }).catch((err: BusinessError) => {
      hilog.error(0x0001, 'SettingsMenuPage', 'open detail failed: %{public}s', JSON.stringify(err))
    })
  }

  build() {
    Column() {
      // 标题栏：返回 + 标题
      Row() {
        Text('‹')
          .fontSize(26)
          .fontColor(COLOR_TEXT_PRIMARY)
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.getUIContext().getRouter().back()
          })

        Text('设置')
          .fontSize(TEXT_SECTION_TITLE - 3)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT_PRIMARY)
          .margin({ left: 4 })

        Blank()
      }
      .width('100%')
      .padding({ left: 8, right: SPACE_PAGE_PADDING, top: 8, bottom: 8 })

      Scroll() {
        Column() {
          Column() {
            ForEach(SETTING_ENTRIES, (entry: SettingEntry, index: number) => {
              Column() {
                SettingItem({
                  title: entry.title,
                  description: entry.description,
                  onItemClick: () => {
                    this.openDetail(entry)
                  }
                })
                // 分隔线与文字左边缘对齐，不伸到卡片最右侧
                if (index < SETTING_ENTRIES.length - 1) {
                  Divider()
                    .strokeWidth(1)
                    .color(COLOR_DIVIDER)
                    .margin({ left: SPACE_PAGE_PADDING })
                }
              }
              .width('100%')
            }, (entry: SettingEntry) => entry.key)
          }
          .width('100%')
          .padding({ top: 4, bottom: 4 })
          .backgroundColor(COLOR_CARD_BACKGROUND)
          .borderRadius(SIZE_CARD_RADIUS)
        }
        .width('100%')
        .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 8 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }
}
