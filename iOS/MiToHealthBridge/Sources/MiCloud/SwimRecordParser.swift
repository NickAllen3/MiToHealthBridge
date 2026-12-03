import Foundation

/// 解析后的一趟（type=0 数据段）。
struct ParsedSwimLap {
    let index: Int
    let startS: Int
    let endS: Int
    let durationS: Int
    let distanceM: Int?
    let strokeCount: Int?
    let postureCode: Int?
    let postureLabel: String?
}

/// 解析后的游泳 RECORD：逐趟分段 + 1 Hz 秒级心率。
struct ParsedSwimRecord {
    let startEpochS: Int
    let tz15: Int
    let laps: [ParsedSwimLap]
    let heartRate: [HRPoint]
}

/// 小米手环游泳 RECORD（sportType=9, version=3）二进制解析器。
///
/// 口径与已样本验证的 Python `parse_swim_record.py` 逐字段对齐：
/// - 11B 文件头：start u32 LE / tz15 u8 / ver u8 / sport u8 / mode u8 / dataValid 3B；
/// - body：recordCount u32 / startTime u32，随后 recordCount 条记录；
/// - 21 字段按磁盘顺序读取；`dependsOnData` 控制暂停段跳过依赖字段；
///   `countType` 给出心率数组长度；有效位只标记可信度，不跳过字节；
/// - 时间链式推算：start = 上一条 end，首条 = body startTime；暂停段 start 单独链；
/// - 心率数组 1 Hz，第 k 点时间 = start + k 秒；0 值为预热/无效，直接丢弃。
enum SwimRecordParser {
    struct ParseError: Error {
        let message: String
    }

    private struct FieldSpec {
        let type: Int
        let byteCount: Int
        let supportVersion: Int
        let dependsOnData: Bool
        let countType: Int?
    }

    /// (type, byteCount, supportVersion, dependsOnData, countsType)，顺序即磁盘顺序。
    private static let specs: [FieldSpec] = [
        .init(type: -1, byteCount: 1, supportVersion: 1, dependsOnData: false, countType: nil), // 段类型 0=数据 1=暂停
        .init(type: 1,  byteCount: 4, supportVersion: 1, dependsOnData: false, countType: nil), // 结束时间 epoch 秒
        .init(type: 11, byteCount: 1, supportVersion: 1, dependsOnData: false, countType: nil), // 主泳姿
        .init(type: 12, byteCount: 2, supportVersion: 1, dependsOnData: false, countType: nil), // 配速（缩放未闭合）
        .init(type: 13, byteCount: 2, supportVersion: 1, dependsOnData: false, countType: nil), // SWOLF（缩放未闭合）
        .init(type: 9,  byteCount: 2, supportVersion: 1, dependsOnData: true,  countType: nil), // 本段距离（米）
        .init(type: 2,  byteCount: 2, supportVersion: 1, dependsOnData: true,  countType: nil), // 本段卡路里
        .init(type: 16, byteCount: 2, supportVersion: 1, dependsOnData: true,  countType: nil), // 本段划数
        .init(type: 10, byteCount: 2, supportVersion: 1, dependsOnData: true,  countType: nil), // 记录级心率（恒为 1，忽略）
        .init(type: 17, byteCount: 1, supportVersion: 1, dependsOnData: true,  countType: nil), // 蝶泳划频
        .init(type: 18, byteCount: 1, supportVersion: 1, dependsOnData: true,  countType: nil), // 仰泳划频
        .init(type: 19, byteCount: 1, supportVersion: 1, dependsOnData: true,  countType: nil), // 自由泳划频
        .init(type: 20, byteCount: 1, supportVersion: 1, dependsOnData: true,  countType: nil), // 蛙泳划频
        .init(type: 21, byteCount: 1, supportVersion: 1, dependsOnData: true,  countType: nil), // 未知泳姿划频
        .init(type: 22, byteCount: 1, supportVersion: 1, dependsOnData: true,  countType: nil), // 划频
        .init(type: 3,  byteCount: 2, supportVersion: 2, dependsOnData: true,  countType: nil), // 总卡路里（偏小，忽略）
        .init(type: 81, byteCount: 1, supportVersion: 3, dependsOnData: true,  countType: nil), // 蛙泳滑行时长（无效）
        .init(type: 82, byteCount: 1, supportVersion: 3, dependsOnData: true,  countType: nil), // 蛙泳呼吸角度（无效）
        .init(type: 83, byteCount: 1, supportVersion: 3, dependsOnData: true,  countType: nil), // 自由泳呼吸角度（无效）
        .init(type: 84, byteCount: 2, supportVersion: 3, dependsOnData: true,  countType: nil), // 蛙泳俯仰角（无效）
        .init(type: 85, byteCount: 4, supportVersion: 3, dependsOnData: true,  countType: nil), // 心率点数 N
        .init(type: 86, byteCount: 1, supportVersion: 3, dependsOnData: true,  countType: 85),  // 秒级心率数组
    ]

