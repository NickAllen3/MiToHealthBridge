# iOS 写入端工程规格：小米游泳记录回填 Apple 健康

> 对接契约：`schemas/swim-workout.schema.json`（v1.0）；样例 `samples/sample_swim_20261104.json`。
> 本文规定 iPhone 端 App 如何把标准 JSON 转写为 HealthKit 记录。仅自用，不涉及上架分发。

---

## 1. 前提与技术栈

- **平台**：iOS 17.0+（SwiftUI + HealthKit + SwiftData；SwiftData 要求 iOS 17）；写入必须在 iPhone 上完成，Mac 不能写本机健康库。
- **回填历史记录**：用 `HKWorkoutBuilder`（非实时会话）。实时手表采集才用 `HKWorkoutSession` / `HKLiveWorkoutBuilder`，本项目不涉及。
- **数据来源**：取数端产出的标准 JSON，经 AirDrop / “文件” App 导入；App 内先展示核对，人工确认后再写入。
- **本地留存**：SwiftData 保存 HealthKit 无对应类型的专项指标与原始 JSON 快照。

### 1.1 需要授权的 HealthKit 类型

| 方向 | 类型 | 用途 |
|---|---|---|
| 写入 | Workout（`.swimming`） | 回填游泳记录本体 |
| 写入 | `activeEnergyBurned` | 主动能量样本（活动圆环） |
| 写入 | `distanceSwimming` | 游泳距离样本 |
| 写入 | `swimmingStrokeCount` | 总划水数样本 |
| 写入 | `heartRate` | 逐分钟心率样本 |
| 读取 | Workout | 去重查询（同类型、时间区间） |
| 读取 | 上述样本类型 | 核对已有统计、避免重复 |

> 授权在首次写入前由系统弹窗申请；读、写权限分别授权。

---

## 2. 数据模型（Swift，对应 Schema）

```swift
struct SwimWorkout: Codable {
    let schemaVersion: String
    let exportedAt: Date
    let source: Source
    let workout: WorkoutSummary
    let heartRateSeries: [HRPoint]
    let hrZonesXiaomi: HRZones?
    let trainingMetrics: TrainingMetrics?
    let segments: [Segment]
    let notes: [String]
}

struct Source: Codable {
    let vendor: String
    let device: String?
    let recordRef: String?
    let sportTypeCode: Int
    let sportLabel: String
    let timezoneOffsetS: Int
}

struct WorkoutSummary: Codable {
    let startAt: Date
    let endAt: Date
    let durationS: Double
    let distanceM: Double?
    let activeEnergyKcal: Double?
    let totalEnergyKcal: Double?
    let avgHeartRateBpm: Int?
    let maxHeartRateBpm: Int?
    let minHeartRateBpm: Int?
    let avgPaceSPer100m: Double?
    let fastestPaceSPer100m: Double?
    let slowestPaceSPer100m: Double?
    let laps: Int?
    let strokeCount: Int?
    let avgStrokeFrequency: Double?
    let maxStrokeFrequency: Double?
    let avgSwolf: Double?
    let bestSwolf: Double?
    let mainStroke: Stroke?
    let poolLengthM: Double?
}

struct HRPoint: Codable { let epochS: Int; let bpm: Int? }
struct Stroke: Codable { let code: Int?; let label: String? }
struct HRZones: Codable {
    let warmUpS: Double?; let fatBurningS: Double?; let aerobicS: Double?
    let anaerobicS: Double?; let extremeS: Double?
}
struct TrainingMetrics: Codable {
    let aerobicEffect: Double?; let anaerobicEffect: Double?
    let trainingLoadTl: Double?; let recoveryTimeH: Double?
    let vitality: Double?; let trainingExperienceCode: Int?
}
struct Segment: Codable {
    let index: Int; let distanceM: Double?; let durationS: Double?
    let paceSPer100m: Double?; let strokeCount: Int?; let swolf: Double?
    let stroke: Stroke?
}
```

> 解码注意：JSON 字段为蛇形（`start_at` 等），用 `JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase`；`epoch_s` 等个别字段按需自定义解码。日期按带偏移 ISO-8601 解析。

---

## 3. JSON → HealthKit 完整映射表

### 3.1 Workout 本体

