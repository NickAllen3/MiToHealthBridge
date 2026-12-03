# 小米手环游泳记录 → Apple 健康回填工程

把小米手环 10 记录的泳池游泳数据回填进 Apple「健康」，补齐 Apple 健身端残缺的距离、能量、划水数与心率。

> **当前方案（已真机验收）：iPhone 单机直连。** 自用 iOS App MiToHealthBridge 内置小米云端登录与拉取逻辑（从 Python `mifit` 库移植到 Swift），扫码登录后自动同步并写入健康库，不再依赖 Mac 中转和文件导入。原先的「Mac 导出 JSON → 手机导入」链路仍保留作兜底。

## 0. 开源须知与免责声明

- **非官方、非合作项目**：本项目与小米（Xiaomi/Redmi）、Apple 无隶属或合作关系；`MiToHealthBridge`、HealthKit、小米运动健康等名称归各自权利人所有。
- **逆向接口，风险自负**：直连使用的是小米云端非公开接口与逆向得到的签名/加密口径，可能随版本、风控或协议变更而失效；本仓库仅供个人学习与自用研究，请勿用于批量抓取、分发他人数据或任何商业用途。
- **AS IS**：软件按「现状」提供，不提供任何明示或默示担保；因使用本项目导致的账号风控、数据或其他损失，由使用者自行承担。许可证见 [LICENSE](LICENSE)（Apache-2.0）。
- **仓库不含敏感内容**：不包含账号凭证、登录会话、真实运动数据、离线加密/明文二进制样本、编译产物与设备描述文件；首次使用需在你自己的设备上扫码登录。
- **签名需自备**：工程内的 Team ID、Bundle ID 请替换为你自己的 Apple 开发者账号；HealthKit 能力在你自己的签名下生效。

## 1. 架构

```
┌──────────────────────── iPhone / MiToHealthBridge ────────────────────────┐
│  扫码登录小米账号 ─▶ 自动拉取游泳记录 ─▶ 核对 ─▶ 去重 ─▶ 写入 HealthKit    │
│  （MiAuth / MiTransport / MiCrypto，Swift 直连小米云端）                     │
│  SwiftData 留存专项指标与快照                                                │
└───────────────────────────────────────────────────────────────────────────┘

兜底链路（可选）：Mac `mifit_data/export_swim.py` 导出 swim_*.json → AirDrop → App 内「导入 JSON」
```

- 主链路全部在 iPhone 上完成，HealthKit 仅 iOS/watchOS 可写。
- 直连实现的设计、加密口径与联调记录见 `iOS直连小米云端_移植设计.md`。

## 2. 目录结构

| 路径 | 作用 |
|---|---|
| `iOS直连小米云端_移植设计.md` | **直连方案设计与联调记录**：模块对应、接口字段、加密口径、修复历史 |
| `iOS写入端规格.md` | 写入端规格：授权、模型、字段映射、写入流程、去重、口径 |
| `小米运动健康同步Apple健身_可行性评估与工程计划.md` | 主计划：数据对比、可行性拆解、分期与风险 |
| `回填验收报告_20261202.md` | 真机回填验收记录（本地留存，含个人记录，不入库） |
| `schemas/swim-workout.schema.json` | 标准 JSON 契约 v1.0（兜底导入用） |
| `samples/`、`exports/` | 本地真实样例与导出产物，含个人数据，**不入库**；可参照 Schema 自造脱敏样例 |
| `mifit_data/export_swim.py` | Mac 导出脚本（兜底） |
| `mifit_data/relogin.py` | Mac 扫码登录（会话失效时重跑） |
| `mifit_data/compare_records.py` | 下载游泳 RECORD 原始二进制（逆向用） |
| `mifit_data/逆向记录_format9.md` | record 二进制逆向归档（未闭合） |
| `iOS/MiToHealthBridge.xcodeproj` | iOS App 工程 |
| `iOS/MiToHealthBridge/Sources/` | Swift 源码：MiCloud 直连模块 / 模型 / HealthKit 服务 / 导入编排 / 界面 |

## 3. 使用流程（iPhone 直连）

1. 打开 MiToHealthBridge → 点 **连接小米账号（扫码）**。
2. 弹窗先显示「正在向小米申请二维码…」，随后出现二维码；用**小米运动健康 App** 扫码批准。
3. 批准后自动同步：弹窗显示进度圈「登录成功，正在从小米同步游泳记录…」，完成后自动回到主界面，记录进入「待写入」列表。
4. 选择**重复记录策略**（默认跳过已有）；如需兜底心率阈值，在首页填写最大心率。
5. 点 **全部写入健康** 或单条 **写入健康**；首次写入会弹健康授权。

- 日期窗口在「从小米拉取」区调整（默认近 30 天）；登录后可随时手动点「从小米拉取游泳记录」重新拉取。
- 会话存于 Keychain，下次打开无需重新扫码；令牌失效时 App 自动用 passToken 续期。

## 4. Mac 兜底链路（可选）

仅当需要离线留档或直连不可用时使用。

### 4.1 环境

- Python 3.12，第三方库 `mifit` 经 uv 安装；可执行与解释器路径：
  - `mifit`：`~/.local/bin/mifit`
  - venv Python：`~/.local/share/uv/tools/mifit/bin/python`

### 4.2 登录（仅首次 / 会话失效）

```bash
cd mifit_data
~/.local/share/uv/tools/mifit/bin/python relogin.py
```

按终端提示用小米 App 扫码批准；会话存于 `~/.mifit/session.json`。

### 4.3 导出游泳记录

