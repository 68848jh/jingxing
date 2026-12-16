/**
 * 京行 - 诊断日志页
 *
 * 用户遇到"闪退""路线不对"时，从这里把本机日志导出来发给作者。
 * 没有后端，所以这里不做上传：只有用户点"复制"或"分享"，
 * 内容才会离开手机。
 *
 * 页面只做三件事：看统计、复制摘要、导出文件。日志的产生与落盘
 * 全在 utils/DiagnosticLog，页面不参与写盘。
 */

import { bundleManager, common } from '@kit.AbilityKit'
import { BusinessError, deviceInfo, pasteboard } from '@kit.BasicServicesKit'
import { systemShare } from '@kit.ShareKit'
import {
  DIAG_SUMMARY_LINES
} from '../config/DiagnosticConfig'
import {
  DiagExport,
  DiagStats,
  diagClear,
  diagExport,
  diagSetVerbose,
  diagSnapshot,
  diagStats
} from '../utils/DiagnosticLog'
import { makeLogger } from '../utils/AppLog'
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit'
import {
  COLOR_ACCENT,
  COLOR_BORDER_TEXT,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  HDS_GLASS_TITLE_BAR_STYLE,
  SIZE_BOTTOM_GESTURE_SAFE_AREA,
  SIZE_BUTTON_RADIUS,
  SIZE_CARD_RADIUS,
  SIZE_HDS_MINI_TITLE_BAR,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_BUTTON,
  TEXT_CAPTION,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

const log = makeLogger('DiagnosticPage')

/** 预览区最多显示多少行：再多就是给用户看天书，导出文件才是给人看的 */
const PREVIEW_LINES: number = 12

/** 分享文本上限：整份日志可能有几百 KB，分享通道吃不下 */
const SHARE_MAX_CHARS: number = 20000

function emptyStats(): DiagStats {
  return {
    total: 0,
    errors: 0,
    buffered: 0,
    fileBytes: 0,
    filePath: '',
    verbose: false
  }
}

function kb(bytes: number): string {
  if (bytes < 1024) {
    return String(bytes) + ' B'
  }
  return (bytes / 1024).toFixed(1) + ' KB'
}

@Entry
@Component
struct DiagnosticPage {
  @State private stats: DiagStats = emptyStats()

  /** 最近日志预览，空串表示没有 */
  @State private preview: string = ''

  /** 操作结果提示，2 秒后自动消失 */
  @State private hint: string = ''

  private versionText: string = ''
  private deviceText: string = ''

  aboutToAppear(): void {
    this.loadEnv()
    this.refresh()
  }

  private loadEnv(): void {
    // 异步读：getBundleInfoForSelfSync 是主线程同步 IPC，不该挡在页面首帧前
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      .then((info: bundleManager.BundleInfo) => {
        this.versionText = info.versionName + '（' + info.versionCode + '）'
      })
      .catch((err: BusinessError) => {
        log.e('read bundle version failed: ' + err.code + ' ' + err.message)
      })
    try {
      this.deviceText = deviceInfo.productModel + ' / ' + deviceInfo.osFullName
    } catch (err) {
      const e = err as BusinessError
      log.e('read device info failed: ' + e.code + ' ' + e.message)
    }
  }

  private refresh(): void {
    this.stats = diagStats()
    const tail: string = diagSnapshot(PREVIEW_LINES)
    this.preview = tail.length > 0 ? tail : '（本次运行还没有日志）'
  }

  private showHint(text: string): void {
    this.hint = text
    setTimeout(() => {
      this.hint = ''
    }, 2000)
  }

  /** 摘要头：版本与设备是判断"是不是老包"的前提，每次导出都带上 */
  private header(): string {
    const lines: string[] = []
    lines.push('京行地图 诊断日志')
    if (this.versionText.length > 0) {
      lines.push('应用版本：' + this.versionText)
    }
    if (this.deviceText.length > 0) {
      lines.push('设备：' + this.deviceText)
    }
    lines.push('日志条数：' + String(this.stats.total) + '（错误 ' + String(this.stats.errors) + '）')
    return lines.join('\n')
  }

  private copySummary(): void {
    const body: string = diagSnapshot(DIAG_SUMMARY_LINES)
    const text: string = this.header() + '\n\n--- 最近 ' + String(DIAG_SUMMARY_LINES) + ' 条 ---\n'
      + (body.length > 0 ? body : '（无）')
    try {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text)
      // 异步写剪贴板：setDataSync 是主线程同步 IPC，点击响应不该为它排队
      pasteboard.getSystemPasteboard().setData(data)
        .then(() => {
          this.showHint('诊断摘要已复制')
        })
        .catch((err: BusinessError) => {
          log.e('copy summary failed: ' + err.code + ' ' + err.message)
          this.showHint('复制失败')
        })
    } catch (err) {
      const e = err as BusinessError
      log.e('copy summary create failed: ' + e.code + ' ' + e.message)
      this.showHint('复制失败')
    }
  }

  /** 分享文本：走系统分享面板，用户自己选邮件/备忘录 */
  private async shareText(text: string): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const data: systemShare.SharedData = new systemShare.SharedData({
        utd: 'general.plain-text',
        content: text.length > SHARE_MAX_CHARS ? text.substring(0, SHARE_MAX_CHARS) : text
      })
      const controller: systemShare.ShareController = new systemShare.ShareController(data)
      await controller.show(context, {
        previewMode: systemShare.SharePreviewMode.DETAIL,
        selectionMode: systemShare.SelectionMode.SINGLE
      })
    } catch (err) {
      const e = err as BusinessError
      log.e('share failed: ' + e.code + ' ' + e.message)
      this.showHint('分享失败，可用"复制"代替')
    }
  }

  private async exportAndShare(): Promise<void> {
    if (this.stats.total === 0 && this.stats.fileBytes === 0) {
      this.showHint('还没有日志可导出')
      return
    }
    try {
      const result: DiagExport = await diagExport(this.header())
      if (result.text.length === 0) {
        this.showHint('还没有日志可导出')
        return
      }
      this.refresh()
      await this.shareText(result.text)
    } catch (err) {
      const e = err as BusinessError
      log.e('export failed: ' + e.code + ' ' + e.message)
      this.showHint('导出失败')
    }
  }

  private clearAll(): void {
    diagClear()
    this.refresh()
    this.showHint('日志已清空')
  }

  /** 清空前二次确认：导出前误触清空，故障现场就没了 */
  private confirmClearAll(): void {
    this.getUIContext().showAlertDialog({
      title: '清空诊断日志',
      message: '清空后无法恢复，如需反馈问题请先导出。',
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '清空',
        fontColor: '#D8483B',
        action: (): void => {
          this.clearAll()
        }
      }
    })
  }

  private pageScroller: Scroller = new Scroller()

  build() {
    HdsNavDestination() {
      Column() {

        Scroll(this.pageScroller) {
          Column() {
            Text('遇到闪退或路线异常时，把日志导出发给作者。')
              .fontSize(TEXT_CAPTION)
              .fontColor(COLOR_TEXT_SECONDARY)
              .lineHeight(21)
              .width('100%')
              .margin({ bottom: 16 })

            // ==================== 统计 ====================
            Column() {
              Row() {
                Text('本次运行日志')
                  .fontSize(TEXT_CAPTION_SMALL + 1)
                  .fontColor(COLOR_TEXT_SECONDARY)
                Blank()
                Text(String(this.stats.total) + ' 条 · 错误 ' + String(this.stats.errors))
                  .fontSize(TEXT_CAPTION_SMALL + 1)
                  .fontColor(COLOR_TEXT_PRIMARY)
              }
              .width('100%')

              Row() {
                Text('已落盘')
                  .fontSize(TEXT_CAPTION_SMALL + 1)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .margin({ top: 8 })
                Blank()
                Text(this.stats.fileBytes > 0 ? kb(this.stats.fileBytes) : '未写入')
                  .fontSize(TEXT_CAPTION_SMALL + 1)
                  .fontColor(COLOR_TEXT_PRIMARY)
                  .margin({ top: 8 })
              }
              .width('100%')

              Divider()
                .color(COLOR_DIVIDER)
                .margin({ top: 12, bottom: 4 })

              Row() {
                Column() {
                  Text('详细日志')
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_PRIMARY)
                    .width('100%')
                  Text('打开后记录全部调试信息，仅对本次运行有效')
                    .fontSize(TEXT_CAPTION_SMALL - 1)
                    .fontColor(COLOR_TEXT_MUTED)
                    .width('100%')
                    .margin({ top: 4 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Toggle({ type: ToggleType.Switch, isOn: this.stats.verbose })
                  .selectedColor(COLOR_ACCENT)
                  .onChange((isOn: boolean) => {
                    diagSetVerbose(isOn)
                    this.refresh()
                  })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
              .margin({ top: 8 })
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })

            // ==================== 预览 ====================
            Column() {
              Text('最近日志')
                .fontSize(TEXT_BODY)
                .fontWeight(FontWeight.Bold)
                .fontColor(COLOR_TEXT_PRIMARY)
                .width('100%')
                .margin({ bottom: 8 })

              Text(this.preview)
                .fontSize(TEXT_CAPTION_SMALL - 1)
                .fontColor(COLOR_TEXT_SECONDARY)
                .lineHeight(17)
                .width('100%')
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })

            // ==================== 操作 ====================
            Row({ space: 10 }) {
              Text('复制摘要')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_CARD_BACKGROUND)
                .fontWeight(FontWeight.Medium)
                .textAlign(TextAlign.Center)
                .height(44)
                .layoutWeight(1)
                .backgroundColor(COLOR_ACCENT)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.copySummary()
                })

              Text('导出并分享')
                .fontSize(TEXT_BUTTON)
                .fontColor(COLOR_TEXT_PRIMARY)
                .textAlign(TextAlign.Center)
                .height(44)
                .layoutWeight(1)
                .backgroundColor(COLOR_CARD_BACKGROUND)
                .borderRadius(SIZE_BUTTON_RADIUS)
                .borderWidth(1)
                .borderColor(COLOR_BORDER_TEXT)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.exportAndShare()
                })
            }
            .width('100%')
            .margin({ bottom: 10 })

            Text('清空日志')
              .fontSize(TEXT_CAPTION_SMALL + 1)
              .fontColor(COLOR_TEXT_MUTED)
              .width('100%')
              .textAlign(TextAlign.Center)
              .padding({ top: 10, bottom: 10 })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.confirmClearAll()
              })

            if (this.hint.length > 0) {
              Text(this.hint)
                .fontSize(TEXT_CAPTION_SMALL)
                .fontColor(COLOR_ACCENT)
                .width('100%')
                .textAlign(TextAlign.Center)
                .margin({ top: 2, bottom: 8 })
            }

            Text('日志只存本机、不上传；不含地址原文，坐标仅保留约 10 公里精度。')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_TEXT_MUTED)
              .lineHeight(18)
              .width('100%')
              .margin({ top: 4, bottom: 24 })
          }
          .width('100%')
          .padding({
            left: SPACE_PAGE_PADDING,
            right: SPACE_PAGE_PADDING,
            top: SIZE_HDS_MINI_TITLE_BAR + 8,
            bottom: SIZE_BOTTOM_GESTURE_SAFE_AREA
          })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      .backgroundColor(COLOR_PAGE_BACKGROUND)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .titleBar({
      style: HDS_GLASS_TITLE_BAR_STYLE,
      content: {
        title: { mainTitle: '诊断日志' },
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