| JSON 字段 | HealthKit 落点 | 单位 / 取值 | 说明 |
|---|---|---|---|
| `workout.startAt` / `endAt` | Workout start/end Date | — | 直接使用；时长以 `duration_s` 为准校验 |
| `sportLabel = pool_swim` | `HKWorkoutActivityType.swimming` | — | 室内泳池 |
| `workout.distance_m` | `distanceSwimming` 汇总样本 + Workout 统计 | 米 | 样本起止 = 整场 |
| `workout.active_energy_kcal` | `activeEnergyBurned` 汇总样本 | 千卡→焦耳写入 | 驱动活动圆环 |
| `workout.total_energy_kcal` | 自定义 metadata（不单独建样本） | 千卡 | HealthKit 统计以主动能量为准；总卡仅留存对照 |
| `workout.stroke_count` | `swimmingStrokeCount` 汇总样本 | 次 | — |
| `workout.laps` | 自定义 metadata（`x-laps`） | 趟 | HealthKit 无趟数汇总类型 |
| `workout.pool_length_m` | `HKWorkoutConfiguration.lapLength`（HKQuantity 米）+ `HKMetadataKeyLapLength` | 米 | 优先用 JSON 值；为 null 或越界（<10 / >100m）时按 `距离/趟数` 反推取整；仍无则按未知水域，不标 pool |
| 室内泳池 | `HKMetadataKeyIndoorWorkout = true` | Bool | — |
| 游泳地点 | `HKWorkoutConfiguration.swimmingLocationType = .pool` + `HKMetadataKeySwimmingLocationType` | `HKWorkoutSwimmingLocationType.pool` | 配置层必须同时给合法 lapLength，否则 HealthKit 报 `Invalid lap length for pool swimming` |
| `workout.main_stroke` | `HKMetadataKeySwimmingStrokeStyle` | 见 3.3 枚举映射 | 主泳姿挂 Workout metadata |
| 来源标记 | 自定义 metadata：`x-source-vendor` / `x-source-device` / `x-source-start-epoch` / `x-schema-version` | — | 去重与识别用，健身 App 不展示 |

### 3.2 心率时序

| JSON 字段 | HealthKit 落点 | 单位 / 起止 |
|---|---|---|
| `heart_rate_series[]` | 逐条 `heartRate` 样本 | 单位 `count/min`；第 i 条区间 `[epoch_i, epoch_{i+1})`，末条到 `endAt`；`bpm=null` 跳过 |

- 写入前按 `epoch_s` 升序（取数端已排序，写入端再排一次兜底）。
- 汇总平均/最大/最小心率由样本统计得出即可；JSON 里的 `avg/max/min_heart_rate_bpm` 用于核对，不一致时在核对页标注，不强行覆盖样本统计。

### 3.3 泳姿编码映射（小米 → `HKSwimmingStrokeStyle`）

| `main_stroke.code` | 小米含义 | HKSwimmingStrokeStyle |
|---|---|---|
| 1 | 蛙泳 breaststroke | `.breaststroke` (4) |
| 2 | 自由泳 freestyle | `.freestyle` (2) |
| 3 | 仰泳 backstroke | `.backstroke` (3) |
| 4 | 蝶泳 butterfly | `.butterfly` (5) |
| 5 | 混合泳 medley | `.mixed` (1) |
| 其他 / null | 未知 | `.unknown` (0) |

### 3.4 分段（`segments[]`，逆向成功后启用）

| JSON 字段 | HealthKit 落点 |
|---|---|
| 段起止（由 index/distance/duration 推得） | `HKWorkoutEvent`（lap 事件） |
| 分段泳姿 | 事件 metadata `HKMetadataKeySwimmingStrokeStyle` |
| 分段 Swolf | 事件 metadata `HKMetadataKeySWOLFScore` |
| 分段划水数/配速 | 事件自定义 metadata 键 |

> 当前 `segments` 为空数组，本节先留接口；健身 App 对第三方 lap 事件的展示有限，需真机确认。

### 3.5 仅本地留存（不写入 HealthKit 展示层）

下列类型 HealthKit 无对应展示类型，写入 SwiftData 本地表 +  Workout 自定义 metadata 备份，**不建 HealthKit 样本**：

- 划频 `avg/max_stroke_frequency`
- Swolf 汇总 `avg/best_swolf`（汇总值；分段 Swolf 走 3.4）
- 心率区间 `hr_zones_xiaomi.*`
- 训练评估 `training_metrics.*`（有氧/无氧效果、训练负荷、恢复时间、元气、训练感受）
- 总卡路里对照值、配速三段值（配速可由距离/时间推算，仅留存对照）

### 3.6 Apple 口径心率区间重算

不照搬小米五段时长，而是用回填的逐分钟心率序列，按 **Apple 划分规则**重新分档统计。