```bash
cd mifit_data

# 单日，导出并做 Schema 校验
~/.local/share/uv/tools/mifit/bin/python export_swim.py 2026-11-04 --validate

# 日期范围（含首尾两天），批量导出
~/.local/share/uv/tools/mifit/bin/python export_swim.py 2026-11-01 2026-11-30 --validate

# Apple 区间预览：手动最大心率（优先）
~/.local/share/uv/tools/mifit/bin/python export_swim.py 2026-11-04 --hrmax 180 --validate

# 或按年龄+性别估算最大心率（男 220-age，女 206-0.88*age）
~/.local/share/uv/tools/mifit/bin/python export_swim.py 2026-11-04 --age 35 --sex male --validate
```

- 产物默认写到 `exports/swim_<起始日>[_<结束日>].json`；`--validate` 逐条对照 Schema，不通过则退出码 3。
- 导出后通过 AirDrop / iCloud 存到 iPhone「文件」App，在 App 右上角 **导入 JSON**。

## 5. 写入端（iOS App）

### 5.1 工程信息

- 名称：MiToHealthBridge；Bundle ID 与 Team ID 在工程内按你自己的开发者账号填写（`DEVELOPMENT_TEAM` / `PRODUCT_BUNDLE_IDENTIFIER`）。
- 部署目标：**iOS 17.0+**；SwiftUI + HealthKit + SwiftData；签名含 HealthKit capability。
- 真机已验收；模拟器可编译跑界面，健康库行为不完整。

### 5.2 编译与安装

```bash
cd iOS
xcodebuild -project MiToHealthBridge.xcodeproj -scheme MiToHealthBridge \
  -destination 'generic/platform=iOS' -configuration Debug -allowProvisioningUpdates build
xcrun devicectl device install app --device <UDID> <DerivedData 下的 .app 路径>
```

### 5.3 真机验证清单（2026-12-02 全部通过）

- [x] 扫码登录 → STS 换令牌 → Keychain 持久化；令牌失效自动续期。
- [x] 批准后自动同步，弹窗进度圈，完成后回主界面。
- [x] 拉取近 30 天 3 条游泳（225 / 1025 / 1000 米），距离/时长/能量/心率/趟数与 Mac 导出基线一致。
- [x] 专项指标（划频、Swolf、训练负荷、恢复时间、有氧无氧效果）完整解析并在核对页展示。
- [x] 写入后「健康」App 出现游泳 Workout，时长/距离/主动能量/均心率/池长正确；活动与锻炼圆环计入。
- [x] Apple 口径心率区间五档时长按最大心率百分比重算；阈值优先用系统区间，否则用兜底值。
- [x] 重复记录按策略跳过 / 覆盖 / 并存。

## 6. 数据落点对照（小米 → HealthKit）

| 小米字段 | HealthKit 落点 | 说明 |
|---|---|---|
| 距离 | `distanceSwimming` 样本 | 米 |
| 活动卡路里 | `activeEnergyBurned` 样本 | 驱动活动圆环；勿用总卡顶替 |
| 总卡路里 | Workout metadata（仅留存） | 健身 App 不展示 |
| 划水数 | `swimmingStrokeCount` 样本 | 次 |
| 分钟心率 | `heartRate` 样本序列 | 1 分钟/条 |
| Apple 口径五档区间时长 | iOS 27+ 框架 zone 配置 + 本地归档 | 按最大心率百分比重算，不复用小米五段 |
| 趟数、池长、主泳姿、室内/泳池 | Workout metadata | 部分展示受限 |
| 划频、Swolf 汇总、**小米口径**心率区间、训练负荷/恢复时间/有氧无氧效果 | **仅 SwiftData 本地留存** | HealthKit 无对应展示类型 |

### 6.1 Apple 口径心率区间

- 规则：Z1 <60% · Z2 60–70% · Z3 70–80% · Z4 80–90% · Z5 ≥90% 最大心率。
- 阈值优先读取 Apple 健康/Watch 的现有区间配置；系统未配置时，在首页「心率区间阈值（兜底）」填最大心率；都未配置则不生成 Apple 区间。

## 7. 已知边界与限制

- **来源身份不可伪装**：写入方被健康库记为本 App，无法伪装成 Apple Watch；健身 App 的 Watch 原生界面（Swolf 视图、分段 Splits 页、泳姿标签）依赖手表实时传感器会话链路，第三方 Builder 回填不触发该渲染。
- **字段封顶线**：划频、训练负荷、恢复时间、有氧/无氧效果、心率区间时长、元气值、训练感受无 HealthKit 对应类型，仅本地留存。
- **颗粒度**：心率当前为分钟级；秒级序列与每趟分段卡在 record 文件逆向（见 `mifit_data/逆向记录_format9.md`）。
- **口径不可照搬**：小米五段心率区间仅自留对照；写入展示的 Apple 五档由心率序列按 Apple 百分比重算。训练效果分值体系两端不同，未做换算；活动/总卡路里勿对调。
- **重复记录**：小米官方直连若仍写入残缺记录，会与本 App 回填记录并存；建议二选一，或在 App 内按时间区间清理旧的小米来源记录。
- **直连依赖非公开接口**：小米云端登录与健康域接口均为逆向所得，接口或风控变更可能导致失效；届时可回退到 Mac 导出链路。

## 8. 未决项

1. **record 二进制逆向**：format 9 v3 游泳记录头部分字段已锁定，分段结构与逐点字段未闭合；解锁路径见逆向归档文档（APK parser 对照 / 多样本差分）。
2. **开放平台备选**：小米健康开放云接口（`hlthopen.io.mi.com/healthkit/sportRecords/all`）面向合作方，个人能否接入未验证。
3. **海外账号**：地区域名前缀为精简版，首版仅以 cn 账号实测；其他地区待验证。
