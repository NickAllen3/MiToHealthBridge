import Foundation
import CryptoKit

/// Mi Fitness 云端请求的签名与加解密原语。
///
/// 口径与 Python 端 `mifit/crypto.py` 逐字对齐：
/// - `signed_nonce = b64(SHA256(b64decode(ssecurity) + b64decode(nonce)))`
/// - RC4 使用 signed_nonce 解码后的 32 字节作 key，先丢弃前 1024 字节密钥流；单次 cipher 状态连续
/// - 签名 = `b64(SHA1("METHOD&path&" + 排序后 "k=v" … + "&" + signed_nonce))`
enum MiCrypto {

    // MARK: - RC4

    /// 带 Mi Fitness 1024 字节丢弃的 RC4 流密码。
    final class RC4 {
        private var state: [Int]
        private var i = 0
        private var j = 0

        init(key: Data) {
            precondition(!key.isEmpty, "RC4 key must not be empty.")
            state = Array(0..<256)
            var j = 0
            for k in 0..<256 {
                j = (j + state[k] + Int(key[k % key.count])) & 0xFF
                state.swapAt(k, j)
            }
            self.i = 0
            self.j = 0
            _ = apply(Data(count: Self.discardBytes)) // 丢弃首段密钥流
        }

        private static let discardBytes = 1024

        /// 加解密同函数；返回与输入等长的 Data。
        func apply(_ data: Data) -> Data {
            var out = Data()
            out.reserveCapacity(data.count)
            for byte in data {
                i = (i + 1) & 0xFF
                j = (j + state[i]) & 0xFF
                state.swapAt(i, j)
                let keystream = UInt8(state[(state[i] + state[j]) & 0xFF])
                out.append(byte ^ keystream)
            }
            return out
        }
    }

    // MARK: - 摘要

    static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func sha1(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    // MARK: - Nonce 与 signed nonce

    /// 12 字节 nonce：8 随机字节 + 大端 int32（分钟数），base64。
    static func generateNonce(timeDiffMs: Int64 = 0) -> String {
        var random = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &random)
        let minutes = Int32((Int64(Date().timeIntervalSince1970 * 1000) + timeDiffMs) / 60_000).bigEndian
        var minuteBytes = minutes
        let tail = withUnsafeBytes(of: &minuteBytes) { Data($0) }
        return (Data(random) + tail).base64EncodedString()
    }

    /// `b64(SHA256(b64decode(ssecurity) + b64decode(nonce)))`。
    static func signedNonce(ssecurity: String, nonce: String) -> String {
        guard let ss = Data(base64Encoded: ssecurity),
              let nc = Data(base64Encoded: nonce) else {
            return ""
        }
        return sha256(ss + nc).base64EncodedString()
    }

    // MARK: - 签名

    /// `b64(SHA1(METHOD & path & 排序 k=v … & signed_nonce))`。
    static func buildSignature(method: String, path: String,
                               params: [String: String], signedNonce: String) -> String {
        var parts = [method.uppercased(), Self.pathComponent(path)]
        for key in params.keys.sorted() {
            parts.append("\(key)=\(params[key] ?? "")")
        }
        parts.append(signedNonce)
        let joined = parts.joined(separator: "&")
        return sha1(Data(joined.utf8)).base64EncodedString()
    }

    /// 取 URL 的 path 部分（与 Python `urlparse(path).path` 对齐）。
    private static func pathComponent(_ path: String) -> String {
        guard let url = URL(string: path), let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return path
        }
        return comps.path
    }

    // MARK: - 请求参数加密

    /// 签名并 RC4 加密请求参数，返回 `rc4_hash__`、各加密值、`signature`、`_nonce`。
    static func encryptQueryParams(method: String, path: String,
                                   params: [String: String],
                                   nonce: String, ssecurity: String) -> [String: String] {
        let signed = signedNonce(ssecurity: ssecurity, nonce: nonce)
        guard let key = Data(base64Encoded: signed) else { return [:] }

        var plain = params.filter { !$0.key.isEmpty && !$0.value.isEmpty }
        plain["rc4_hash__"] = buildSignature(method: method, path: path, params: plain, signedNonce: signed)

        let cipher = RC4(key: key)
        var encrypted: [String: String] = [:]
        for key in plain.keys.sorted() {
            let value = plain[key] ?? ""
            encrypted[key] = cipher.apply(Data(value.utf8)).base64EncodedString()
        }
        encrypted["signature"] = buildSignature(method: method, path: path, params: encrypted, signedNonce: signed)
        encrypted["_nonce"] = nonce
        return encrypted
    }

    // MARK: - 响应解密

    /// 响应体：base64 → RC4 → UTF-8 → JSON 对象。
    static func decryptResponse(body: String, nonce: String, ssecurity: String) throws -> [String: Any] {
        let signed = signedNonce(ssecurity: ssecurity, nonce: nonce)
        guard let key = Data(base64Encoded: signed),
              let bodyData = Data(base64Encoded: body) else {
            throw MiCryptoError.decoding
        }
        let plain = RC4(key: key).apply(bodyData)
        let object = try JSONSerialization.jsonObject(with: plain, options: [.fragmentsAllowed])
        guard let dict = object as? [String: Any] else {
            throw MiCryptoError.notAnObject
        }
        return dict
    }
}

enum MiCryptoError: Error {
    case decoding
    case notAnObject
}