**Apple 五档（最大心率百分比）**：Z1 <60% · Z2 60–70% · Z3 70–80% · Z4 80–90% · Z5 ≥90% HRmax；内部分界为 60/70/80/90% 四个阈值，首档无下界、末档无上界。

**阈值来源（优先级）**：
1. iOS 27+ 读取 `HKHealthStore.preferredWorkoutZoneConfiguration(for: .heartRate)`，复用 Apple 在健康/Watch 里的现有边界（系统按生日估算，或用户手动设置），与健身 App 口径一致。
2. 系统未返回（缺生日/未配置）→ 用 App 内手动填写的最大心率（`UserDefaults` 键 `bridge.manualHrMax`）按百分比算边界。
3. 两者都无 → 不生成 Apple 区间，仅保留小米口径，核对页提示未配置。

**落点**：
- iOS 27+：`builder.setCustomZoneConfiguration(_:for: .heartRate)` 把边界交给框架，框架按已写入的心率样本自动统计各档时长并挂到 Workout。
- App 同时按同一边界本地归档一份五档秒数（`AppleZones.Result`），存 SwiftData 并在核对页展示，作为框架展示受限时的备份。
- 低于 iOS 27：无区间 API，仅本地归档留存，健身 App 不显示。

**注意**：阈值取设备当前配置归档历史记录；分档准确性取决于健康库生日/区间是否已配置。心率为分钟级，各档时长按每点 60 秒累计。

**取数端离线预览**：Python 导出 JSON 另含 `hr_zones_apple` 字段，在 Mac 上按同一边界规则先算一份五档时长供离线对照。阈值来源为 `manual_hrmax`（`--hrmax`）或 `age_estimate`（`--age --sex`），无来源时 `available=false`、各档置 null。该预览不参与真机写入，最终以 HealthKit 系统配置为准。

---

## 4. 写入流程

```
导入 JSON 文件
  → 解码 + Schema 校验（缺字段/类型不符 → 标记异常，不写入）
  → 核对页：展示摘要、心率点数、专项指标，人工确认/修正
  → 去重检查（见第 5 节）
  → 构造 WorkoutConfiguration（swimming / 室内 / 地点）
  → HKWorkoutBuilder：addMetadata → beginCollection(at:)
  → builder.addSamples(汇总样本: 距离 / 主动能量 / 划水数)
  → builder.addSamples(心率样本序列)
  → （可选）addWorkoutActivity / lap 事件
  → endCollection(at:)
  → finishWorkout → 保存 Workout
  → 保存后 store.add(样本, to: workout) 兜底关联
  → SwiftData 留存原始 JSON 快照 + 专项指标 + 写入状态(已写入/已去重/失败)
```

### 4.1 关键骨架（Swift，async/await；已在工程中落地）

> 真实异步方法名以 SDK 为准：`beginCollection(at:)`、`addSamples(_:)`、`endCollection(at:)`、`addMetadata(_:)`；`finishWorkout` 仅回调版，用 `withCheckedThrowingContinuation` 包装。

```swift
let store = HKHealthStore()
let builder = HKWorkoutBuilder(healthStore: store,
                               configuration: workoutConfig,  // .swimming, .indoor
                               device: nil)

try await builder.addMetadata(metadata)
try await builder.beginCollection(at: summary.startAt)

// 汇总样本
let distanceSample = HKQuantitySample(type: .distanceSwimming,
    quantity: HKQuantity(unit: .meter(), doubleValue: summary.distanceM ?? 0),
    start: summary.startAt, end: summary.endAt)
let energySample = HKQuantitySample(type: .activeEnergyBurned,
    quantity: HKQuantity(unit: .kilocalorie(), doubleValue: summary.activeEnergyKcal ?? 0),
    start: summary.startAt, end: summary.endAt)
let strokeSample = HKQuantitySample(type: .swimmingStrokeCount,
    quantity: HKQuantity(unit: .count(), doubleValue: Double(summary.strokeCount ?? 0)),
    start: summary.startAt, end: summary.endAt)

var samples = [distanceSample, energySample, strokeSample]

// 心率样本（逐分钟）
let hrSamples = workout.heartRateSeries.compactMap { point -> HKQuantitySample? in
    guard let bpm = point.bpm else { return nil }
    let start = Date(timeIntervalSince1970: Double(point.epochS))
    let end = start.addingTimeInterval(60)
    return HKQuantitySample(type: heartRateType,
        quantity: HKQuantity(unit: HKUnit(from: "count/min"), doubleValue: Double(bpm)),
        start: start, end: end)
}
samples.append(contentsOf: hrSamples)

try await builder.addSamples(samples)
try await builder.endCollection(at: summary.endAt)

// finishWorkout 为回调版，包装成 async
guard let saved = try await builder.finishWorkout() else { throw ... }
try await store.add(samples, to: saved)  // 兜底关联
```

