/**
 * 京行 - 说明页（通用容器）
 *
 * 「关于我们」与「用户协议」共用这一页：两者都是"标题 + 若干区块"的只读文字，
 * 分两套模板只会让排版越改越不一致。
 *
 * 关于我们额外有两块东西：应用信息卡（版本 / 备案号）和底部的诊断日志入口。
 * 这两个都只对 about 生效，用户协议不显示——协议页不该混进工具入口。
 */

import { bundleManager, common } from '@kit.AbilityKit'
import { BusinessError, pasteboard } from '@kit.BasicServicesKit'
import { SettingBlock, SettingSection } from '../config/LegalBlocks'
import { FixedConfig } from '../config/FixedConfig'
import { REMOTE_CONFIG_VERSION_KEY, remoteConfigService } from '../services/RemoteConfigService'
import { PageTopBar } from '../components/PageTopBar'
import { makeLogger } from '../utils/AppLog'
import {
  COLOR_ACCENT,
  COLOR_CARD_BACKGROUND,
  COLOR_DIVIDER,
  COLOR_PAGE_BACKGROUND,
  COLOR_TEXT_MUTED,
  COLOR_TEXT_PRIMARY,
  COLOR_TEXT_SECONDARY,
  SIZE_CARD_RADIUS,
  SIZE_ICON_TOUCH,
  SPACE_PAGE_PADDING,
  TEXT_BODY,
  TEXT_CAPTION_SMALL
} from '../utils/AppTheme'

const log = makeLogger('SettingPage')

/** 设置页路由参数 */
export interface SettingPageParams {
  /** 页面标识 */
  key: string
  /** 页面标题 */
  title: string
  /** 内容区块 */
  sections: SettingSection[]
  /** 底部备注 */
  footer: string
}

/**
 * 把路由参数合并到默认值上，逐字段校验类型。
 *
 * 【为什么不能直接 as】路由参数在运行时是无类型的：缺字段时 as 出来的对象
 * 对应属性就是 undefined，ForEach(this.params.sections) 拿到 undefined 会直接崩。
 * 同类问题在反馈页真实发生过一次（lng 缺失 → toFixed 抛错）。
 */
function resolveParams(raw: object | undefined): SettingPageParams {
  const fallback: SettingPageParams = {
    key: '',
    title: '',
    sections: [],
    footer: ''
  }
  if (raw === undefined || raw === null) {
    return fallback
  }
  const bag: Record<string, Object> = raw as Record<string, Object>
  const key: Object = bag.key
  const title: Object = bag.title
  const sections: Object = bag.sections
  const footer: Object = bag.footer
  return {
    key: typeof key === 'string' ? key as string : '',
    title: typeof title === 'string' ? title as string : '',
    sections: Array.isArray(sections) ? sections as SettingSection[] : [],
    footer: typeof footer === 'string' ? footer as string : ''
  }
}

@Entry
@Component
struct SettingPage {
  @State params: SettingPageParams = {
    key: '',
    title: '',
    sections: [],
    footer: ''
  }

  /**
   * 版本行文案（只显示 versionName，不含构建号）。
   * 构建号对用户没有意义，反而暴露"同一个 1.0.0 改了好几版"。
   * 构建号保留在 versionFull 里，长按可复制，反馈时能精确定位。
   */
  @State versionText: string = ''

  /** 完整版本信息（含构建号），仅用于长按复制 */
  private versionFull: string = ''

  /** 复制后的提示文案，空串表示不显示 */
  @State private copyHint: string = ''

  @StorageProp(REMOTE_CONFIG_VERSION_KEY)
  private remoteConfigVersion: number = 0

  private icpLicense(): string {
    // App 备案号走编译期常量。网站备案是 -2 后缀，App 是 -3A，别混用
    return FixedConfig.ICP_LICENSE
  }

  private icpLicenseUrl(): string {
    return FixedConfig.ICP_LICENSE_URL
  }

