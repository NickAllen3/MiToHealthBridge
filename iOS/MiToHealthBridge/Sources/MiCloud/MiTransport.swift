import Foundation

/// 签名加密的区域化 HTTP 传输层（对齐 Python `mifit/transport.py`）。
///
/// 一次调用一个请求：载荷序列化为紧凑 JSON，作为唯一被签名/加密的 `data` 参数；
/// 响应体 RC4 解密；先看 HTTP 状态码，再看解密后的业务 `code`。
/// 401 时通过 `renew` 钩子续期一次并重发。
final class MiTransport: @unchecked Sendable {
    private(set) var session: MiSession
    private let urlSession: URLSession
    private let renew: ((MiSession) async throws -> MiSession)?
    private var renewalsLeft: Int
    private let maxRenewals: Int

    init(session: MiSession,
         renew: ((MiSession) async throws -> MiSession)? = nil,
         maxRenewals: Int = 3) {
        self.session = session
        self.renew = renew
        self.maxRenewals = maxRenewals
        self.renewalsLeft = maxRenewals
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.urlSession = URLSession(configuration: config)
    }

    // MARK: - 单次请求

    /// GET 端点并返回解密后的业务字典。
    func getJSON(_ endpoint: String,
                 dataObj: [String: Any]? = nil,
                 signPath: String? = nil,
                 basePath: String = MiRegion.basePath) async throws -> [String: Any] {
        var (response, _) = try await send(endpoint, dataObj: dataObj, signPath: signPath, basePath: basePath)

        // 401：尝试续期一次。
        if response.status == 401, renew != nil, renewalsLeft > 0 {
            renewalsLeft -= 1
            do {
                guard let renew else { throw MiError.auth("未配置续期。") }
                let renewed = try await renew(session)
                if renewed.serviceToken == session.serviceToken {
                    throw MiError.auth("续期返回了相同令牌，请求未重试。")
                }
                session = renewed
                (response, _) = try await send(endpoint, dataObj: dataObj, signPath: signPath, basePath: basePath)
                if response.status == 401 {
                    renewalsLeft = 0
                    throw MiError.auth("续期后仍被 401 拒绝，可能是签名被拒。")
                }
            } catch let e as MiError {
                throw e
            } catch let e {
                throw MiError.network(e)
            }
        }

        guard (200...299).contains(response.status) else {
            throw MiError.api("请求失败（HTTP \(response.status)）。", code: nil, payload: nil)
        }

        let payload: [String: Any]
        do {
            payload = try MiCrypto.decryptResponse(body: response.body, nonce: response.nonce, ssecurity: session.ssecurity)
        } catch {
            throw MiError.api("响应体无法解密或解析。", code: nil, payload: nil)
        }

        let code = (payload["code"] as? Int) ?? ((payload["code"] as? NSNumber)?.intValue)
        if code != 0 {
            let message = (payload["message"] as? String) ?? (payload["desc"] as? String) ?? "接口返回错误。"
            throw MiError.api(message, code: code, payload: payload)
        }
        return payload
    }

    // MARK: - 分页拉取

    /// 跟随游标分页拉取全部条目。
    func getPaged(_ endpoint: String,
                  dataObj: [String: Any],
                  listKey: String = "data_list",
                  maxPages: Int? = nil) async throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        var request = dataObj
        var pages = 0

        while maxPages == nil || pages < maxPages! {
            let payload = try await getJSON(endpoint, dataObj: request)
            let result = payload["result"] as? [String: Any] ?? payload
            let rows = (result[listKey] as? [[String: Any]]) ?? []
            items.append(contentsOf: rows)

            let hasMore = (result["has_more"] as? Bool) ?? false
            guard hasMore else { break }
            guard let nextKey = result["next_key"] as? String, !nextKey.isEmpty,
                  nextKey != (request["next_key"] as? String) else { break }
            request = dataObj.merging(["next_key": nextKey]) { _, new in new }
            pages += 1
        }
        return items
    }

    // MARK: - 发送

    private struct RawResponse {
        let status: Int
        let body: String
        let nonce: String
    }

    private func send(_ endpoint: String,
                      dataObj: [String: Any]?,
                      signPath: String?,
                      basePath: String) async throws -> (RawResponse, String) {
        let baseURL = MiRegion.regionalize(MiRegion.baseHost + basePath + endpoint, region: session.region)
        guard let url = URL(string: baseURL), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw MiError.decode("无法构造请求 URL：\(baseURL)")
        }

        let nonce = MiCrypto.generateNonce()
        var plain: [String: String] = [:]
        if let dataObj {
            let compact = try Self.compactJSON(dataObj)
            plain["data"] = compact
        }

        let signedPath = signPath ?? components.path
        let encrypted = MiCrypto.encryptQueryParams(
            method: "GET", path: signedPath, params: plain,
            nonce: nonce, ssecurity: session.ssecurity
        )
        // 不走 queryItems 往返：加密值是 base64（含 + / =），URLComponents 会把 `+` 解成空格，
        // 服务端签名校验必失败（401）。与 Python requests 的 params 一致：对值做完整百分号编码。
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        components.percentEncodedQuery = encrypted.keys.sorted().map { key in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = (encrypted[key] ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(k)=\(v)"
        }.joined(separator: "&")

        guard let requestURL = components.url else {
            throw MiError.decode("无法构造请求 URL 查询。")
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
        request.setValue(session.region, forHTTPHeaderField: "region_tag")

        let (data, response) = try await urlSession.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""
        return (RawResponse(status: status, body: body, nonce: nonce), baseURL)
    }

    // MARK: - Cookie

    private func cookieHeader() -> String {
        var cookies: [String: String] = [
            "serviceToken": session.serviceToken,
            "cUserId": session.cUserId,
        ]
        if !session.userId.isEmpty { cookies["userId"] = session.userId }
        if let locale = session.extraCookies["locale"] ?? session.extraCookies["uLocale"] {
            cookies["locale"] = locale
        }
        return cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    // MARK: - 工具

    private static func compactJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
