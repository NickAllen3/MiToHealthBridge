import Foundation

/// 小米云端调用错误（对齐 Python `mifit/errors.py`）。文案只给原因，不携带令牌等机密。
enum MiError: LocalizedError {
    /// 401：会话过期或签名被拒。
    case auth(String)
    /// 会话无法自动续期，需重新登录。
    case renewal(String, code: Int?)
    /// 业务/HTTP 失败：非 2xx、解密失败或业务 code != 0。
    case api(String, code: Int?, payload: Any?)
    /// 需要账号本人在指定页面完成安全确认。
    case notificationRequired(URL)
    /// 响应无法解码或解析。
    case decode(String)
    /// 传输层网络错误。
    case network(Error)

    var errorDescription: String? {
        switch self {
        case .auth(let m): return m
        case .renewal(let m, _): return m
        case .api(let m, _, _): return m
        case .notificationRequired: return "小米要求先完成安全确认，再重新登录。"
        case .decode(let m): return "数据解析失败：\(m)"
        case .network(let e): return "网络请求失败：\(Self.networkReason(e))"
        }
    }

    private static func networkReason(_ e: Error) -> String {
        guard let ur = e as? URLError else { return e.localizedDescription }
        let reason: String
        switch ur.code {
        case .timedOut: reason = "连接超时"
        case .cannotFindHost: reason = "无法解析主机（DNS）"
        case .cannotConnectToHost: reason = "无法连接主机"
        case .notConnectedToInternet: reason = "设备未联网"
        case .networkConnectionLost: reason = "网络连接中断"
        case .secureConnectionFailed: reason = "安全连接失败"
        case .cancelled: reason = "请求已取消"
        default: reason = "网络错误 \(ur.code.rawValue)"
        }
        return "\(reason)（\(e.localizedDescription)）"
    }

    var code: Int? {
        if case .renewal(_, let c) = self { return c }
        if case .api(_, let c, _) = self { return c }
        return nil
    }

    var notificationURL: URL? {
        if case .notificationRequired(let url) = self { return url }
        return nil
    }
}
