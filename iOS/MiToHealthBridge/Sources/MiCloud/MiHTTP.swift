import Foundation

/// 账号域（account.xiaomi.com）专用 GET 辅助。
///
/// 手动从响应头解析 `Set-Cookie`，不依赖共享 Cookie 桶。
///
/// `allowRedirects=false` 时禁止跟随 3xx：对齐 Python `allow_redirects=False`，
/// STS / serviceLogin 需要读取首跳响应里的 `Set-Cookie`（服务令牌），
/// 跟随后跨域 Cookie 可能被丢弃。delegate 回调传入 `nil` 即取消重定向。
final class MiHTTP: @unchecked Sendable {

    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let allowRedirects: Bool
        init(_ allow: Bool) { allowRedirects = allow }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(allowRedirects ? request : nil)
        }
    }

    private let session: URLSession
    /// 跨请求累积的 Cookie 桶：对齐 Python `requests.Session`，申请阶段下发的 Cookie 带到后续轮询/STS。
    private var jar: [String: String] = [:]
    private let lock = NSLock()

    init(allowRedirects: Bool = true, timeoutInterval: TimeInterval = 45) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutInterval
        let delegate = RedirectDelegate(allowRedirects)
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    struct Response {
        let status: Int
        let body: String
        let headers: [String: String]
        let cookies: [String: String]
        let finalURL: String
    }

    func get(_ urlString: String,
             params: [String: String]? = nil,
             cookies: [String: String]? = nil) async throws -> Response {
        guard var components = URLComponents(string: urlString) else {
            throw MiError.decode("无法构造 URL：\(urlString)")
        }
        // 直接在原始查询串末尾追加，不经过 queryItems 往返：
        // URLComponents 的 queryItems getter 会把 `+` 解码成空格，setter 再编码时值就变了，
        // 服务端对 STS `auth` 参数做严格原文校验，一旦改写就回 `ok` 但不下发令牌 Cookie。
        // 追加参数只做百分号编码（含 `+` `/` `=`），与 Python requests 的 params 行为一致。
        if let params, !params.isEmpty {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let appended = params.map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }.joined(separator: "&")
            if let existing = components.percentEncodedQuery, !existing.isEmpty {
                components.percentEncodedQuery = existing + "&" + appended
            } else {
                components.percentEncodedQuery = appended
            }
        }
        guard let url = components.url else {
            throw MiError.decode("无法构造 URL 查询：\(urlString)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        lock.lock()
        var outgoing = jar
        if let cookies, !cookies.isEmpty {
            for (k, v) in cookies { outgoing[k] = v }
        }
        lock.unlock()
        if !outgoing.isEmpty {
            let header = outgoing.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw MiError.network(error)
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""
        let headers = Self.caseInsensitiveHeaders(http?.allHeaderFields)
        let setCookies = Self.parseSetCookies(http)
        lock.lock()
        for (k, v) in setCookies { jar[k] = v }
        lock.unlock()
        return Response(status: status, body: body, headers: headers, cookies: setCookies, finalURL: response.url?.absoluteString ?? "")
    }

    // MARK: - 头解析

    private static func caseInsensitiveHeaders(_ fields: [AnyHashable: Any]?) -> [String: String] {
        guard let fields else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in fields {
            guard let k = key as? String, let v = value as? String else { continue }
            out[k.lowercased()] = v
        }
        return out
    }

    /// 从 `Set-Cookie` 头解析 `name=value`；同名 Cookie 以先出现者为准。
    /// 头键名大小写不敏感遍历，避免 `allHeaderFields` 规范化后取不到头。
    private static func parseSetCookies(_ http: HTTPURLResponse?) -> [String: String] {
        guard let fields = http?.allHeaderFields else { return [:] }
        var cookies: [String: String] = [:]
        for (key, value) in fields {
            guard let k = key as? String, k.lowercased() == "set-cookie" else { continue }
            let rawList: [String]
            if let arr = value as? [String] { rawList = arr }
            else if let s = value as? String { rawList = [s] }
            else { continue }
            for raw in rawList {
                for piece in raw.components(separatedBy: ",") {
                    let trimmed = piece.trimmingCharacters(in: .whitespaces)
                    guard let eq = trimmed.firstIndex(of: "=") else { continue }
                    let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                    let value = String(trimmed[trimmed.index(after: eq)...])
                        .components(separatedBy: ";").first ?? ""
                    guard !name.isEmpty else { continue }
                    cookies[name] = value
                }
            }
        }
        return cookies
    }
}
