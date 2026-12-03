import Foundation
import SwiftData

/// Locally persisted record of an imported bridged workout.
///
/// HealthKit has no type for cadence, SWOLF summary, HR-zone durations and
/// training-effect figures; those are kept here (and backed up as Workout
/// metadata on the HealthKit side) so they survive even though the Fitness
/// App does not render them.
@Model
final class ImportedRecord {
    @Attribute(.unique) var startEpoch: Int
    var startAt: String
    var endAt: String
    var distanceM: Double?
    var activeEnergyKcal: Double?
    var heartRatePoints: Int
    var outcomeRaw: String
    var healthKitUUID: String?
    var rawJSON: String
    var metricsJSON: String
    var importedAt: Date
    var note: String?

    // Apple-rule heart-rate zone breakdown (recomputed from the HR series).
    var appleZone1S: Double
    var appleZone2S: Double
    var appleZone3S: Double
    var appleZone4S: Double
    var appleZone5S: Double
    var appleThresholdsBpm: String
    var appleZoneSource: String

    init(startEpoch: Int,
         startAt: String,
         endAt: String,
         distanceM: Double?,
         activeEnergyKcal: Double?,
         heartRatePoints: Int,
         outcomeRaw: String,
         healthKitUUID: String?,
         rawJSON: String,
         metricsJSON: String,
         note: String? = nil,
         appleZone1S: Double = 0,
         appleZone2S: Double = 0,
         appleZone3S: Double = 0,
         appleZone4S: Double = 0,
         appleZone5S: Double = 0,
         appleThresholdsBpm: String = "[]",
         appleZoneSource: String = "none") {
        self.startEpoch = startEpoch
        self.startAt = startAt
        self.endAt = endAt
        self.distanceM = distanceM
        self.activeEnergyKcal = activeEnergyKcal
        self.heartRatePoints = heartRatePoints
        self.outcomeRaw = outcomeRaw
        self.healthKitUUID = healthKitUUID
        self.rawJSON = rawJSON
        self.metricsJSON = metricsJSON
        self.importedAt = Date()
        self.note = note
        self.appleZone1S = appleZone1S
        self.appleZone2S = appleZone2S
        self.appleZone3S = appleZone3S
        self.appleZone4S = appleZone4S
        self.appleZone5S = appleZone5S
        self.appleThresholdsBpm = appleThresholdsBpm
        self.appleZoneSource = appleZoneSource
    }
}
