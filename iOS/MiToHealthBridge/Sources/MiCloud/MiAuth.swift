import Foundation
import CryptoKit

/// 小米账号登录与会话续期（对齐 Python `mifit/auth/qr.py`、`auth/renew.py`）。
///
/// 流程：申请二维码 → 长轮询等待批准 → 用登录结果换服务令牌；
/// 续期用已存 passToken 走 serviceLogin，不再扫码。
enum MiAuth {

    struct QrChallenge {
        let loginUrl: String
        let qrPayload: String
        let lpUrl: String
    }

    struct LoginResult {
        let passToken: String
        let cUserId: String
        let ssecurity: String
        let nonce: String
        let location: String
        let userId: String
        let regionHint: String?
    }

    private static let accountDomain = MiRegion.accountDomain
    private static let qrLoginEndpoint = accountDomain + "/longPolling/loginUrl"
    private static let renewURL = accountDomain + "/pass/serviceLogin"
    private static let safePrefix = "&&&START&&&"

    // 申请二维码为短请求；长轮询悬挂等待批准对齐 Python 120s；STS/续期为短请求。
    private static let httpApply = MiHTTP(allowRedirects: true, timeoutInterval: 20)
    private static let httpFollow = MiHTTP(allowRedirects: true, timeoutInterval: 120)
    private static let httpNoRedirect = MiHTTP(allowRedirects: false, timeoutInterval: 30)

    // MARK: - 设备 ID

