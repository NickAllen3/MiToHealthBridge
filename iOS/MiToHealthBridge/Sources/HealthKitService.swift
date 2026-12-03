// xcode: set sdk=iOS

import Foundation
import HealthKit

/// Dedup strategy when a same-source workout already exists in HealthKit.
enum DedupPolicy: String, Codable, CaseIterable {
    case skip      // keep the existing record, do not write again
    case overwrite // delete the old same-source record, then write the new one
    case keepBoth  // write a duplicate (debug only)
}

enum BridgeError: LocalizedError {
    case healthUnavailable
    case missingDates
    case decode(String)
    case healthStore(String)

    var errorDescription: String? {
        switch self {
        case .healthUnavailable: return "此设备不支持健康数据。"
        case .missingDates: return "记录缺少开始/结束时间。"
        case .decode(let m): return "数据解析失败：\(m)"
        case .healthStore(let m): return "健康库操作失败：\(m)"
        }
    }
}

/// Writes a bridged SwimWorkout back into HealthKit as a swimming workout.
///
/// The source App is recorded by the system as this App; it cannot be disguised
/// as Apple Watch. Only HealthKit-supported types are written; the rest stay in
/// the local SwiftData store.
final class HealthKitService: Sendable {
    static let shared = HealthKitService()

    let store = HKHealthStore()

    private let vendorTag = "xiaomi_mi_fitness"
    private let sourceVendorKey = "x-source-vendor"
    private let sourceDeviceKey = "x-source-device"
    private let sourceStartEpochKey = "x-source-start-epoch"
    private let schemaVersionKey = "x-schema-version"

    private init() {}

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    // MARK: - Authorization

    private var readTypes: Set<HKObjectType> {
        [
            HKObjectType.workoutType(),
            HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!,
            HKObjectType.quantityType(forIdentifier: .distanceSwimming)!,
            HKObjectType.quantityType(forIdentifier: .swimmingStrokeCount)!,
            HKObjectType.quantityType(forIdentifier: .heartRate)!,
        ]
    }

    private var writeTypes: Set<HKSampleType> {
        [
            HKObjectType.workoutType(),
            HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!,
            HKObjectType.quantityType(forIdentifier: .distanceSwimming)!,
            HKObjectType.quantityType(forIdentifier: .swimmingStrokeCount)!,
            HKObjectType.quantityType(forIdentifier: .heartRate)!,
        ]
    }

    func requestAuthorization() async throws {
        guard isAvailable else { throw BridgeError.healthUnavailable }
        try await store.requestAuthorization(toShare: writeTypes, read: readTypes)
    }

    // MARK: - Stroke style mapping

    /// Xiaomi posture code -> HKSwimmingStrokeStyle.
    private static func strokeStyle(code: Int?) -> HKSwimmingStrokeStyle {
        switch code {
        case 1: return .breaststroke
        case 2: return .freestyle
        case 3: return .backstroke
        case 4: return .butterfly
        case 5: return .mixed
        default: return .unknown
        }
    }

    // MARK: - Diagnostics

