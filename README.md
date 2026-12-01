# 京行地图 · HarmonyOS 客户端

北京出行辅助工具：把公开的进京证执法点位、早晚高峰限行点位和检查站整理到一张地图上，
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
tools/          构建与自查脚本（提审前门禁、热区自查、判定口径真值库）
docs/           设计、运维、法务与发布记录
```

## 构建

需要 DevEco Studio（含 HarmonyOS SDK 26.0.0）。

1. 生成构建配置：`cp build-profile.example.json5 build-profile.json5`
2. 在 `build-profile.json5` 的 `signingConfigs` 里填本机证书路径与口令
   （步骤见 `docs/ops/证书签名-构建打包-AGC上传操作指南.md`）。仓库不存放任何签名材料。
3. 构建：

```bash
# 验证包（可侧载）
hvigorw --mode module -p product=default -p buildMode=release assembleHap --no-daemon

# 上架包（需 AGC 发布证书，不能侧载）
hvigorw --mode module -p product=jingxing -p buildMode=release assembleHap --no-daemon
```

产物：`entry/build/<product>/outputs/<product>/entry-<product>-signed.hap`

## 提审前自查

```bash
python tools/pre_release_check.py      # 11 项门禁：口径常量、判定、版本、隐私政策一致性
python tools/audit_hit_area.py         # 可点控件热区是否 ≥40vp（需连接设备）
```

## 合规

- 隐私政策：`docs/legal/privacy-policy.md`（线上版本见 https://jingxingmap.top ）
- 应用不申请方向传感器、不采集精确定位以外的个人信息，详见隐私政策。

## 许可

个人项目，未声明开源许可；如需引用请先联系作者。
