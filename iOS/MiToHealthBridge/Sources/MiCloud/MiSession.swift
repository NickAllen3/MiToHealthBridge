import Foundation
import Security

/// 小米账号登录会话（对齐 Python `mifit/auth/session.py`）。
/// 机密字段不参与日志输出。
struct MiSession: Codable, Equatable {
    var userId: String
    var cUserId: String
    var serviceToken: String
    var ssecurity: String
    var region: String
    var createdAt: String
    var extraCookies: [String: String]
    var passToken: String
    var deviceId: String
    var renewedAt: String?

    /// 同时持有服务令牌与用户 ID 才算有效。
    var isValid: Bool { !serviceToken.isEmpty && !userId.isEmpty }

    /// 持有 passToken 与用户 ID 才可免扫码续期。
    var canRenew: Bool { !passToken.isEmpty && !userId.isEmpty }

    enum CodingKeys: String, CodingKey {
        case userId, cUserId, serviceToken, ssecurity, region, createdAt
        case extraCookies, passToken, deviceId, renewedAt
    }
}

/// 会话的 Keychain 存取；写入失败仅告警，不抛到业务主流程。
enum MiSessionStore {
    private static let service = "com.example.mitohealthbridge.misession"
    private static let account = "default"

    static func load() -> MiSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(MiSession.self, from: data)
    }

    static func save(_ session: MiSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // 先删旧条目再增新，避免属性冲突。
        SecItemDelete(base as CFDictionary)
        var attrs = base
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
