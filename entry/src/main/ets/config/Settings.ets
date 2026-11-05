/**
 * 京行地图 - 设置项内容配置
 *
 * 四个设置页面的正文集中在此维护，文案只描述当前真实具备的能力：
 * 数据源尚未接入的地方明确写"尚未接入"，不做虚假承诺。
 */

/** 内容区块 */
export interface SettingSection {
  heading: string
  paragraphs: string[]
  items: string[]
}

/** 设置页配置 */
export interface SettingEntry {
  /** 与 MinePage 中点击的 key 对应 */
  key: string
  title: string
  description: string
  pageTitle: string
  sections: SettingSection[]
  footer: string
}

/** 信息说明 */
const INFO_ENTRY: SettingEntry = {
  key: 'info',
  title: '信息说明',
  description: '公开信息及数据来源',
  pageTitle: '信息说明',
  sections: [
    {
      heading: '信息来源',
      paragraphs: [
        '京行地图仅展示公开发布的道路与交通信息，不采集、不提供非公开数据。'
      ],
      items: [
        '道路名称与走向：来源于公开地图与公开道路资料',
        '交通监控点位：来源于管理部门公开发布的布设信息',
        '路况与管制：来源于公开发布的交通通告'
      ]
    },
    {
      heading: '核实规则',
      paragraphs: [
        '每条信息都会标注核实状态，便于你判断可靠性。'
      ],
      items: [
        '已核实：至少有两个独立公开来源相互印证',
        '待核实：仅有一个来源，或来源发布时间较早',
        '信息发生变化时，核实状态会被重新评估'
      ]
    },
    {
      heading: '当前状态',
      paragraphs: [
        '道路与点位数据尚未接入，应用内暂不展示任何具体信息条目。',
        '地图容器为占位界面，接入地图服务后会显示真实地理内容。'
      ],
      items: []
    }
  ],
  footer: '如发现信息有误，可通过「意见反馈」告知我们'
}

/** 意见反馈 */
const FEEDBACK_ENTRY: SettingEntry = {
  key: 'feedback',
  title: '意见反馈',
  description: '反馈点位错误或信息问题',
  pageTitle: '意见反馈',
  sections: [
    {
      heading: '反馈范围',
      paragraphs: [
        '欢迎反馈以下问题，我们会核实后修正。'
      ],
      items: [
        '道路名称、走向与实际不符',
        '监控点位位置错误或已撤销',
        '核实状态标注不准确',
        '信息已过期但未更新'
      ]
    },
    {
      heading: '提交方式',
      paragraphs: [
        '在线反馈通道正在建设中，目前尚未开放提交入口。',
        '通道开放后会在此页面提供填写入口，并支持附带截图与位置信息。'
      ],
      items: []
    }
  ],
  footer: '当前版本暂不支持在线提交，敬请期待'
}

/** 隐私政策 */
const PRIVACY_ENTRY: SettingEntry = {
  key: 'privacy',
  title: '隐私政策',
  description: '了解应用隐私保护规则',
  pageTitle: '隐私政策',
  sections: [
    {
      heading: '我们收集的信息',
      paragraphs: [
        '当前版本不收集任何个人身份信息。'
      ],
      items: [
        '地图与点位信息无需登录即可查看',
        '华为账号登录仅在需要跨设备保持状态时使用，仅获取 UnionID',
        '不读取通讯录、短信、相册等个人数据',
        '不采集设备唯一标识用于广告追踪'
      ]
    },
    {
      heading: '本地存储',
      paragraphs: [
        '收藏数据仅保存在本机应用沙箱内，不会上传服务器。',
        '卸载应用或清除应用数据后，收藏内容将一并删除。'
      ],
      items: []
    },
    {
      heading: '权限使用',
      paragraphs: [
        '当前版本未申请任何系统权限。',
        '后续接入定位能力时，会在使用前单独向你申请授权，你可以随时在系统设置中关闭。'
      ],
      items: []
    },
    {
      heading: '政策更新',
      paragraphs: [
        '隐私政策发生重大变更时，会在应用内显著位置提示。'
      ],
      items: []
    }
  ],
  footer: '最后更新：2026 年 11 月'
}

/** 关于我们 */
const ABOUT_ENTRY: SettingEntry = {
  key: 'about',
  title: '关于我们',
  description: '京行地图',
  pageTitle: '关于我们',
  sections: [
    {
      heading: '应用介绍',
      paragraphs: [
        '京行地图是一款北京交通信息查询工具，帮助用户了解道路走向、公开交通监控点位及其核实状态。'
      ],
      items: []
    },
    {
      heading: '版本信息',
      paragraphs: [
        '版本号：1.0.0（1000000）',
        '开发阶段：Phase 1.5'
      ],
      items: []
    },
    {
      heading: '免责声明',
      paragraphs: [
        '本应用展示的信息均来自公开渠道，仅供参考，不作为出行决策的唯一依据。',
        '实际路况请以现场标识与交管部门发布为准。'
      ],
      items: []
    }
  ],
  footer: '京行地图 · 北京交通信息地图'
}

/** 全部设置项配置 */
export const SETTING_ENTRIES: SettingEntry[] = [
  INFO_ENTRY,
  FEEDBACK_ENTRY,
  PRIVACY_ENTRY,
  ABOUT_ENTRY
]

/** 按 key 查找配置 */
export function findSettingEntry(key: string): SettingEntry | undefined {
  return SETTING_ENTRIES.find((entry: SettingEntry) => entry.key === key)
}