  aboutToAppear(): void {
    this.params = resolveParams(this.getUIContext().getRouter().getParams())
    if (this.params.key === 'about') {
      this.loadVersion()
    }
  }

  /** 读取本应用版本信息；失败时留空，页面不显示版本行（宁缺勿错）
   * 异步读：getBundleInfoForSelfSync 是主线程同步 IPC，不该挡在页面首帧前 */
  private loadVersion(): void {
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      .then((info: bundleManager.BundleInfo) => {
        this.versionText = info.versionName
        this.versionFull = info.versionName + '（' + info.versionCode + '）'
      })
      .catch((err: BusinessError) => {
        log.e('read bundle version failed: ' + err.code + ' ' + err.message)
      })
  }

  /**
   * 长按版本行：把完整版本信息（含构建号）复制到剪贴板。
   * 用户平时不需要构建号，只有反馈"我的包是不是最新"时才需要，藏起来但不删。
   */
  private copyVersion(): void {
    if (this.versionFull.length === 0) {
      return
    }
    try {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.versionFull)
      // 异步写剪贴板：setDataSync 是主线程同步 IPC，点击响应不该为它排队
      pasteboard.getSystemPasteboard().setData(data)
        .then(() => {
          this.copyHint = '版本信息已复制'
        })
        .catch((err: BusinessError) => {
          log.e('copy version failed: ' + err.code + ' ' + err.message)
          this.copyHint = '复制失败'
        })
    } catch (err) {
      const e = err as BusinessError
      log.e('copy version create failed: ' + e.code + ' ' + e.message)
      this.copyHint = '复制失败'
    }
    setTimeout(() => {
      this.copyHint = ''
    }, 2000)
  }

  /** 点备案号跳工信部备案查询 */
  private openIcp(): void {
    const context: common.UIAbilityContext | undefined =
      this.getUIContext().getHostContext() as common.UIAbilityContext
    if (context === undefined) {
      return
    }
    context.openLink(this.icpLicenseUrl()).catch((err: BusinessError) => {
      log.e('open icp link failed: ' + JSON.stringify(err))
    })
  }

  private openDiagnostic(): void {
    this.getUIContext().getRouter().pushUrl({ url: 'pages/DiagnosticPage' })
      .catch((err: BusinessError) => {
        log.e('open diagnostic failed: ' + JSON.stringify(err))
      })
  }

  /** 信息卡里的一行：左侧标签，右侧值 */
  @Builder
  InfoRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(TEXT_CAPTION_SMALL + 1)
        .fontColor(COLOR_TEXT_SECONDARY)

      Blank()

      Text(value)
        .fontSize(TEXT_CAPTION_SMALL + 1)
        .fontColor(COLOR_TEXT_PRIMARY)
        .fontWeight(FontWeight.Medium)
    }
    .width('100%')
  }

  /** 区块标题：左侧强调色竖条 + 粗体，替代原来纯加粗的裸标题 */
  @Builder
  SectionHeading(text: string) {
    Row() {
      Rect()
        .width(3)
        .height(13)
        .fill(COLOR_ACCENT)
        .radius(2)
        .margin({ right: 8 })

      Text(text)
        .fontSize(TEXT_BODY)
        .fontWeight(FontWeight.Bold)
        .fontColor(COLOR_TEXT_PRIMARY)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .margin({ bottom: 10 })
  }

  build() {
    Column() {
      PageTopBar({ title: this.params.title })

      Scroll() {
        Column() {
          // ==================== 应用信息卡（仅关于我们） ====================
          // 版本号是最常被问的信息，单独一张卡比埋在正文里更好找；
          // 备案号有就显示，没有就不占位。
          if (this.params.key === 'about'
            && (this.versionText.length > 0 || this.icpLicense().length > 0)) {
            Column() {
              if (this.versionText.length > 0) {
                this.InfoRow('版本', this.versionText)
              }

              if (this.icpLicense().length > 0) {
                Divider()
                  .strokeWidth(1)
                  .color(COLOR_DIVIDER)
                  .margin({ top: 12, bottom: 12 })

                Row() {
                  Text('备案号')
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_SECONDARY)

                  Blank()

                  Text(this.icpLicense())
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(COLOR_TEXT_PRIMARY)
                    .fontWeight(FontWeight.Medium)
                }
                .width('100%')
                // 整行可点（跳工信部备案系统），热区按 40vp 下限给
                .height(SIZE_ICON_TOUCH)
                .alignItems(VerticalAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.openIcp()
                })
              }

              if (this.copyHint.length > 0) {
                Text(this.copyHint)
                  .fontSize(TEXT_CAPTION_SMALL)
                  .fontColor(COLOR_TEXT_MUTED)
                  .width('100%')
                  .margin({ top: 8 })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })
            // 长按时长取 500ms：《应用 UX 体验标准》2.1.3.2 规定长按接触时长应为 500ms
            //（400~650 可调）。之前写 600，虽在区间内，但自检按 500ms 标准去按，
            // 短了就不触发，"应用使用的典型手势时长合理"因此报警告。
            .gesture(LongPressGesture({ duration: 500 }).onAction(() => {
              this.copyVersion()
            }))
          }

          // ==================== 正文区块 ====================
          ForEach(this.params.sections, (section: SettingSection) => {
            Column() {
              this.SectionHeading(section.heading)

              // 一条有序的块列表：p 普通段落 / b 加粗条款 / i 列表项。
              // 顺序即原文顺序，不再拆成两个数组各自 ForEach（协议里加粗与普通段落是交错的）。
              ForEach(section.blocks, (block: SettingBlock, index: number) => {
                if (block.kind === 'i') {
                  Row() {
                    Text('·')
                      .fontSize(TEXT_CAPTION_SMALL + 1)
                      .fontColor(COLOR_TEXT_MUTED)
                      .margin({ right: 6 })

                    Text(block.text)
                      .fontSize(TEXT_CAPTION_SMALL + 1)
                      .fontColor(COLOR_TEXT_SECONDARY)
                      .lineHeight(21)
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Top)
                  .margin({ bottom: 6 })
                } else {
                  Text(block.text)
                    .fontSize(TEXT_CAPTION_SMALL + 1)
                    .fontColor(block.kind === 'b' ? COLOR_TEXT_PRIMARY : COLOR_TEXT_SECONDARY)
                    .fontWeight(block.kind === 'b' ? FontWeight.Bold : FontWeight.Normal)
                    .lineHeight(22)
                    .width('100%')
                    .margin({ bottom: 8 })
                }
              }, (block: SettingBlock, index: number) => section.heading + '-' + String(index))
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(SPACE_PAGE_PADDING)
            .backgroundColor(COLOR_CARD_BACKGROUND)
            .borderRadius(SIZE_CARD_RADIUS)
            .margin({ bottom: 14 })
          }, (section: SettingSection) => section.heading)

          if (this.params.footer.length > 0) {
            Text(this.params.footer)
              .fontSize(TEXT_CAPTION_SMALL)
              .fontColor(COLOR_TEXT_MUTED)
              .lineHeight(19)
              .width('100%')
              .textAlign(TextAlign.Center)
              .padding({ left: 8, right: 8 })
              .margin({ top: 2, bottom: 12 })
          }

          // ==================== 诊断日志入口（仅关于我们） ====================
          // 普通用户不需要它，但排障时又必须找得到，所以从设置一级入口降级到这里：
          // 一个不起眼的文字链接，不占版面，也不会让人误点。
          if (this.params.key === 'about') {
            Text('诊断日志')
              .fontSize(TEXT_CAPTION_SMALL - 1)
              .fontColor(COLOR_TEXT_MUTED)
              .padding({ top: 8, bottom: 8, left: 12, right: 12 })
              .margin({ bottom: 24 })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.openDiagnostic()
              })
          }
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
    .backgroundColor(COLOR_PAGE_BACKGROUND)
  }
}