    /// 诊断：按时间列出近期所有 workout 的类型/距离/设备/来源；我方回填记录额外读出池长、主泳姿、逐趟泳姿。
    func diagnoseWorkouts(days: Int = 14) async -> [String] {
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -days, to: end) ?? end
        let pred = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        guard let workouts = try? await store.queryWorkouts(using: pred) else { return ["查询失败"] }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        func styleLabel(_ raw: Int?) -> String {
            guard let raw else { return "—" }
            switch HKSwimmingStrokeStyle(rawValue: raw) {
            case .breaststroke: return "蛙"
            case .freestyle: return "自"
            case .backstroke: return "仰"
            case .butterfly: return "蝶"
            case .mixed: return "混"
            default: return "?"
            }
        }
        func brief(_ w: HKWorkout) -> String {
            let dist = w.totalDistance?.doubleValue(for: .meter()) ?? 0
            let dev = w.device?.name ?? "—"
            let src = w.sourceRevision.source.name
            let typeName = Self.typeName(w.workoutActivityType)
            return "\(fmt.string(from: w.startDate)) | \(typeName)(\(w.workoutActivityType.rawValue)) | \(Int(dist))m | dev=\(dev) | src=\(src)"
        }
        func detail(_ w: HKWorkout) -> String {
            let md = w.metadata
            let lapLen = (md?[HKMetadataKeyLapLength] as? HKQuantity)?.doubleValue(for: .meter())
            let mainRaw = (md?[HKMetadataKeySwimmingStrokeStyle] as? NSNumber)?.intValue
            var lapStyles: [String] = []
            for ev in w.workoutEvents ?? [] {
                let r = (ev.metadata?[HKMetadataKeySwimmingStrokeStyle] as? NSNumber)?.intValue
                lapStyles.append(styleLabel(r))
            }
            return "└ 池长=\(lapLen.map { "\(Int($0))m" } ?? "—") | 主泳姿=\(styleLabel(mainRaw)) | 趟泳姿=[\(lapStyles.joined(separator: ","))]"
        }
        var out: [String] = []
        for w in workouts.sorted(by: { $0.startDate < $1.startDate }) {
            out.append(brief(w))
            if (w.metadata?[sourceVendorKey] as? String) != nil {
                out.append(detail(w))
            }
        }
        return out
    }

    private static func typeName(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .swimming: return "swim"
        case .cycling: return "cycle"
        case .running: return "run"
        case .walking: return "walk"
        case .other: return "other"
        default: return "type"
        }
    }

    // MARK: - Dedup

    /// Find an existing same-source workout overlapping the given window.
    func existingSameSourceWorkout(start: Date, end: Date, startEpoch: Int) async throws -> HKWorkout? {
        var predicates: [NSPredicate] = [
            HKQuery.predicateForWorkouts(with: .swimming),
            HKQuery.predicateForSamples(withStart: start.addingTimeInterval(-60),
                                        end: end.addingTimeInterval(60),
                                        options: .strictStartDate),
        ]
        // Match our own source tag when present.
        let sourceMatch = HKQuery.predicateForObjects(withMetadataKey: sourceVendorKey,
                                                      allowedValues: [vendorTag])
        predicates.append(sourceMatch)

        let compound = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        let samples = try await store.queryWorkouts(using: compound)
        return samples.first { workout in
            (workout.metadata?[sourceStartEpochKey] as? Int) == startEpoch
        }
    }

    // MARK: - Import

    enum WriteOutcome: String {
        case written, skippedDuplicate, overwritten
    }

    struct ImportResult {
        let outcome: WriteOutcome
        let workoutUUID: UUID?
        let heartRatePointsWritten: Int
        let appleZones: AppleZones.Result?
    }

    private static let manualHrMaxKey = "bridge.manualHrMax"

    func importWorkout(_ workout: SwimWorkout,
                       policy: DedupPolicy,
                       poolLengthOverride: Double? = nil,
                       strokeCodeOverride: Int? = nil) async throws -> ImportResult {
        guard let start = BridgeDate.parse(workout.workout.startAt),
              let end = BridgeDate.parse(workout.workout.endAt),
              end > start else {
            throw BridgeError.missingDates
        }
        let startEpoch = Int(start.timeIntervalSince1970)

        // Resolve pool length: manual override first, then JSON value; otherwise back-calculate distance/laps.
        // HealthKit rejects a pool swim without a valid lap length.
        var poolLength: Double? = poolLengthOverride ?? workout.workout.poolLengthM
        if let p = poolLength, !(p >= 10 && p <= 100) { poolLength = nil }
        if poolLength == nil,
           let dist = workout.workout.distanceM, dist > 0,
           let laps = workout.workout.laps, laps > 0 {
            let est = (dist / Double(laps)).rounded()
            if est >= 10 && est <= 100 { poolLength = est }
        }

        // 主泳姿：手动覆盖优先，其次云端摘要；逐趟分段自带泳姿时仍以分段为准。
        let strokeCode = strokeCodeOverride ?? workout.workout.mainStroke?.code

        // Dedup check.
        var overwritten = false
        if let existing = try await existingSameSourceWorkout(start: start, end: end, startEpoch: startEpoch) {
            switch policy {
            case .skip:
                return ImportResult(outcome: .skippedDuplicate, workoutUUID: existing.uuid, heartRatePointsWritten: 0, appleZones: nil)
            case .overwrite:
                try await store.delete(existing)
                overwritten = true
            case .keepBoth:
                break
            }
        }

        // Configuration.
        let config = HKWorkoutConfiguration()
        config.activityType = .swimming
        config.locationType = .indoor
        if let pool = poolLength {
            config.swimmingLocationType = .pool
            config.lapLength = HKQuantity(unit: .meter(), doubleValue: pool)
        } else {
            config.swimmingLocationType = .unknown
        }

        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: nil)
        try await builder.addMetadata(self.metadata(for: workout, startEpoch: startEpoch, poolLength: poolLength, strokeCode: strokeCode))

        try await builder.beginCollection(at: start)

        // Heart-rate type shared by zone configuration and samples.
        let hrType = HKObjectType.quantityType(forIdentifier: .heartRate)!

        // Resolve Apple-rule zone boundaries: prefer the system/user configuration,
        // fall back to a manually entered max heart rate.
        let zone = await resolveZones(hrType: hrType)
        if #available(iOS 27.0, *),
           let zoneConfig = zone.config as? HKWorkoutZoneConfiguration {
            try? await builder.setCustomZoneConfiguration(zoneConfig, for: hrType)
        }

        // Summary samples.
        var samples: [HKQuantitySample] = []

        if let distance = workout.workout.distanceM, distance > 0 {
            samples.append(makeSample(.distanceSwimming, unit: .meter(), value: distance,
                                      start: start, end: end))
        }
        if let kcal = workout.workout.activeEnergyKcal, kcal > 0 {
            samples.append(makeSample(.activeEnergyBurned, unit: .kilocalorie(), value: kcal,
                                      start: start, end: end))
        }
        if let strokes = workout.workout.strokeCount {
            samples.append(makeSample(.swimmingStrokeCount, unit: .count(), value: Double(strokes),
                                      start: start, end: end))
        }

        // Heart-rate series: second level from RECORD when available, minute level as fallback.
        let hrSamples = heartRateSamples(from: workout.heartRateSeries, window: start...end)
        samples.append(contentsOf: hrSamples)

        // Local Apple-rule zone breakdown (kept for review + local persistence).
        let appleZones: AppleZones.Result? = zone.thresholds.count == 4
            ? AppleZones.accumulate(series: workout.heartRateSeries,
                                    thresholds: zone.thresholds,
                                    source: zone.source)
            : nil

        try await builder.addSamples(samples)

        // Laps: HealthKit has no "lap count" field; the Fitness app derives laps/splits from
        // HKWorkoutEventTypeLap events. 优先使用 RECORD 解析出的逐趟分段（真实起止、距离、划数、泳姿）；
        // 无分段时回退为跨整段时长的等时长 Lap。
        if let segments = workout.segments, !segments.isEmpty {
            var events: [HKWorkoutEvent] = []
            for seg in segments {
                guard let sEpoch = seg.startEpochS, let eEpoch = seg.endEpochS, eEpoch > sEpoch else { continue }
                let lapStart = Date(timeIntervalSince1970: Double(sEpoch))
                let lapEnd = Date(timeIntervalSince1970: Double(eEpoch))
                var meta: [String: Any]?
                let code = strokeCodeOverride ?? seg.stroke?.code ?? strokeCode
                if let code {
                    meta = [HKMetadataKeySwimmingStrokeStyle: NSNumber(value: Self.strokeStyle(code: code).rawValue)]
                }
                events.append(HKWorkoutEvent(type: .lap,
                                             dateInterval: DateInterval(start: lapStart, end: lapEnd),
                                             metadata: meta))
            }
            if !events.isEmpty {
                try await builder.addWorkoutEvents(events)
            }
        } else if let laps = workout.workout.laps, laps > 0, end > start {
            let total = end.timeIntervalSince(start)
            let lapDuration = total / Double(laps)
            var events: [HKWorkoutEvent] = []
            for i in 0..<laps {
                let lapStart = start.addingTimeInterval(Double(i) * lapDuration)
                let lapEnd = (i == laps - 1) ? end : lapStart.addingTimeInterval(lapDuration)
                events.append(HKWorkoutEvent(type: .lap,
                                             dateInterval: DateInterval(start: lapStart, end: lapEnd),
                                             metadata: nil))
            }
            try await builder.addWorkoutEvents(events)
        }

        try await builder.endCollection(at: end)

        guard let saved = try await builder.finishWorkout() else {
            throw BridgeError.healthStore("finishWorkout 未返回记录")
        }

        // Backstop: associate samples with the saved workout.
        do {
            try await store.add(samples, to: saved)
        } catch {
            print("associate samples warning: \(error.localizedDescription)")
        }

        let outcome: WriteOutcome = overwritten ? .overwritten : .written
        return ImportResult(outcome: outcome, workoutUUID: saved.uuid,
                            heartRatePointsWritten: hrSamples.count,
                            appleZones: appleZones)
    }

    // MARK: - Zone resolution

    private struct ZoneResolution {
        let config: Any?
        let thresholds: [Double]
        let source: String
    }

    private func resolveZones(hrType: HKQuantityType) async -> ZoneResolution {
        if #available(iOS 27.0, *) {
            if let preferred = try? await store.preferredWorkoutZoneConfiguration(for: hrType) {
                let thresholds = AppleZones.thresholds(from: preferred)
                if thresholds.count == 4 {
                    return ZoneResolution(config: preferred, thresholds: thresholds,
                                          source: String(describing: preferred.source))
                }
            }
        }

        // Fallback: manually entered max heart rate (UserDefaults).
        let hrMax = UserDefaults.standard.double(forKey: Self.manualHrMaxKey)
        if hrMax > 0 {
            let thresholds = AppleZones.thresholds(hrMax: hrMax)
            var config: Any?
            if #available(iOS 27.0, *) {
                let unit = HKUnit(from: "count/min")
                let quantities = thresholds.map { HKQuantity(unit: unit, doubleValue: $0) }
                config = try? HKWorkoutZoneConfiguration(quantityType: hrType, zoneBoundaries: quantities)
            }
            return ZoneResolution(config: config, thresholds: thresholds, source: "app-fallback")
        }

        return ZoneResolution(config: nil, thresholds: [], source: "none")
    }

    // MARK: - Sample builders

    private func makeSample(_ identifier: HKQuantityTypeIdentifier, unit: HKUnit,
                            value: Double, start: Date, end: Date) -> HKQuantitySample {
        let type = HKObjectType.quantityType(forIdentifier: identifier)!
        return HKQuantitySample(type: type,
                                quantity: HKQuantity(unit: unit, doubleValue: value),
                                start: start, end: end,
                                metadata: nil)
    }

    private func heartRateSamples(from series: [HRPoint], window: ClosedRange<Date>) -> [HKQuantitySample] {
        let hrType = HKObjectType.quantityType(forIdentifier: .heartRate)!
        let unit = HKUnit(from: "count/min")
        // 有效点按时间排序；0 值为传感器预热/无效，已剔除。
        let points = series
            .filter { ($0.bpm ?? 0) > 0 }
            .sorted { $0.epochS < $1.epochS }
        guard !points.isEmpty else { return [] }

        let windowStart = window.lowerBound.timeIntervalSince1970
        let windowEnd = window.upperBound.timeIntervalSince1970
        // 采样间隔：秒级序列 1 秒；分钟级回退序列按中位间隔。
        var gaps: [Double] = []
        for i in 1..<points.count where points[i].epochS > points[i - 1].epochS {
            gaps.append(Double(points[i].epochS - points[i - 1].epochS))
        }
        gaps.sort()
        let step: Double = gaps.isEmpty ? 60 : max(1, min(gaps[gaps.count / 2], 60))

        var out: [HKQuantitySample] = []
        for (i, point) in points.enumerated() {
            let bpm = Double(point.bpm ?? 0)
            let startS = Double(point.epochS)
            guard startS >= windowStart, startS <= windowEnd else { continue }

            // 本样本覆盖到下一个有效点的起点；空档期由同一样本延伸填充。
            var endS: Double
            if i + 1 < points.count {
                let nextStart = Double(points[i + 1].epochS)
                endS = nextStart > startS ? nextStart : startS + step
            } else {
                endS = startS + step
            }
            endS = min(endS, windowEnd)
            guard endS > startS else { continue }

            let start = Date(timeIntervalSince1970: startS)
            let end = Date(timeIntervalSince1970: endS)
            out.append(HKQuantitySample(type: hrType,
                                        quantity: HKQuantity(unit: unit, doubleValue: bpm),
                                        start: start, end: end))
        }
        return out
    }

    // MARK: - Metadata

    private func metadata(for workout: SwimWorkout, startEpoch: Int, poolLength: Double?, strokeCode: Int?) -> [String: Any] {
        var md: [String: Any] = [
            sourceVendorKey: vendorTag,
            sourceStartEpochKey: startEpoch,
            schemaVersionKey: workout.schemaVersion,
            HKMetadataKeyIndoorWorkout: true,
        ]
        if let device = workout.source.device {
            md[sourceDeviceKey] = device
        }
        if let pool = poolLength {
            md[HKMetadataKeyLapLength] = HKQuantity(unit: .meter(), doubleValue: pool)
            md[HKMetadataKeySwimmingLocationType] = NSNumber(value: HKWorkoutSwimmingLocationType.pool.rawValue)
        }
        if let strokeCode {
            md[HKMetadataKeySwimmingStrokeStyle] = NSNumber(value: Self.strokeStyle(code: strokeCode).rawValue)
        }
        // Local-only reference figures kept as metadata; the Fitness App does not render these.
        if let total = workout.workout.totalEnergyKcal {
            md["x-total-energy-kcal"] = total
        }
        if let laps = workout.workout.laps {
            md["x-laps"] = laps
        }
        return md
    }
}

// MARK: - Async wrappers

extension HKHealthStore {
    func requestAuthorization(toShare share: Set<HKSampleType>, read readTypes: Set<HKObjectType>) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.requestAuthorization(toShare: share, read: readTypes) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
            }
        }
    }

    func queryWorkouts(using predicate: NSPredicate) async throws -> [HKWorkout] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[HKWorkout], Error>) in
            let query = HKSampleQuery(sampleType: .workoutType(), predicate: predicate,
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
                if let error { cont.resume(throwing: error); return }
                cont.resume(returning: samples as? [HKWorkout] ?? [])
            }
            self.execute(query)
        }
    }

    func delete(_ object: HKObject) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.delete(object) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
            }
        }
    }

    func add(_ samples: [HKSample], to workout: HKWorkout) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.add(samples, to: workout) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
            }
        }
    }
}

extension HKWorkoutBuilder {
    func finishWorkout() async throws -> HKWorkout? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HKWorkout?, Error>) in
            self.finishWorkout { workout, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: workout) }
            }
        }
    }
}
