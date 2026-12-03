import Foundation

// MARK: - Bridge payload (matches schemas/swim-workout.schema.json v1.0)

/// Top-level file produced by the Python exporter: one or more workouts + notes.
struct BridgePayload: Codable {
    let workouts: [SwimWorkout]
    let notes: [String]?
}

struct SwimWorkout: Codable, Identifiable {
    var id: String { workout.startAt }

    let schemaVersion: String
    let exportedAt: String
    let source: Source
    let workout: WorkoutSummary
    var heartRateSeries: [HRPoint]
    let hrZonesXiaomi: HRZones?
    let hrZonesApple: HRZonesApplePreview?
    let trainingMetrics: TrainingMetrics?
    var segments: [Segment]?
    var notes: [String]?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case exportedAt = "exported_at"
        case source, workout
        case heartRateSeries = "heart_rate_series"
        case hrZonesXiaomi = "hr_zones_xiaomi"
        case hrZonesApple = "hr_zones_apple"
        case trainingMetrics = "training_metrics"
        case segments, notes
    }
}

struct Source: Codable {
    let vendor: String
    let device: String?
    let recordRef: String?
    let sportTypeCode: Int?
    let sportLabel: String?
    let timezoneOffsetS: Int?

    enum CodingKeys: String, CodingKey {
        case vendor, device
        case recordRef = "record_ref"
        case sportTypeCode = "sport_type_code"
        case sportLabel = "sport_label"
        case timezoneOffsetS = "timezone_offset_s"
    }
}

struct WorkoutSummary: Codable {
    let startAt: String
    let endAt: String
    let durationS: Double?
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

    enum CodingKeys: String, CodingKey {
        case startAt = "start_at"
        case endAt = "end_at"
        case durationS = "duration_s"
        case distanceM = "distance_m"
        case activeEnergyKcal = "active_energy_kcal"
        case totalEnergyKcal = "total_energy_kcal"
        case avgHeartRateBpm = "avg_heart_rate_bpm"
        case maxHeartRateBpm = "max_heart_rate_bpm"
        case minHeartRateBpm = "min_heart_rate_bpm"
        case avgPaceSPer100m = "avg_pace_s_per_100m"
        case fastestPaceSPer100m = "fastest_pace_s_per_100m"
        case slowestPaceSPer100m = "slowest_pace_s_per_100m"
        case laps
        case strokeCount = "stroke_count"
        case avgStrokeFrequency = "avg_stroke_frequency"
        case maxStrokeFrequency = "max_stroke_frequency"
        case avgSwolf = "avg_swolf"
        case bestSwolf = "best_swolf"
        case mainStroke = "main_stroke"
        case poolLengthM = "pool_length_m"
    }
}

struct HRPoint: Codable {
    let epochS: Int
    let bpm: Int?

    enum CodingKeys: String, CodingKey {
        case epochS = "epoch_s"
        case bpm
    }
}

struct Stroke: Codable {
    let code: Int?
    let label: String?
}

extension Stroke {
    /// 泳姿对应的 SF Symbol；未知泳姿回退通用游泳图标。
    var symbolName: String {
        switch code {
        case 1: return "figure.pool.swim"      // 蛙泳
        case 2: return "figure.pool.swim"      // 自由泳
        case 3: return "figure.pool.swim"      // 仰泳
        case 4: return "figure.pool.swim"      // 蝶泳
        default: return "figure.pool.swim"
        }
    }
}

struct HRZones: Codable {
    let warmUpS: Double?
    let fatBurningS: Double?
    let aerobicS: Double?
    let anaerobicS: Double?
    let extremeS: Double?

    enum CodingKeys: String, CodingKey {
        case warmUpS = "warm_up_s"
        case fatBurningS = "fat_burning_s"
        case aerobicS = "aerobic_s"
        case anaerobicS = "anaerobic_s"
        case extremeS = "extreme_s"
    }
}

/// 取数端按 Apple 规则算出的离线预览；写入端以 Apple 系统区间配置为准重算。
struct HRZonesApplePreview: Codable {
    let available: Bool
    let source: String?
    let hrmaxBpm: Int?
    let thresholdsBpm: AppleThresholds?
    let z1S: Int?
    let z2S: Int?
    let z3S: Int?
    let z4S: Int?
    let z5S: Int?
    let classifiedPoints: Int?
    let note: String?

    enum CodingKeys: String, CodingKey {
        case available, source
        case hrmaxBpm = "hrmax_bpm"
        case thresholdsBpm = "thresholds_bpm"
        case z1S = "z1_s"
        case z2S = "z2_s"
        case z3S = "z3_s"
        case z4S = "z4_s"
        case z5S = "z5_s"
        case classifiedPoints = "classified_points"
        case note
    }
}

struct AppleThresholds: Codable {
    let z1Ceiling: Int?
    let z2Ceiling: Int?
    let z3Ceiling: Int?
    let z4Ceiling: Int?

    enum CodingKeys: String, CodingKey {
        case z1Ceiling = "z1_ceiling"
        case z2Ceiling = "z2_ceiling"
        case z3Ceiling = "z3_ceiling"
        case z4Ceiling = "z4_ceiling"
    }
}

struct TrainingMetrics: Codable {
    let aerobicEffect: Double?
    let anaerobicEffect: Double?
    let trainingLoadTl: Double?
    let recoveryTimeH: Double?
    let vitality: Double?
    let trainingExperienceCode: Int?

    enum CodingKeys: String, CodingKey {
        case aerobicEffect = "aerobic_effect"
        case anaerobicEffect = "anaerobic_effect"
        case trainingLoadTl = "training_load_tl"
        case recoveryTimeH = "recovery_time_h"
        case vitality
        case trainingExperienceCode = "training_experience_code"
    }
}

struct Segment: Codable {
    let index: Int
    let startEpochS: Int?
    let endEpochS: Int?
    let distanceM: Double?
    let durationS: Double?
    let paceSPer100m: Double?
    let strokeCount: Int?
    let swolf: Double?
    let stroke: Stroke?

    enum CodingKeys: String, CodingKey {
        case index
        case startEpochS = "start_epoch_s"
        case endEpochS = "end_epoch_s"
        case distanceM = "distance_m"
        case durationS = "duration_s"
        case paceSPer100m = "pace_s_per_100m"
        case strokeCount = "stroke_count"
        case swolf
        case stroke
    }
}

// MARK: - Date parsing

enum BridgeDate {
    static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parse(_ string: String) -> Date? {
        if let d = formatter.date(from: string) { return d }
        // Fallback without fractional seconds.
        let plain = ISO8601DateFormatter()
        return plain.date(from: string)
    }
}
