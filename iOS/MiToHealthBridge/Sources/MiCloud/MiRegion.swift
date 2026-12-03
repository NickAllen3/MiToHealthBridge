import Foundation

/// Mi Fitness 云端域名、路径与地区映射（对齐 Python `mifit/region.py`）。
enum MiRegion {
    static let baseHost = "https://hlth.io.mi.com/"
    static let basePath = "app/v1/"
    static let sid = "miothealth"
    static let accountDomain = "https://account.xiaomi.com"

    /// 国家码 → 后端地区；未列出的回退 `cn`。首版以国内账号为主。
    private static let countryToRegion: [String: String] = [
        "CN": "cn", "HK": "sg", "MO": "sg", "TW": "sg", "JP": "sg", "KR": "sg",
        "SG": "sg", "MY": "sg", "TH": "sg", "PH": "sg", "ID": "sg", "VN": "sg",
        "US": "us", "CA": "us", "BR": "us", "AU": "sg",
        "DE": "de", "FR": "de", "GB": "de", "IT": "de", "ES": "de", "NL": "de",
        "IN": "i2", "RU": "ru",
    ]

    static func region(forCountryCode cc: String?) -> String? {
        guard let cc = cc?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !cc.isEmpty else { return nil }
        return countryToRegion[cc]
    }

    /// cn 地区保持原域名；其余在 `://` 后插入 `<region>.` 前缀。
    static func regionalize(_ url: String, region: String) -> String {
        if region == "cn" { return url }
        return url.replacingOccurrences(of: "://", with: "://\(region).", options: .anchored)
    }
}
