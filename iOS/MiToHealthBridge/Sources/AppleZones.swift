import Foundation
import HealthKit

/// Apple Watch 五档心率区间（按最大心率百分比）归档。
///
/// 区间边界（Apple 默认）：
/// Z1 <60% · Z2 60–70% · Z3 70–80% · Z4 80–90% · Z5 ≥90% HRmax。
/// 第一档无下界、最后一档无上界；内部分界为 60/70/80/90% 四个阈值。
enum AppleZones {
    /// 内部分界占最大心率的比例（对应 Z1/Z2、Z2/Z3、Z3/Z4、Z4/Z5）。
    static let ratioThresholds = [0.60, 0.70, 0.80, 0.90]

    /// 归档结果：zone 1...5 -> 时长（秒），以及实际使用的边界与来源。
    struct Result: Codable, Equatable {
        var zone1S: Double = 0
        var zone2S: Double = 0
        var zone3S: Double = 0
        var zone4S: Double = 0
        var zone5S: Double = 0
        /// 四个内部分界阈值（bpm），与 ratioThresholds 对应。
        var thresholdsBpm: [Double]
        /// 边界来源：system / user / app-fallback / none。
        var source: String

        var totalClassifiedS: Double {
            zone1S + zone2S + zone3S + zone4S + zone5S
        }

        var sourceLabel: String {
            switch source {
            case "system": return "系统自动（按健康数据估算）"
            case "user": return "用户手动设置"
            case "app": return "本 App 自定义"
            case "app-fallback": return "手动最大心率"
            default: return "未配置"
            }
        }

        mutating func add(zone: Int, seconds: Double) {
            switch zone {
            case 1: zone1S += seconds
            case 2: zone2S += seconds
            case 3: zone3S += seconds
            case 4: zone4S += seconds
            case 5: zone5S += seconds
            default: break
            }
        }

        func seconds(for zone: Int) -> Double {
            switch zone {
            case 1: zone1S
            case 2: zone2S
            case 3: zone3S
            case 4: zone4S
            case 5: zone5S
            default: 0
            }
        }
    }

    /// 由最大心率计算四个内部分界阈值（bpm）。
    static func thresholds(hrMax: Double) -> [Double] {
        ratioThresholds.map { (hrMax * $0).rounded() }
    }

    /// 按阈值把单次心率归档到 1...5。
    static func classify(bpm: Double, thresholds: [Double]) -> Int {
        guard thresholds.count == 4 else { return 0 }
        if bpm < thresholds[0] { return 1 }
        if bpm < thresholds[1] { return 2 }
        if bpm < thresholds[2] { return 3 }
        if bpm < thresholds[3] { return 4 }
        return 5
    }

    /// 遍历心率序列，按相邻点实际时间间隔归档各档秒数。
    ///
    /// 秒级序列（RECORD 1 Hz）每点覆盖约 1 秒，分钟级序列约 60 秒；间隔由序列自身推断，
    /// 不再固定按 60 秒计。暂停等造成的大间隔只计到 `maxGapSeconds`，避免把无心率的时间
    /// 算进区间；末点沿用序列中位间隔。
    /// - Parameters:
    ///   - series: 逐点心率（任意采样率）。
    ///   - thresholds: 四个内部分界 bpm。
    static func accumulate(series: [HRPoint], thresholds: [Double],
                           maxGapSeconds: Double = 60,
                           source: String) -> Result {
        var result = Result(thresholdsBpm: thresholds, source: source)
        let sorted = series.sorted { $0.epochS < $1.epochS }
        guard sorted.count >= 1 else { return result }

        // 中位间隔：作为末点时长，也用于识别异常大间隔。
        var gaps: [Int] = []
        for i in 1..<sorted.count where sorted[i].epochS > sorted[i - 1].epochS {
            gaps.append(sorted[i].epochS - sorted[i - 1].epochS)
        }
        let medianGap: Double
        if gaps.isEmpty {
            medianGap = 1
        } else {
            gaps.sort()
            medianGap = Double(gaps[gaps.count / 2])
        }

        for (i, point) in sorted.enumerated() {
            guard let bpm = point.bpm, bpm > 0 else { continue }
            let zone = classify(bpm: Double(bpm), thresholds: thresholds)
            guard zone > 0 else { continue }
            var seconds: Double
            if i + 1 < sorted.count {
                let next = sorted[i + 1].epochS
                seconds = next > point.epochS ? Double(next - point.epochS) : medianGap
            } else {
                seconds = medianGap
            }
            seconds = min(seconds, maxGapSeconds)
            result.add(zone: zone, seconds: seconds)
        }
        return result
    }
}

// MARK: - iOS 27 system zone configuration extraction

@available(iOS 27.0, *)
extension AppleZones {
    /// 从 HealthKit 返回的系统/用户区间配置中提取四个内部分界（bpm）。
    static func thresholds(from configuration: HKWorkoutZoneConfiguration) -> [Double] {
        let unit = HKUnit(from: "count/min")
        var boundaries: [Double] = []
        // zones 按边界升序；除最后一档外，其上界即内部分界。
        for zone in configuration.zones.dropLast() {
            if let upper = zone.maximum {
                boundaries.append(upper.doubleValue(for: unit).rounded())
            }
        }
        return boundaries
    }
}