    static func parse(_ data: Data) throws -> ParsedSwimRecord {
        guard data.count >= 11 else {
            throw ParseError(message: "文件头不足 11 字节。")
        }
        let startTs = readU32(data, 0)
        let tz15 = Int(data[4])
        let version = Int(data[5])

        let body = data.subdata(in: 11..<data.count)
        guard body.count >= 8 else {
            throw ParseError(message: "记录体不足 8 字节。")
        }
        let recordCount = readU32(body, 0)
        let bodyStart = readU32(body, 4)

        var pos = 8
        var cur = bodyStart
        var pauseCur = bodyStart
        var laps: [ParsedSwimLap] = []
        var heartRate: [HRPoint] = []

        for idx in 0..<recordCount {
            var rec: [Int: Int] = [:]
            var hrArray: [UInt8] = []

            for spec in specs {
                if spec.supportVersion > version { continue }
                // 暂停段（kind != 0）不读依赖字段。
                if spec.dependsOnData && rec[-1] != 0 { continue }

                if let countType = spec.countType {
                    let n = rec[countType] ?? 0
                    let nBytes = spec.byteCount * n
                    guard pos + nBytes <= body.count else {
                        throw ParseError(message: "心率数组越界（记录 \(idx)）。")
                    }
                    hrArray = Array(body[pos..<(pos + nBytes)])
                    pos += nBytes
                } else {
                    guard pos + spec.byteCount <= body.count else {
                        throw ParseError(message: "字段越界（记录 \(idx) type \(spec.type)）。")
                    }
                    let value: Int
                    switch spec.byteCount {
                    case 1: value = Int(body[pos])
                    case 2: value = Int(readU16(body, pos))
                    default: value = Int(readU32(body, pos))
                    }
                    rec[spec.type] = value
                    pos += spec.byteCount
                }
            }

            let kind = rec[-1] ?? 0
            let end = rec[1] ?? cur
            let start: Int
            if kind == 1 {
                start = pauseCur
                pauseCur = end
            } else {
                start = cur
            }
            cur = end

            guard kind == 0 else { continue } // 暂停段只作分段标记，不产 Lap、不带心率。

            let lap = ParsedSwimLap(
                index: idx,
                startS: start,
                endS: end,
                durationS: end - start,
                distanceM: rec[9],
                strokeCount: rec[16],
                postureCode: rec[11],
                postureLabel: Self.postureLabel(rec[11])
            )
            laps.append(lap)

            for (k, h) in hrArray.enumerated() where h > 0 {
                heartRate.append(HRPoint(epochS: start + k, bpm: Int(h)))
            }
        }

        heartRate.sort { $0.epochS < $1.epochS }
        return ParsedSwimRecord(
            startEpochS: Int(startTs),
            tz15: tz15,
            laps: laps,
            heartRate: heartRate
        )
    }

    // MARK: - 泳姿编码（SwimmingPosture）

    private static func postureLabel(_ code: Int?) -> String? {
        guard let code else { return nil }
        switch code {
        case -1: return "unknown"
        case 0: return "mixed"
        case 1: return "breaststroke"
        case 2: return "freestyle"
        case 3: return "backstroke"
        case 4: return "butterfly"
        default: return nil
        }
    }

    // MARK: - 小端读取

    private static func readU16(_ d: Data, _ offset: Int) -> Int {
        Int(UInt16(d[offset]) | (UInt16(d[offset + 1]) << 8))
    }

    private static func readU32(_ d: Data, _ offset: Int) -> Int {
        Int(UInt32(d[offset])
            | (UInt32(d[offset + 1]) << 8)
            | (UInt32(d[offset + 2]) << 16)
            | (UInt32(d[offset + 3]) << 24))
    }
}
