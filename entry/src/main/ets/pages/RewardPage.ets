/**
 * 京行 - 打赏作者
 *
 * 二维码资源随应用内置，不读取或上传支付信息。
 */

import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit'
import {
  COLOR_CARD_BACKGROUND,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  HDS_GLASS_TITLE_BAR_STYLE,
  SIZE_BOTTOM_GESTURE_SAFE_AREA,
  SIZE_CARD_RADIUS,
  SIZE_HDS_MINI_TITLE_BAR,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

const QR_SIZE: number = 220

@Entry
@Component
struct RewardPage {
  private pageScroller: Scroller = new Scroller()

  @Builder
  QrCard(title: string, image: Resource) {
    Column() {
      Text(title)
        .fontSize(TEXT_BODY)
        .fontWeight(FontWeight.Medium)
        .fontColor(COLOR_TEXT_PRIMARY)
        .width('100%')
        .textAlign(TextAlign.Center)

      Image(image)
        .width(QR_SIZE)
        .height(QR_SIZE)
        .objectFit(ImageFit.Contain)
        .interpolation(ImageInterpolation.High)
        .backgroundColor(Color.White)
        .borderRadius(8)
        .draggable(false)
        .margin({ top: 14 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding(SPACE_PAGE_PADDING)
    .backgroundColor(COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ bottom: 14 })
  }

  build() {
    HdsNavDestination() {
      Scroll(this.pageScroller) {
        Column() {
          Text('如果京行对你有帮助，欢迎自愿支持作者。')
            .fontSize(TEXT_CAPTION_SMALL)
            .fontColor(COLOR_TEXT_MUTED)
            .lineHeight(20)
            .width('100%')
            .margin({ bottom: 14 })

          this.QrCard('微信支付', $r('app.media.qr_wechat'))
          this.QrCard('支付宝', $r('app.media.qr_alipay'))
        }
        .width('100%')
        .padding({
          left: SPACE_PAGE_PADDING,
          right: SPACE_PAGE_PADDING,
          top: SIZE_HDS_MINI_TITLE_BAR + 8,
          bottom: SIZE_BOTTOM_GESTURE_SAFE_AREA
        })
      }
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .titleBar({
      style: HDS_GLASS_TITLE_BAR_STYLE,
      content: {
        title: { mainTitle: '打赏作者' },
        backIcon: {
          label: '返回',
          action: (): void => {
            this.getUIContext().getRouter().back()
          }
        }
      },
      avoidLayoutSafeArea: false
    })
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.pageScroller])
    .backgroundColor(COLOR_PAGE_BACKGROUND)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.BOTTOM])
  }
}
