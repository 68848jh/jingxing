/**
 * 京行 - 打赏页
 *
 * 只放两张个人收款码（微信 / 支付宝），不做金额选择、不做订单、不接支付 SDK：
 * 打赏是纯自愿的个人赠与，走扫码即可，应用内不产生任何交易数据。
 *
 * 【为什么单独一页而不是塞进 SettingPage】SettingPage 是纯文字容器，
 * 这里要画图、要能点开看大图，结构完全不同，混在一起反而要给它加一堆分支。
 */

import {
  COLOR_CARD_BACKGROUND,
  COLOR_PAGE_BACKGROUND,
  COLOR_PRESSED,
  COLOR_SCRIM_LIGHT,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_CARD_RADIUS,
  SIZE_ICON,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL,
  TEXT_SECTION_TITLE
} from '../utils/AppTheme'

/** 收款渠道：一个渠道一张码 */
interface TipChannel {
  key: string
  /** 渠道名 */
  name: string
  /** 渠道下方的引导语 */
  hint: string
  /** 收款码图片 */
  qr: Resource
}

/**
 * 渠道顺序：微信在前。
 *
 * 图片资源名固定为 qr_wechat / qr_alipay，换码时只替换同名 png，
 * 不用改这里任何一行代码。
 */
const TIP_CHANNELS: TipChannel[] = [
  { key: 'wechat', name: '微信', hint: '打开微信「扫一扫」', qr: $r('app.media.qr_wechat') },
  { key: 'alipay', name: '支付宝', hint: '打开支付宝「扫一扫」', qr: $r('app.media.qr_alipay') }
]

/** 打赏说明（三条，克制不啰嗦） */
const TIP_NOTES: string[] = [
  '打赏完全自愿，不解锁任何功能，也不影响使用体验',
  '金额随意，一分也是心意',
  '收款码仅用于个人收款，不收集任何支付信息'
]

/**
 * 收款码显示边长（vp）。
 *
 * 【为什么是这个数】两张码上下排列、卡片内居中：200vp 在常见 360dp 宽屏上
 * 约 5cm 见方，另一台手机隔十几厘米就能扫上；再小（并排时只有 120 出头）
 * 就得凑到跟前、还容易扫不出来。留白靠卡片自己撑，不靠把码放大。
 */
const QR_SIZE: number = 200

@Entry
@Component
struct SupportPage {
  /** 正在全屏查看的渠道下标，-1 表示没打开 */
  @State previewIndex: number = -1

  /** 按压态渠道下标，-1 表示无 */
  @State pressedIndex: number = -1

  private openPreview(index: number): void {
    this.previewIndex = index
  }

  private closePreview(): void {
    this.previewIndex = -1
  }