---

## 5. 去重与重复记录处理

### 5.1 查重规则
写入前查询 HealthKit：
- 类型 `HKWorkoutActivityType.swimming`；
- 时间区间与本次 `[startAt, endAt]` 重合（起止各容差 60 秒）；
- metadata `x-source-vendor == "xiaomi_mi_fitness"` 且 `x-source-start-epoch` 相同。

### 5.2 三种处理策略（用户在设置里选，默认“跳过”）
1. **跳过**：已存在同源记录 → 不重复写入，本地标记 `已存在`。
2. **覆盖**：删除旧的同源 Workout 及其关联样本，再写入新的。
3. **并存**：不推荐；仅调试用。

### 5.3 与小米官方直连的重复
小米 App 仍可能向健康库写入一条残缺的同源记录。两条来源不同（来源 App 不同），去重查询只认本 App 标记。需在使用说明里明确二选一：
- 要么关闭小米→健康的游泳写入，只保留本 App 回填；
- 要么在 App 内提供“删除小米来源旧记录”的辅助操作（按时间区间 + 来源识别），避免一次游泳出现两条。

---

## 6. 圆环与统计

- **锻炼圆环**：由保存的 Workout 时长自动计入，无需额外操作。
- **活动圆环**：按关联的 `activeEnergyBurned` 样本计入；务必写主动能量（`active_energy_kcal=654`），不要用总卡（701）顶替。
- **站立圆环**：游泳不涉及，不写。
- Workout 统计：距离、主动能量、划水数由关联样本汇总；心率统计由心率样本得出。

---

## 7. 单位与口径约定

- 距离米；能量千卡（写入 HealthKit 时内部转焦耳/用 `.kilocalorie()`）；心率 `count/min`；时长秒；配速秒/100米（HealthKit 不配速类型，仅留存）。
- 缺失值 `null` 不写样本、不写 0。
- 心率区间、训练效果保留小米口径，**不按 Watch 绝对值分档重算**（重算需要逐点心率，且属于展示层能力，留作后续）。
- 写入 Workout 的设备字段 `device` 留空或标记为本 App；**来源 App 由系统记录，无法伪装成 Apple Watch**。

---

## 8. 边界与真机待验证项

1. **第三方 Workout 展示**：健身 App 对回填记录渲染哪些字段（距离/时长/能量/心率曲线可见性、lap/Swolf/泳姿是否显示）需在真机逐版本确认；规格不承诺 Watch 原生界面。
2. **分钟级心率曲线**：样本按分钟写入，曲线颗粒度为分钟；秒级序列待取数端逆向后升级。
3. **总能量 vs 主动能量**：HealthKit Workout 统计以主动能量为主；总卡仅 metadata 留存。
4. **隐私与授权**：写入类型需逐项授权；拒绝授权的类型跳过并记录，不阻断其他字段写入。
5. **离线导入**：JSON 经文件 App 导入；App 需处理文件解析失败、时区错乱、重复导入。

---

## 9. 实现清单（建议顺序）

| 步骤 | 内容 | 依赖 |
|---|---|---|
| 1 | 工程骨架：SwiftUI、HealthKit 授权、文件导入、Codable 模型 | — |
| 2 | 解码 + Schema 校验 + 核对页（展示摘要/心率点数/专项，可修正） | Schema |
| 3 | 去重查询与三策略（跳过/覆盖/并存） | 步骤 2 |
| 4 | Builder 写入 Workout + 距离/能量/划水/心率样本 | 步骤 3 |
| 5 | SwiftData 留存专项指标与原始快照、写入状态 | 步骤 4 |
| 6 | metadata 来源标记、泳姿映射、池长/Swolf 键 | 步骤 4 |
| 7 | 真机验证展示范围、圆环计入、重复记录处理 | 步骤 4–6 |
| 8 | （逆向成功后）分段 lap 事件与秒级心率接入 | 取数端 segments |

### 最小闭环（先做）
步骤 1–4 + 7 摘要部分：导入 JSON → 核对 → 回填一条带距离/时长/主动能量/划水数/分钟心率的游泳 Workout，跑通全链路；专项指标本地留存。
