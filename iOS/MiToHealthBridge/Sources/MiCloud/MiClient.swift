import Foundation

/// 一条运动记录行：外层时间/设备标识 + 二次解码后的 value 字典。
struct MiWorkoutRow {
    let outerTime: Int
    let sid: String?
    let value: [String: Any]
}

/// 一个心率采样点。
struct MiHRPoint {
    let epochS: Int
    let bpm: Int?
}

/// 拉取小米云端运动记录与心率序列（对齐 Python `domains/workouts.py`、`heart_rate.py`、`raw_window.py`）。
final class MiClient: Sendable {
    private let transport: MiTransport

    private static let workoutEndpoint = "data/get_sport_records_by_time"
    private static let fitnessEndpoint = "data/get_fitness_data_by_time"
    private static let startMarginS = 86_400
    private static let maxWorkoutPages = 20

    init(transport: MiTransport) {
        self.transport = transport
    }

    /// 拉取窗口内开始的运动记录（服务端返回最新在前）。
    func workouts(startEpoch: Int, endEpoch: Int) async throws -> [MiWorkoutRow] {
        let rows = try await transport.getPaged(
            Self.workoutEndpoint,
            dataObj: [
                "start_time": startEpoch - 1,
                "end_time": endEpoch,
                "reverse": true,
                "limit": 50,
            ],
            listKey: "sport_records",
            maxPages: Self.maxWorkoutPages
        )

        var out: [MiWorkoutRow] = []
        for entry in rows {
            guard let outerTime = Self.int(entry["time"]) else { continue }
            guard startEpoch <= outerTime, outerTime <= endEpoch else { continue }
            if (entry["deleted"] as? Bool) == true { continue }
            guard let value = Self.decodeValue(entry) else { continue }
            let sid = entry["sid"] as? String
            out.append(MiWorkoutRow(outerTime: outerTime, sid: sid, value: value))
        }
        return out
    }

    /// 拉取窗口内的心率采样点；请求提前一天取，避免首桶被整桶丢弃。
    func heartRate(startEpoch: Int, endEpoch: Int) async throws -> [MiHRPoint] {
        let rows = try await transport.getPaged(
            Self.fitnessEndpoint,
            dataObj: [
                "key": "heart_rate",
                "start_time": startEpoch - Self.startMarginS,
                "end_time": endEpoch,
                "reverse": true,
            ],
            listKey: "data_list"
        )

        var out: [MiHRPoint] = []
        for entry in rows {
            guard let outerTime = Self.int(entry["time"]) else { continue }
            guard startEpoch <= outerTime, outerTime <= endEpoch else { continue }
            guard let value = Self.decodeValue(entry) else { continue }
            let epoch = Self.int(value["time"]) ?? outerTime
            let bpm = Self.int(value["bpm"])
            out.append(MiHRPoint(epochS: epoch, bpm: bpm))
        }
        return out.sorted { $0.epochS < $1.epochS }
    }

    // MARK: - RECORD 二进制

    /// 拉取并解析某行游泳记录的 RECORD（秒级心率 + 逐趟分段）。
    /// 无 record 时返回 `nil`；解析/解密失败由调用方决定是否回退分钟级序列。
    func fetchSwimRecord(row: MiWorkoutRow) async throws -> ParsedSwimRecord? {
        guard let sid = row.sid, !sid.isEmpty else { return nil }
        let value = row.value
        guard let proto = Self.int(value["proto_type"]) ?? Self.int(value["sport_type"]), proto == 9 else { return nil }
        guard let timestamp = Self.int(value["time"]) ?? Self.int(value["start_time"]) else { return nil }
        let tz15 = Self.int(value["timezone"]) ?? 32

        let fds = FdsClient(transport: transport)
        guard let plain = try await fds.fetchRecordPlain(sid: sid, timestamp: timestamp, tz15: tz15, proto: proto) else {
            return nil
        }
        return try SwimRecordParser.parse(plain)
    }

    // MARK: - 解码工具

    /// 行内 `value` 是 JSON 字符串，二次解码为字典。
    private static func decodeValue(_ entry: [String: Any]) -> [String: Any]? {
        guard let raw = entry["value"] as? String,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let dict = object as? [String: Any] else {
            return nil
        }
        return dict
    }

    static func int(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if let n = value as? Int { return n }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String, let n = Int(s) { return n }
        return nil
    }

    static func number(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let n = value as? Double { return n }
        if let n = value as? NSNumber { return n.doubleValue }
        if let n = value as? Int { return Double(n) }
        if let s = value as? String, let n = Double(s) { return n }
        return nil
    }
}
