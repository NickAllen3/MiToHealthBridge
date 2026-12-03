import Foundation
import SwiftData
import Observation

/// Orchestrates file import -> decode -> review -> HealthKit write -> local persist.
@Observable
final class ImportManager {
    var payload: BridgePayload?
    var drafts: [SwimWorkout] = []
    var selectedPolicy: DedupPolicy = .skip
    var importState: [String: ImportState] = [:]
    var appleZones: [String: AppleZones.Result] = [:]
    var errorMessage: String?
    var importedCount: Int = 0

    /// 按记录 ID 手动覆盖的泳池长度（米）；缺省表示沿用云端/估算值。
    var overridePoolLength: [String: Double] = [:]
    /// 按记录 ID 手动覆盖的主泳姿 code；缺省表示沿用云端摘要。
    var overrideStrokeCode: [String: Int] = [:]

    private let service = HealthKitService.shared
    private var encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    enum ImportState: Equatable {
        case pending
        case importing
        case done(String)
        case failed(String)
    }

    // MARK: - Parse

    func load(data: Data) {
        do {
            let payload = try JSONDecoder().decode(BridgePayload.self, from: data)
            self.payload = payload
            self.drafts = payload.workouts
            self.importState = Dictionary(uniqueKeysWithValues: payload.workouts.map { ($0.id, .pending) })
            self.errorMessage = nil
        } catch {
            self.errorMessage = BridgeError.decode(error.localizedDescription).errorDescription
            self.drafts = []
        }
    }

    func load(filename: String, data: Data) {
        load(data: data)
    }

    /// 装入直连云端拉取并映射好的记录（跳过文件中转）。
    func load(workouts: [SwimWorkout]) {
        self.payload = nil
        self.drafts = workouts
        self.importState = Dictionary(uniqueKeysWithValues: workouts.map { ($0.id, .pending) })
        self.errorMessage = nil
    }

    // MARK: - Import

    func importAll(context: ModelContext) async {
        for workout in drafts {
            await importOne(workout, context: context)
        }
    }

    /// 仅导入勾选的子集；空子集直接返回。
    func importWorkouts(_ workouts: [SwimWorkout], context: ModelContext) async {
        for workout in workouts {
            await importOne(workout, context: context)
        }
    }

    func importOne(_ workout: SwimWorkout, context: ModelContext) async {
        importState[workout.id] = .importing
        do {
            try await service.requestAuthorization()
            // 手动调整过泳姿/泳池长度时，意图是更新这条记录；强制覆盖旧记录，
            // 否则全局「跳过已有记录」策略会保留旧记录，覆盖值无法落到健康库。
            let hasOverride = overridePoolLength[workout.id] != nil || overrideStrokeCode[workout.id] != nil
            let policy: DedupPolicy = hasOverride ? .overwrite : selectedPolicy
            let result = try await service.importWorkout(
                workout,
                policy: policy,
                poolLengthOverride: overridePoolLength[workout.id],
                strokeCodeOverride: overrideStrokeCode[workout.id])
            persist(workout, result: result, context: context)
            if let zones = result.appleZones {
                appleZones[workout.id] = zones
            }
            importState[workout.id] = .done(result.outcome.rawValue)
            if result.outcome == .written || result.outcome == .overwritten {
                importedCount += 1
            }
        } catch {
            importState[workout.id] = .failed(error.localizedDescription)
        }
    }

    // MARK: - 手动覆盖

    func setPoolLength(_ meters: Double?, for id: String) {
        if let meters { overridePoolLength[id] = meters } else { overridePoolLength.removeValue(forKey: id) }
    }

    func setStrokeCode(_ code: Int?, for id: String) {
        if let code { overrideStrokeCode[id] = code } else { overrideStrokeCode.removeValue(forKey: id) }
    }

    private func persist(_ workout: SwimWorkout, result: HealthKitService.ImportResult, context: ModelContext) {
        guard let start = BridgeDate.parse(workout.workout.startAt) else { return }
        let startEpoch = Int(start.timeIntervalSince1970)

        let rawJSON = (try? String(data: encoder.encode(workout), encoding: .utf8)) ?? "{}"

        // Type-safe local backup; JSONSerialization cannot serialize Swift structs/Optionals.
        let backup = MetricsBackup(
            hrZones: workout.hrZonesXiaomi,
            training: workout.trainingMetrics,
            avgStrokeFrequency: workout.workout.avgStrokeFrequency,
            maxStrokeFrequency: workout.workout.maxStrokeFrequency,
            avgSwolf: workout.workout.avgSwolf,
            bestSwolf: workout.workout.bestSwolf
        )
        let metricsData = try? encoder.encode(backup)
        let metricsJSON = String(data: metricsData ?? Data(), encoding: .utf8) ?? "{}"

        // Apple-rule zone breakdown from the service result.
        let zones = result.appleZones
        let thresholdsJSON = (try? String(data: encoder.encode(zones?.thresholdsBpm ?? []), encoding: .utf8)) ?? "[]"

        // Replace an existing local record for the same epoch.
        let descriptor = FetchDescriptor<ImportedRecord>(predicate: #Predicate { $0.startEpoch == startEpoch })
        if let existing = try? context.fetch(descriptor).first {
            existing.outcomeRaw = result.outcome.rawValue
            existing.healthKitUUID = result.workoutUUID?.uuidString
            existing.rawJSON = rawJSON
            existing.metricsJSON = metricsJSON
            existing.importedAt = Date()
            existing.appleZone1S = zones?.zone1S ?? 0
            existing.appleZone2S = zones?.zone2S ?? 0
            existing.appleZone3S = zones?.zone3S ?? 0
            existing.appleZone4S = zones?.zone4S ?? 0
            existing.appleZone5S = zones?.zone5S ?? 0
            existing.appleThresholdsBpm = thresholdsJSON
            existing.appleZoneSource = zones?.source ?? "none"
        } else {
            let record = ImportedRecord(
                startEpoch: startEpoch,
                startAt: workout.workout.startAt,
                endAt: workout.workout.endAt,
                distanceM: workout.workout.distanceM,
                activeEnergyKcal: workout.workout.activeEnergyKcal,
                heartRatePoints: result.heartRatePointsWritten,
                outcomeRaw: result.outcome.rawValue,
                healthKitUUID: result.workoutUUID?.uuidString,
                rawJSON: rawJSON,
                metricsJSON: metricsJSON,
                note: workout.notes?.joined(separator: "; "),
                appleZone1S: zones?.zone1S ?? 0,
                appleZone2S: zones?.zone2S ?? 0,
                appleZone3S: zones?.zone3S ?? 0,
                appleZone4S: zones?.zone4S ?? 0,
                appleZone5S: zones?.zone5S ?? 0,
                appleThresholdsBpm: thresholdsJSON,
                appleZoneSource: zones?.source ?? "none"
            )
            context.insert(record)
        }
    }
}

/// Type-safe local-only backup of non-HealthKit reference figures.
private struct MetricsBackup: Codable {
    let hrZones: HRZones?
    let training: TrainingMetrics?
    let avgStrokeFrequency: Double?
    let maxStrokeFrequency: Double?
    let avgSwolf: Double?
    let bestSwolf: Double?

    enum CodingKeys: String, CodingKey {
        case hrZones = "hr_zones"
        case training
        case avgStrokeFrequency = "avg_stroke_frequency"
        case maxStrokeFrequency = "max_stroke_frequency"
        case avgSwolf = "avg_swolf"
        case bestSwolf = "best_swolf"
    }
}