  build() {
    Stack() {
      Column() {
        // 标题栏
        Row() {
          Text('‹')
            .fontSize(26)
            .fontColor(COLOR_TEXT_PRIMARY)
            .width(SIZE_ICON_TOUCH)
            .height(SIZE_ICON_TOUCH)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.getUIContext().getRouter().back()
            })

          Text('打赏')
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
            // 说明卡：先说清"为什么可以不打赏"，再放码
            Column() {
              Text('京行是免费、无广告的小工具，没有会员，也没有内购。')
                .fontSize(TEXT_CAPTION + 1)
                .fontColor(COLOR_TEXT_PRIMARY)
                .lineHeight(22)
                .width('100%')
                .margin({ bottom: 6 })

              Text('如果它确实帮你提前看到了监控点位、少走了一次冤枉路，可以请作者喝杯咖啡。')
                .fontSize(TEXT_CAPTION_SMALL + 1)
                .fontColor(COLOR_TEXT_SECONDARY)
                .lineHeight(21)
                .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })

            // 两张收款码上下排列：并排时每张只剩一半宽度，另一台手机扫不出来
            Column() {
              ForEach(TIP_CHANNELS, (channel: TipChannel, index: number) => {
                this.QrCard(channel, index)
              }, (channel: TipChannel) => channel.key)
            }
            .width('100%')
            .margin({ bottom: 8 })

            // 说明清单
            Column() {
              ForEach(TIP_NOTES, (note: string) => {
                Row() {
                  Text('·')
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_MUTED)
                    .margin({ right: 6 })

                  Text(note)
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .lineHeight(21)
                    .layoutWeight(1)
                }
                .width('100%')
                .alignItems(VerticalAlign.Top)
                .margin({ bottom: 6 })
              }, (note: string) => note)
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })

            Text('感谢每一位愿意支持的你')
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: 4, bottom: 24 })
          }
          .width('100%')
          .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 8 })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      }
      .width('100%')
      .height('100%')

      // 全屏看大图：卡片里的码是固定 200vp，屏幕本身亮度低或反光时不够用，留个放大入口
      if (this.previewIndex >= 0) {
        this.PreviewLayer(TIP_CHANNELS[this.previewIndex])
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }

  /**
   * 单个收款码卡片。
   *
   * 【白底是硬要求】二维码本身是白底黑块，卡片如果跟着深色模式变深，
   * 码四周就出现一圈深色边框，扫码时容易把边框算进图形里。
   * 这里图片容器固定纯白，深浅模式都一样。
   */
  @Builder
  QrCard(channel: TipChannel, index: number) {
    Column() {
      Text(channel.name)
        .fontSize(TEXT_BODY)
        .fontWeight(FontWeight.Medium)
        .fontColor(COLOR_TEXT_PRIMARY)
        .margin({ bottom: 12 })

      Stack({ alignContent: Alignment.BottomEnd }) {
        Image(channel.qr)
          .width(QR_SIZE)
          .height(QR_SIZE)
          .objectFit(ImageFit.Contain)
          .interpolation(ImageInterpolation.High)
          .borderRadius(6)
          .backgroundColor(Color.White)
          .draggable(false)

        // 提示可放大：不给提示没人会想到码能点
        Text('点击放大')
          .fontSize(TEXT_CAPTION_SMALL - 3)
          .fontColor(Color.White)
          .padding({ left: 5, right: 5, top: 2, bottom: 2 })
          .backgroundColor(COLOR_SCRIM_LIGHT)
          .borderRadius(3)
          .margin({ right: 4, bottom: 4 })
      }
      .onClick(() => {
        this.openPreview(index)
      })

      Text(channel.hint)
        .fontSize(TEXT_CAPTION_SMALL - 1)
        .fontColor(COLOR_TEXT_MUTED)
        .margin({ top: 10 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding({ left: SPACE_PAGE_PADDING, right: SPACE_PAGE_PADDING, top: 16, bottom: 18 })
    .backgroundColor(this.pressedIndex === index ? COLOR_PRESSED : COLOR_CARD_BACKGROUND)
    .borderRadius(SIZE_CARD_RADIUS)
    .margin({ bottom: 14 })
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.pressedIndex = index
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.pressedIndex = -1
      }
    })
  }

  /**
   * 全屏看码。
   *
   * 黑底 + 居中 + 尽可能大：扫码时手机离得远、反光、屏幕亮度低，
   * 留白越少越容易对准。点任意处或右上角 ✕ 关闭。
   */
  @Builder
  PreviewLayer(channel: TipChannel) {
    Column() {
      Row() {
        Blank()

        Text('✕')
          .fontSize(SIZE_ICON)
          .fontColor(Color.White)
          .width(SIZE_ICON_TOUCH)
          .height(SIZE_ICON_TOUCH)
          .textAlign(TextAlign.Center)
          .backgroundColor(COLOR_SCRIM_LIGHT)
          .borderRadius(SIZE_ICON_TOUCH / 2)
          .onClick(() => {
            this.closePreview()
          })
      }
      .width('100%')
      .padding({ top: 44, right: 16 })

      Column() {
        Image(channel.qr)
          .width('100%')
          .aspectRatio(1)
          .objectFit(ImageFit.Contain)
          .interpolation(ImageInterpolation.High)
          .borderRadius(8)
          .backgroundColor(Color.White)
          .draggable(false)
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 20, right: 20 })
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        this.closePreview()
      })

      Text(channel.name + '收款码 · ' + channel.hint)
        .fontSize(TEXT_CAPTION_SMALL)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor(COLOR_SCRIM_LIGHT)
        .borderRadius(8)
        .margin({ bottom: 40 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
    .zIndex(10)
  }
}
