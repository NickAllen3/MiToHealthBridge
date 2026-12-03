import Foundation
import CryptoKit
import CommonCrypto

/// FDS 文件类型（对齐 mifit/fds/ids.py）。
enum FdsFileType {
    static let record: Int = 0
    static let gps: Int = 2
}

/// 一个训练在 FDS 上的文件引用。`sid` 只参与哈希，不输出到任何日志或错误文案。
struct FdsRef {
    let sid: String
    let timestamp: Int
    let tz15: Int
    let proto: Int
    let fileType: Int

    /// Time（uint32 LE）+ 时区（int8）+ 1 字节运动格式/文件类型标志。
    func keyBytes() -> Data {
        var d = Data()
        var t = UInt32(timestamp).littleEndian
        withUnsafeBytes(of: &t) { d.append(contentsOf: $0) }
        d.append(UInt8(bitPattern: Int8(tz15)))
        let flags = UInt8(((1 << 7) + (proto << 2) + fileType) & 0xFF)
        d.append(flags)
        return d
    }

    /// `base64url(key)_base64url(sha1(sid))`，均不带填充。
    func suffix() -> String {
        let digest = Insecure.SHA1.hash(data: Data(sid.utf8))
        let keyPart = FdsCoding.b64urlEncode(keyBytes())
        let sidPart = FdsCoding.b64urlEncode(Data(digest))
        return "\(keyPart)_\(sidPart)"
    }

    /// 服务端答案映射中该文件使用的键。
    func serverKey() -> String {
        "\(suffix())_\(timestamp)"
    }
}

/// 一条 FDS 文件的下载凭证：预签名直链 + AES 密钥（均为机密，只驻留内存）。
struct FdsEntry {
    let url: String
    let keyB64: String?
    let method: String?
    let expiresS: Int?
}

/// base64url 编解码（对齐 mifit/fds/cipher.py 的严格口径，此处容错补全填充）。
enum FdsCoding {
    static func b64urlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func b64urlDecode(_ text: String) -> Data? {
        var core = text.trimmingCharacters(in: .whitespacesAndNewlines)
        core = core.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "=", with: "")
        while core.count % 4 != 0 { core += "=" }
        return Data(base64Encoded: core)
    }
}

/// FDS 下载链路：签名取直链 → 无鉴权 GET 预签名链接 → AES-CBC 解密。
///
/// 对应 Python `mifit/fds/urls.py`、`download.py`、`cipher.py`：
/// - 直链请求走签名后的健康域 `healthapp/service/gen_download_url`；
/// - 预签名链接自带签名，下载时不携带会话 Cookie；
/// - 密文为 base64url（可能包在 JSON 字符串里），AES-CBC，固定 IV，PKCS#7 填充。
final class FdsClient: Sendable {
    private let transport: MiTransport
    private let session: URLSession

    init(transport: MiTransport) {
        self.transport = transport
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
    }

    /// 拉取某条训练的 RECORD 明文；文件不存在或链路失败时返回 `nil`（上层回退分钟级心率）。
    func fetchRecordPlain(sid: String,
                          timestamp: Int,
                          tz15: Int,
                          proto: Int) async throws -> Data? {
        let ref = FdsRef(sid: sid, timestamp: timestamp, tz15: tz15,
                         proto: proto, fileType: FdsFileType.record)
        let entries = try await requestURLs(sid: sid, refs: [ref])
        guard let entry = entries[ref.serverKey()],
              let url = URL(string: entry.url) else { return nil }
        let body = try await download(url: url)
        guard let keyB64 = entry.keyB64 else { return nil }
        return try Self.decrypt(body: body, keyB64: keyB64)
    }

    // MARK: - 直链请求

    private func requestURLs(sid: String, refs: [FdsRef]) async throws -> [String: FdsEntry] {
        let items = refs.map { ["timestamp": $0.timestamp, "suffix": $0.suffix()] }
        let payload = try await transport.getJSON(
            "service/gen_download_url",
            dataObj: ["did": sid, "items": items],
            signPath: "/service/gen_download_url",
            basePath: "healthapp/"
        )
        guard let result = payload["result"] as? [String: Any] else {
            throw MiError.decode("下载链接响应缺少 result 映射。")
        }
        var out: [String: FdsEntry] = [:]
        for (key, raw) in result {
            guard let dict = raw as? [String: Any],
                  let url = dict["url"] as? String, !url.isEmpty else { continue }
            let keyB64 = dict["obj_key"] as? String
            out[key] = FdsEntry(
                url: url,
                keyB64: (keyB64?.isEmpty == true) ? nil : keyB64,
                method: dict["method"] as? String,
                expiresS: MiClient.int(dict["expires_time"])
            )
        }
        return out
    }

    // MARK: - 下载

    private func download(url: URL) async throws -> Data {
        guard url.scheme == "https",
              let host = url.host,
              host.hasSuffix(".fds.api.xiaomi.com") else {
            throw MiError.decode("下载链接主机不受信。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        guard let status = http?.statusCode, status == 200 else {
            throw MiError.network(URLError(.badServerResponse))
        }
        return data
    }

    // MARK: - 解密

    static func decrypt(body: Data, keyB64: String) throws -> Data {
        guard let key = FdsCoding.b64urlDecode(keyB64),
              [16, 24, 32].contains(key.count) else {
            throw MiError.decode("FDS 密钥长度无效。")
        }

        var text = String(data: body, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 响应体可能是被 JSON 引号包裹的字符串。
        if text.first == "\"",
           let jsonData = text.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: jsonData, options: .fragmentsAllowed) as? String {
            text = decoded
        }
        guard let ciphertext = FdsCoding.b64urlDecode(text),
              !ciphertext.isEmpty,
              ciphertext.count % 16 == 0 else {
            throw MiError.decode("FDS 密文长度无效。")
        }

        let iv = Data("1234567887654321".utf8)
        return try aesCBCDecrypt(ciphertext: ciphertext, key: key, iv: iv)
    }

    private static func aesCBCDecrypt(ciphertext: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: ciphertext.count)
        var outLen: size_t = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            ciphertext.withUnsafeBytes { ctBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, key.count,
                                ivBuf.baseAddress,
                                ctBuf.baseAddress, ctBuf.count,
                                outBuf.baseAddress, outBuf.count,
                                &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw MiError.decode("AES-CBC 解密失败。")
        }
        out.removeSubrange(Int(outLen)...)
        return out
    }
}