    /// 16 位大写十六进制随机设备 ID。
    static func newDeviceId() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &bytes)
        return Data(bytes).map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - 二维码登录

    /// 申请一次二维码登录挑战。
    static func requestQrLogin(deviceId: String) async throws -> QrChallenge {
        let response = try await httpApply.get(
            qrLoginEndpoint,
            params: ["sid": MiRegion.sid, "_json": "true"],
            cookies: ["deviceId": deviceId]
        )
        let payload = try loadJSON(response, what: "QR 登录申请")
        try raiseForCode(payload, what: "QR 登录申请")

        let loginUrl = text(payload["loginUrl"])
        let qr = text(payload["qr"])
        let lp = text(payload["lp"])
        guard !loginUrl.isEmpty, !qr.isEmpty, !lp.isEmpty else {
            throw MiError.decode("QR 登录响应缺少 loginUrl/qr/lp 字段。")
        }
        return QrChallenge(loginUrl: loginUrl, qrPayload: qr, lpUrl: lp)
    }

    /// 长轮询等待用户批准，解析登录结果。
    static func pollQrLogin(_ challenge: QrChallenge, deviceId: String) async throws -> LoginResult {
        let response = try await httpFollow.get(
            challenge.lpUrl,
            cookies: ["deviceId": deviceId]
        )
        return try parseLoginContent(response, what: "二维码长轮询", known: nil)
    }

    /// 用登录结果在 STS 地址换取服务令牌，构建会话。
    static func exchangeSts(_ result: LoginResult, deviceId: String) async throws -> MiSession {
        guard let url = URL(string: result.location), url.scheme == "https", url.host != nil else {
            throw MiError.decode("STS 地址不是合法的 https 地址，已拒绝请求。")
        }

        let clientSign = Self.clientSign(nonce: result.nonce, ssecurity: result.ssecurity)
        let response = try await httpNoRedirect.get(
            result.location,
            params: ["clientSign": clientSign, "_userIdNeedEncrypt": "true"]
        )

        guard response.status == 200 || response.status == 302 else {
            throw MiError.api("STS 交换失败（HTTP \(response.status)）。", code: nil, payload: nil)
        }

        let sidTokenName = "\(MiRegion.sid)_serviceToken"
        let serviceToken = response.cookies[sidTokenName] ?? response.cookies["serviceToken"]
        guard let serviceToken, !serviceToken.isEmpty else {
            let names = response.cookies.keys.sorted()
            let headerNames = response.headers.keys.sorted()
            let snippet = String(response.body.prefix(200))
            let lens = "nonce=\(result.nonce.count) ssec=\(result.ssecurity.count) loc=\(result.location.count) sign=\(clientSign.count) uid=\(result.userId.count) cUid=\(result.cUserId.count)"
            // 完整输出原始 location（去掉 auth 值以缩短），用于核对服务端下发形态。
            let locRedacted = result.location.replacingOccurrences(
                of: #"auth=[^&]+"#, with: "auth=<\(authLength(result.location))>", options: .regularExpression)
            let detail = "HTTP \(response.status)；\(lens)；\nlocation: \(locRedacted)\nfinalURL: \(response.finalURL)\nCookie: \(names.joined(separator: ","))；头: \(headerNames.joined(separator: ","))；Body: \(snippet)"
            throw MiError.api("STS 响应未包含 \(sidTokenName) 或 serviceToken（\(detail)）。", code: nil, payload: ["status": response.status, "cookieNames": names, "headerNames": headerNames, "body": snippet, "finalURL": response.finalURL, "lens": lens, "location": locRedacted])
        }

        let extraCookies = response.cookies.filter { $0.key != sidTokenName && $0.key != "serviceToken" }

        return MiSession(
            userId: result.userId,
            cUserId: result.cUserId,
            serviceToken: serviceToken,
            ssecurity: result.ssecurity,
            region: resolveRegion(result.regionHint),
            createdAt: utcNowISO(),
            extraCookies: extraCookies,
            passToken: result.passToken,
            deviceId: deviceId,
            renewedAt: nil
        )
    }

    /// 用 passToken 免扫码续期；返回新会话，保留地区/登录时间/设备 ID。
    static func renew(_ session: MiSession) async throws -> MiSession {
        guard session.canRenew else {
            throw MiError.renewal("会话缺少 passToken 或用户 ID，无法续期。", code: nil)
        }

        var cookies: [String: String] = [
            "userId": session.userId,
            "passToken": session.passToken,
        ]
        if !session.deviceId.isEmpty { cookies["deviceId"] = session.deviceId }

        let response = try await httpNoRedirect.get(
            renewURL,
            params: ["sid": MiRegion.sid, "_json": "true"],
            cookies: cookies
        )

        let known = [
            "userId": session.userId,
            "passToken": session.passToken,
            "cUserId": session.cUserId,
        ]
        let result: LoginResult
        do {
            result = try parseLoginContent(response, what: "serviceLogin", known: known)
        } catch let error as MiError {
            switch error {
            case .notificationRequired:
                throw MiError.renewal("小米要求先完成安全确认，才能续期会话。", code: nil)
            case .api(_, let code, _):
                throw MiError.renewal("小米拒绝了存储的 passToken。", code: code)
            default:
                throw error
            }
        }

        let renewed = try await exchangeSts(result, deviceId: session.deviceId)
        return MiSession(
            userId: renewed.userId,
            cUserId: renewed.cUserId,
            serviceToken: renewed.serviceToken,
            ssecurity: renewed.ssecurity,
            region: session.region,
            createdAt: session.createdAt,
            extraCookies: renewed.extraCookies,
            passToken: result.passToken,
            deviceId: session.deviceId,
            renewedAt: utcNowISO()
        )
    }

    // MARK: - 登录结果解析

    private static func parseLoginContent(_ response: MiHTTP.Response,
                                          what: String,
                                          known: [String: String]?) throws -> LoginResult {
        let payload = try loadJSON(response, what: what)
        try raiseForCode(payload, what: what)

        let securityStatus = toInt(payload["securityStatus"]) ?? 0
        if securityStatus != 0 {
            let notification = text(payload["notificationUrl"])
            guard !notification.isEmpty else {
                throw MiError.api("\(what) 要求安全确认，但未给出确认地址。", code: nil, payload: nil)
            }
            let urlString = notification.hasPrefix("http") ? notification : accountDomain + notification
            guard let url = URL(string: urlString) else {
                throw MiError.decode("安全确认地址无效。")
            }
            throw MiError.notificationRequired(url)
        }

        let stored = known ?? [:]
        func identity(_ name: String) -> String {
            let json = text(payload[name])
            if !json.isEmpty { return json }
            let cookie = text(response.cookies[name])
            if !cookie.isEmpty { return cookie }
            return text(stored[name])
        }

        let userId = identity("userId")
        let passToken = identity("passToken")
        let cUserId = identity("cUserId")
        let location = text(payload["location"])
        var ssecurity = text(payload["ssecurity"])
        var nonce = nonceText(payload["nonce"])

        if ssecurity.isEmpty || nonce == nil {
            let pragma = extensionPragma(response.headers)
            if ssecurity.isEmpty { ssecurity = text(pragma["ssecurity"]) }
            if nonce == nil { nonce = nonceText(pragma["nonce"]) }
        }

        let missing = [
            ("userId", !userId.isEmpty), ("passToken", !passToken.isEmpty),
            ("cUserId", !cUserId.isEmpty), ("ssecurity", !ssecurity.isEmpty),
            ("nonce", nonce != nil), ("location", !location.isEmpty),
        ].filter { !$0.1 }.map { $0.0 }
        guard missing.isEmpty, let nonce else {
            throw MiError.decode("\(what) 结果缺少字段：\(missing.joined(separator: ", "))。")
        }

        let regionHint = ["userRegion", "user_region", "region", "countryCode", "country"]
            .compactMap { text(payload[$0]) }.first

        return LoginResult(
            passToken: passToken, cUserId: cUserId, ssecurity: ssecurity,
            nonce: nonce, location: location, userId: userId, regionHint: regionHint
        )
    }

    // MARK: - 签名与工具

    /// STS 客户端签名：`base64(SHA1("nonce=<nonce>&<ssecurity>"))`。
    private static func clientSign(nonce: String, ssecurity: String) -> String {
        let digest = MiCrypto.sha1(Data("nonce=\(nonce)&\(ssecurity)".utf8))
        return digest.base64EncodedString()
    }

    /// 取 `location` 中 `auth` 参数的字符长度（不输出值本身）。
    private static func authLength(_ location: String) -> Int {
        guard let comps = URLComponents(string: location),
              let auth = comps.queryItems?.first(where: { $0.name == "auth" })?.value else { return 0 }
        return auth.count
    }

    private static func loadJSON(_ response: MiHTTP.Response, what: String) throws -> [String: Any] {
        guard (200...299).contains(response.status) else {
            let snippet = String(response.body.prefix(200))
            throw MiError.api("\(what) 失败（HTTP \(response.status)）：\(snippet)", code: nil, payload: ["body": snippet, "headers": response.headers])
        }
        var body = response.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix(safePrefix) { body = String(body.dropFirst(safePrefix.count)) }
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let dict = object as? [String: Any] else {
            throw MiError.decode("\(what) 返回的内容不是有效 JSON 对象。")
        }
        return dict
    }

    private static func raiseForCode(_ payload: [String: Any], what: String) throws {
        guard let code = toInt(payload["code"]) else {
            throw MiError.api("\(what) 响应缺少数字 code。", code: nil, payload: payload)
        }
        guard code == 0 else {
            let desc = !text(payload["desc"]).isEmpty ? text(payload["desc"]) : text(payload["description"])
            throw MiError.api("\(what) 被拒绝（code \(code)）\(desc.isEmpty ? "." : "：\(desc)")", code: code, payload: payload)
        }
    }

    private static func extensionPragma(_ headers: [String: String]) -> [String: Any] {
        guard let raw = headers["extension-pragma"],
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return [:] }
        return dict
    }

    private static func resolveRegion(_ hint: String?) -> String {
        guard let hint = hint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty else {
            return "cn"
        }
        if let mapped = MiRegion.region(forCountryCode: hint) { return mapped }
        let known = ["cn", "sg", "us", "de", "i2", "ru"]
        return known.contains(hint.lowercased()) ? hint.lowercased() : "cn"
    }

    private static func utcNowISO() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date()).replacingOccurrences(of: "+00:00", with: "Z")
    }

    private static func text(_ value: Any?) -> String {
        guard let value else { return "" }
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? Int { return String(n) }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    private static func toInt(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if let n = value as? Int { return n }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String, let n = Int(s.trimmingCharacters(in: .whitespaces)) { return n }
        return nil
    }

    private static func nonceText(_ value: Any?) -> String? {
        guard let n = toInt(value) else { return nil }
        return String(n)
    }
}
