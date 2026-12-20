# 京行 · HarmonyOS 客户端

外地车在京出行辅助工具：把公开的进京证执法点位、早晚高峰限行点位和检查站整理到一张地图上，
配合路线规划提示沿途可能被拍的位置，并展示当日尾号限行。

> 点位来自公开信息整理，仅供参考，不作为执法依据。数据纠错走应用内「反馈」。

## 功能

- **点位地图**：四类点位分色（六环内进京证 / 高峰期限行 / 停拍个例 / 六环外区域），
  支持按类型筛选、按视口加载与网格抽稀。
- **路线规划**：驾车方案 + 沿途拍摄点评估（距离、拍摄朝向是否指向本车），
  支持手动途经点、规避重规划与步行通道兜底。
- **今日限行**：北京市交通委开放接口，按自然日刷新。
- **收藏与规划历史**：一键重算历史路线。
- **反馈**：点位纠错、功能建议，可附带版本与运行信息。

## 技术栈

- ArkTS / ArkUI，HarmonyOS SDK 26.0.0（`targetSdkVersion` / `compatibleSdkVersion`）
- 华为 Map Kit（地图、相机、点位图层）
- 无第三方运行时依赖

## 目录

```
entry/src/main/ets/
  pages/        页面（MapPage / FavoritesPage / MinePage / 设置与法务页）
  components/   通用组件（顶栏、搜索、路线面板、信息卡…）
  map/          地图内核封装（MapEngine：点位、图层、相机、生命周期）
  services/     业务服务（点位数据、限行、路线搜索、收藏、账号…）
  models/       数据模型与内置点位基线
  utils/        主题常量、日志、诊断
```

## 构建

需要 DevEco Studio（含 HarmonyOS SDK 26.0.0）。

1. 生成构建配置：`cp build-profile.example.json5 build-profile.json5`
2. 在 `build-profile.json5` 的 `signingConfigs` 里填本机证书路径与口令。
   仓库不存放任何签名材料。
3. 构建：

```bash
# 验证包（可侧载）
hvigorw --mode module -p product=default -p buildMode=release assembleHap --no-daemon

# 上架包（需 AGC 发布证书，不能侧载）
hvigorw --mode module -p product=jingxing -p buildMode=release assembleHap --no-daemon
```

产物：`entry/build/<product>/outputs/<product>/entry-<product>-signed.hap`

## 最近新增点位数据约定

“近7天收录”按北京时间今天及前六个自然日判断，地图放大到街道级显示“新”角标。
它仅表示数据首次收录，不表示摄像头新安装或开始执法；修改名称、拍向、状态不重置日期。

生产端需同时提供以下字段：

| 字段 | 含义 |
| --- | --- |
| firstSeenAt | YYYY-MM-DD 或 ISO 时间；无时区日期按北京时间解释 |
| firstSeenSource | observed：与上一版坐标集比对发现；manual：人工创建；legacy 或缺失：历史导入未知 |

只有 observed / manual 的合法日期参与标新；未知历史数据保留原字段但不猜测首次收录时间。
首次整库导入不能统一标新，后续抓取按经纬度六位小数稳定键保留首次收录信息。
仅升级客户端不会追认旧数据，数据生产端也需发布包含来源标记的新版本。
更新名单按同一坐标稳定键定位，路名和每次重排的数字 id 均不作为点位身份。

客户端回归：Node 24+ 执行 node --test entry/src/test/camera-recency.test.mjs entry/src/test/bjz.test.mjs。

## 许可

个人项目，未声明开源许可；如需引用请先联系作者。
