import Foundation

/// 云端原始记录 → 标准 `SwimWorkout`（对齐 Python `export_swim.py` 的 `map_workout`）。
enum MiMapper {
    /// 主泳姿 code → 标签（与 Python `STROKE_LABEL` 一致）。
    private static let strokeLabels: [Int: String] = [
        1: "breaststroke", 2: "freestyle", 3: "backstroke",
        4: "butterfly", 5: "medley",
    ]

    /// 把窗口内的运动记录与心率点组装成待写入列表。
    static func map(rows: [MiWorkoutRow], heartRate: [MiHRPoint]) -> [SwimWorkout] {
        rows.compactMap { row in
            map(row: row, heartRate: heartRate)
        }
    }

    private static func map(row: MiWorkoutRow, heartRate: [MiHRPoint]) -> SwimWorkout? {
        let value = row.value
        guard let start = MiClient.int(value["start_time"]),
              let end = MiClient.int(value["end_time"]), end > start else {
            return nil
        }

        let timezoneUnits = MiClient.int(value["timezone"]) ?? 32
        let offsetS = timezoneUnits * 900

        let protoType = MiClient.int(value["proto_type"]) ?? MiClient.int(value["sport_type"])
        // 仅回填泳池游泳（proto/sport type 9）。
        guard protoType == 9 else { return nil }

        let series = heartRate
            .filter { start <= $0.epochS && $0.epochS <= end }
            .map { HRPoint(epochS: $0.epochS, bpm: $0.bpm) }

        let posture = MiClient.int(value["main_posture"])
        let poolWidth = MiClient.number(value["pool_width"])
        let poolLength: Double? = (poolWidth ?? 0) > 0 ? poolWidth : nil

        let workout = WorkoutSummary(
            startAt: iso(epoch: start, offsetS: offsetS),
            endAt: iso(epoch: end, offsetS: offsetS),
            durationS: MiClient.number(value["duration"]),
            distanceM: MiClient.number(value["distance"]),
            activeEnergyKcal: MiClient.number(value["calories"]),
            totalEnergyKcal: MiClient.number(value["total_cal"]),
            avgHeartRateBpm: MiClient.int(value["avg_hrm"]),
            maxHeartRateBpm: MiClient.int(value["max_hrm"]),
            minHeartRateBpm: MiClient.int(value["min_hrm"]),
            avgPaceSPer100m: MiClient.number(value["avg_pace"]),
            fastestPaceSPer100m: MiClient.number(value["max_pace"]),
            slowestPaceSPer100m: MiClient.number(value["min_pace"]),
            laps: MiClient.int(value["turn_count"]),
            strokeCount: MiClient.int(value["stroke_count"]),
            avgStrokeFrequency: MiClient.number(value["avg_stroke_frequency"]),
            maxStrokeFrequency: MiClient.number(value["max_stroke_freq"]),
            avgSwolf: MiClient.number(value["avg_swolf"]),
            bestSwolf: MiClient.number(value["best_swolf"]),
            mainStroke: Stroke(code: posture, label: posture.flatMap { strokeLabels[$0] }),
            poolLengthM: poolLength
        )

        let source = Source(
            vendor: "xiaomi_mi_fitness",
            device: "小米手环10 陶瓷版",
            recordRef: row.sid,
            sportTypeCode: protoType,
            sportLabel: "pool_swim",
            timezoneOffsetS: offsetS
        )

        let hrZonesXiaomi = HRZones(
            warmUpS: MiClient.number(value["hrm_warm_up_duration"]),
            fatBurningS: MiClient.number(value["hrm_fat_burning_duration"]),
            aerobicS: MiClient.number(value["hrm_aerobic_duration"]),
            anaerobicS: MiClient.number(value["hrm_anaerobic_duration"]),
            extremeS: MiClient.number(value["hrm_extreme_duration"])
        )

        let trainingMetrics = TrainingMetrics(
            aerobicEffect: MiClient.number(value["train_effect"]),
            anaerobicEffect: MiClient.number(value["anaerobic_train_effect"]),
            trainingLoadTl: MiClient.number(value["train_load"]),
            recoveryTimeH: MiClient.number(value["recover_time"]),
            vitality: MiClient.number(value["vitality"]),
            trainingExperienceCode: MiClient.int(value["training_experience"])
        )

        return SwimWorkout(
            schemaVersion: "1.0",
            exportedAt: iso(epoch: Int(Date().timeIntervalSince1970), offsetS: 0),
            source: source,
            workout: workout,
            heartRateSeries: series,
            hrZonesXiaomi: hrZonesXiaomi,
            hrZonesApple: applePreviewNone,
            trainingMetrics: trainingMetrics,
            segments: [],
            notes: [
                "心率为分钟级采样；秒级序列待 record 文件逆向。",
                "hr_zones_xiaomi 为小米口径五段；Apple 五档由写入端按系统区间配置重算。",
            ]
        )
    }

    /// 用 RECORD 解析结果补强：替换为秒级心率，填充逐趟分段（含真实起止 epoch）。
    static func enrich(workout: SwimWorkout, record: ParsedSwimRecord) -> SwimWorkout {
        var copy = workout
        copy.heartRateSeries = record.heartRate
        copy.segments = record.laps.map { lap in
            Segment(
                index: lap.index,
                startEpochS: lap.startS,
                endEpochS: lap.endS,
                distanceM: lap.distanceM.map(Double.init),
                durationS: Double(lap.durationS),
                paceSPer100m: nil,
                strokeCount: lap.strokeCount,
                swolf: nil,
                stroke: Stroke(code: lap.postureCode, label: lap.postureLabel)
            )
        }
        copy.notes = [
            "心率来自 RECORD 二进制秒级采样（1 Hz）；逐趟分段来自 record 文件真实起止。",
            "配速/SWOLF 以云端摘要为准；Apple 五档由写入端按系统区间配置重算。",
        ]
        return copy
    }

    /// 无阈值来源的 Apple 区间离线预览（与 Python `compute_apple_zones` 空结果一致）。
    private static var applePreviewNone: HRZonesApplePreview {
        HRZonesApplePreview(
            available: false,
            source: "none",
            hrmaxBpm: nil,
            thresholdsBpm: AppleThresholds(z1Ceiling: nil, z2Ceiling: nil, z3Ceiling: nil, z4Ceiling: nil),
            z1S: nil, z2S: nil, z3S: nil, z4S: nil, z5S: nil,
            classifiedPoints: 0,
            note: "未提供最大心率或年龄/性别，无法按 Apple 规则分档；写入端将以 Apple 系统配置为准。"
        )
    }

    // MARK: - 时间格式化

    /// Unix 秒 + 时区偏移 → ISO8601 本地时间串（带 `+HH:mm`）。
    private static func iso(epoch: Int, offsetS: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.timeZone = TimeZone(secondsFromGMT: offsetS)
        return formatter.string(from: date) + offsetSuffix(offsetS)
    }

    private static func offsetSuffix(_ offsetS: Int) -> String {
        let sign = offsetS >= 0 ? "+" : "-"
        let abs = abs(offsetS)
        let hours = abs / 3600
        let minutes = (abs % 3600) / 60
        return String(format: "\(sign)%02d:%02d", hours, minutes)
    }
}
