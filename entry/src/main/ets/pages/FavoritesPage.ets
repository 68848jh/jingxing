/**
 * 京行地图 - 收藏页
 *
 * 展示本地持久化的收藏列表，支持取消收藏。
 * 真实数据接入前列表为空，不会出现虚构的收藏对象。
 */

import { PageHeader } from '../components/PageHeader'
import { EmptyState } from '../components/EmptyState'
import { ToastTip } from '../components/ToastTip'
import { FavoriteItem, FavoriteType, favoriteTypeLabel } from '../models/FavoriteModel'
import { favoriteService } from '../services/FavoriteService'
import {
  COLOR_ACCENT,
  COLOR_CARD_BACKGROUND,
  COLOR_STATUS_ERROR,
  COLOR_STATUS_SUCCESS,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  SIZE_CARD_RADIUS,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION_SMALL,
  TEXT_ICON_EMPTY,
  TEXT_NAV
} from '../utils/AppTheme'

@Component
export struct FavoritesPage {
  @State items: FavoriteItem[] = []

  @State toastVisible: boolean = false
  @State toastMessage: string = ''
  @State toastIsError: boolean = false
  private toastTimer: number = -1

  aboutToAppear(): void {
    this.items = favoriteService.list()
  }

  aboutToDisappear(): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
    }
  }

  private showToast(message: string, isError: boolean): void {
    if (this.toastTimer !== -1) {
      clearTimeout(this.toastTimer)
    }
    this.toastMessage = message
    this.toastIsError = isError
    this.toastVisible = true
    this.toastTimer = setTimeout(() => {
      this.toastVisible = false
      this.toastTimer = -1
    }, 2400)
  }

  private async onRemove(item: FavoriteItem): Promise<void> {
    const ok: boolean = await favoriteService.remove(item.id)
    this.items = favoriteService.list()
    if (ok) {
      this.showToast('已取消收藏「' + item.title + '」', false)
    } else {
      this.showToast('取消收藏失败，请稍后重试', true)
    }
  }

  private typeBadgeColor(type: FavoriteType): string {
    return type === FavoriteType.ROAD ? COLOR_ACCENT : COLOR_STATUS_SUCCESS
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        PageHeader({
          title: '我的收藏',
          subtitle: this.items.length > 0
            ? '共 ' + this.items.length + ' 条收藏'
            : '收藏常用道路和关注的点位'
        })

        if (this.items.length > 0) {
          List({ space: 10 }) {
            ForEach(this.items, (item: FavoriteItem) => {
              ListItem() {
                Row() {
                  Column() {
                    Row() {
                      Text(favoriteTypeLabel(item.type))
                        .fontSize(TEXT_NAV)
                        .fontColor(this.typeBadgeColor(item.type))
                        .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        .borderRadius(4)
                        .border({ width: 0.5, color: this.typeBadgeColor(item.type) })

                      Text(item.title)
                        .fontSize(TEXT_BODY)
                        .fontColor(COLOR_TEXT_PRIMARY)
                        .margin({ left: 8 })
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }

                    Text(item.subtitle)
                      .fontSize(TEXT_CAPTION_SMALL)
                      .fontColor(COLOR_TEXT_MUTED)
                      .margin({ top: 5 })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Text('取消')
                    .fontSize(TEXT_CAPTION_SMALL)
                    .fontColor(COLOR_STATUS_ERROR)
                    .padding({ left: 12, right: 4, top: 8, bottom: 8 })
                    .onClick(() => {
                      this.onRemove(item)
                    })
                }
                .width('100%')
                .padding(14)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_CARD_RADIUS)
              }
            }, (item: FavoriteItem) => item.id)
          }
          .width('calc(100% - ' + (SPACE_PAGE_PADDING * 2) + 'vp)')
          .layoutWeight(1)
          .margin({
            left: SPACE_PAGE_PADDING,
            right: SPACE_PAGE_PADDING
          })
        } else {
          EmptyState({
            icon: '☆',
            title: '暂时没有收藏内容',
            description: '后续可以收藏常用道路和监控点位'
          })
        }
      }
      .width('100%')
      .layoutWeight(1)

      ToastTip({
        message: this.toastMessage,
        visible: this.toastVisible,
        isError: this.toastIsError
      })
        .margin({ bottom: 30 })
    }
    .width('100%')
    .layoutWeight(1)
  }
}
