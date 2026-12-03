import SwiftUI
import SwiftData

struct RecordDetailView: View {
    let workout: SwimWorkout
    let state: ImportManager.ImportState
    let manager: ImportManager
    @Environment(\.modelContext) private var context

    var body: some View {
        List {
            summarySection
            heartRateSection
            appleZoneSection
            localOnlySection
            notesSection
            writeSection
        }
        .navigationTitle("记录核对")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var s: WorkoutSummary { workout.workout }

    private var summarySection: some View {
        Section("摘要（写入健康库）") {
            row("开始", s.startAt)
            row("结束", s.endAt)
            row("时长", duration(s.durationS))
            row("距离", m(s.distanceM))
            row("主动能量", kcal(s.activeEnergyKcal))
            row("总能量（仅留存）", kcal(s.totalEnergyKcal))
            row("平均心率", bpm(s.avgHeartRateBpm))
            row("最大 / 最小心率", "\(s.maxHeartRateBpm.map { "\($0) bpm" } ?? "—") / \(s.minHeartRateBpm.map { "\($0) bpm" } ?? "—")")
            row("趟数", s.laps.map { "\($0)" })
            row("划水数", s.strokeCount.map { "\($0)" })
            strokePickerRow
            poolPickerRow
        }
    }

    // MARK: - 泳姿 / 泳池长度覆盖

    private let strokeOptions: [(code: Int?, label: String)] = [
        (nil, "自动（云端）"),
        (1, "蛙泳"), (2, "自由泳"), (3, "仰泳"), (4, "蝶泳"), (5, "混合泳"),
    ]
    private let poolOptions: [(meters: Double?, label: String)] = [
        (nil, "自动（云端/估算）"), (25, "25 米"), (50, "50 米"),
    ]

    private var currentStrokeCode: Int? {
        manager.overrideStrokeCode[workout.id] ?? workout.workout.mainStroke?.code
    }
    private var currentStrokeLabel: String {
        guard let code = currentStrokeCode else { return "自动（云端）" }
        return strokeOptions.first { $0.code == code }?.label ?? "未知"
    }
    private var currentPoolLabel: String {
        guard let p = manager.overridePoolLength[workout.id] ?? workout.workout.poolLengthM else {
            return "自动（云端/估算）"
        }
        return "\(Int(p)) 米"
    }

    private var strokePickerRow: some View {
        HStack {
            Text("主泳姿").foregroundColor(.secondary)
            Spacer()
            Menu(currentStrokeLabel) {
                ForEach(strokeOptions, id: \.label) { opt in
                    Button(opt.label) { manager.setStrokeCode(opt.code, for: workout.id) }
                }
            }
        }
    }

    private var poolPickerRow: some View {
        HStack {
            Text("泳池长度").foregroundColor(.secondary)
            Spacer()
            Menu(currentPoolLabel) {
                ForEach(poolOptions, id: \.label) { opt in
                    Button(opt.label) { manager.setPoolLength(opt.meters, for: workout.id) }
                }
            }
        }
    }

    private var heartRateSection: some View {
        Section("心率时序") {
            row("采样点数", "\(workout.heartRateSeries.count)")
            row("采样级别", sampleLevel)
        }
    }

    /// 按点密度推断采样级别：点数接近时长（秒）即为秒级，否则为分钟级回退。
    private var sampleLevel: String {
        let points = workout.heartRateSeries.count
        guard let start = BridgeDate.parse(workout.workout.startAt),
              let end = BridgeDate.parse(workout.workout.endAt),
              end > start else {
            return points > 0 ? "\(points) 点" : "无心率数据"
        }
        let duration = Int(end.timeIntervalSince(start))
        if duration > 0, points >= duration / 2 {
            return "秒级（RECORD 1 Hz）"
        }
        return "分钟级（云端汇总回退）"
    }

    private var appleZoneSection: some View {
        Section("Apple 口径心率区间（按最大心率百分比重算）") {
            if let zones = manager.appleZones[workout.id] {
                row("边界来源", zones.sourceLabel)
                if !zones.thresholdsBpm.isEmpty {
                    row("分界阈值", zones.thresholdsBpm.map { "\(Int($0))" }.joined(separator: " / ") + " bpm")
                }
                row("Zone 1 <60%", sec(zones.zone1S))
                row("Zone 2 60–70%", sec(zones.zone2S))
                row("Zone 3 70–80%", sec(zones.zone3S))
                row("Zone 4 80–90%", sec(zones.zone4S))
                row("Zone 5 ≥90%", sec(zones.zone5S))
            } else {
                Text("写入后按 Apple 系统区间阈值统计；若健康库未配置生日/区间，需先在本 App 设置最大心率。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    private var localOnlySection: some View {
        Section("专项指标（仅本地留存，健身 App 不展示）") {
            row("平均配速", pace(s.avgPaceSPer100m))
            row("最快配速", pace(s.fastestPaceSPer100m))
            row("平均 / 最佳 Swolf", "\(s.avgSwolf.map { String($0) } ?? "—") / \(s.bestSwolf.map { String($0) } ?? "—")")
            row("平均 / 最大划频", "\(s.avgStrokeFrequency.map { String($0) } ?? "—") / \(s.maxStrokeFrequency.map { String($0) } ?? "—")")
            if let z = workout.hrZonesXiaomi {
                row("热身 / 燃脂 / 有氧 / 无氧 / 极限",
                    [z.warmUpS, z.fatBurningS, z.aerobicS, z.anaerobicS, z.extremeS]
                        .map { sec($0) }.joined(separator: " / "))
            }
            if let t = workout.trainingMetrics {
                row("有氧 / 无氧效果", "\(t.aerobicEffect.map { String($0) } ?? "—") / \(t.anaerobicEffect.map { String($0) } ?? "—")")
                row("训练负荷 TL", t.trainingLoadTl.map { String($0) })
                row("恢复时间", t.recoveryTimeH.map { "\($0) 小时" })
                row("元气值", t.vitality.map { String($0) })
            }
        }
    }

    private var notesSection: some View {
        Section("说明") {
            ForEach(workout.notes ?? [], id: \.self) { note in
                Text(note).font(.footnote).foregroundColor(.secondary)
            }
            Text("心率区间与训练效果为小米口径，与 Watch 绝对值分档不同，未做换算。")
                .font(.footnote).foregroundColor(.orange)
        }
    }

    private var writeSection: some View {
        Section {
            Button {
                Task { await manager.importOne(workout, context: context) }
            } label: {
                HStack {
                    Spacer()
                    Label("写入健康", systemImage: "heart.text.square")
                    Spacer()
                }
            }
            .disabled(state == .importing)
            Text(state.label).foregroundColor(state.tint).font(.caption)
        }
    }

    private func row(_ label: String, _ value: String?) -> some View {
        HStack {
            Text(label).foregroundColor(.secondary)
            Spacer()
            Text(value ?? "—")
        }
    }

    // MARK: - Formatters

    private func m(_ v: Double?) -> String? { v.map { "\(Int($0)) 米" } }
    private func kcal(_ v: Double?) -> String? { v.map { "\(Int($0)) 千卡" } }
    private func bpm(_ v: Int?) -> String? { v.map { "\($0) bpm" } }
    private func duration(_ s: Double?) -> String? {
        guard let s else { return nil }
        let t = Int(s)
        return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }
    private func pace(_ sec: Double?) -> String? {
        guard let sec, sec > 0 else { return nil }
        return String(format: "%d'%02d\"/100m", Int(sec) / 60, Int(sec) % 60)
    }
    private func sec(_ v: Double?) -> String {
        guard let v else { return "—" }
        return zoneDur(v)
    }
    private func zoneDur(_ s: Double) -> String {
        let t = Int(s.rounded())
        if t < 60 { return "\(t)s" }
        return String(format: "%dm %02ds", t / 60, t % 60)
    }
}
