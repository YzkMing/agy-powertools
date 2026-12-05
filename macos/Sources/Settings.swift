import Foundation
import CoreFoundation

final class Settings {
    private let path: URL
    let defaults: Object
    private(set) var value: Object
    private static let enums: [String: [String]] = [
        "language": ["zh-CN", "zh-TW", "en", "fr", "ja", "ko", "de", "es", "ru", "vi", "pt-BR", "tr", "th"],
        "overviewRange": ["weeklyQuota", "today", "24h", "yesterday", "week", "month", "30d", "all"],
        "pricingMode": ["standard", "promo"], "tokenUnit": ["compact", "zh"], "currency": ["USD", "CNY", "HKD", "TWD", "EUR", "GBP", "JPY", "KRW", "THB", "SGD", "CAD", "AUD", "BRL", "TRY", "VND", "RUB"],
        "userBubblePreset": ["accent", "slate", "ocean", "sage", "sand", "plum", "custom"],
        "composerIndicatorTone": ["semantic", "muted"], "composerQuotaWindow": ["auto", "5h", "weekly", "both"],
        "composerQuotaHaloWindow": ["auto", "5h", "weekly"], "composerQuotaHaloTone": ["semantic", "monochrome"],
        "composerWorkingBeamPalette": ["gemini", "aurora", "colorful", "neon", "accent", "quota"],
        "sidebarRunningBeamPalette": ["sync", "gemini", "aurora", "colorful", "neon", "accent"],
        "sidebarRunningBeamStyle": ["sweep", "pulse-inner", "pulse-outside"],
        "autoAllowScope": ["once", "session"],
        "autoSwitchQuotaGroup": ["any", "active", "gemini", "claude"],
        "accountViewMode": ["list", "card"], "accountQuotaWindow": ["5h", "weekly"]
    ]

    init(paths: Paths) throws {
        path = paths.data.appendingPathComponent("settings-macos.json")
        var initial = try readObject(Resources.url("defaults.json"))
        let language = Locale.preferredLanguages.first ?? "en"
        if language.hasPrefix("zh") {
            initial["language"] = ["hant", "tw", "hk", "mo"].contains(where: { language.lowercased().contains($0) }) ? "zh-TW" : "zh-CN"
        } else { initial["language"] = language.hasPrefix("pt") ? "pt-BR" : String(language.prefix(2)) }
        if !Self.enums["language"]!.contains(text(initial["language"])) { initial["language"] = "en" }
        defaults = initial
        value = initial
        if fileManager.fileExists(atPath: path.path) {
            for (key, item) in try readObject(path) where initial[key] != nil {
                try validate(key, item)
                value[key] = item
            }
        }
    }

    private func validate(_ key: String, _ item: Any) throws {
        guard let fallback = defaults[key] else { throw HostError("Unsupported setting: \(key)") }
        if let allowed = Self.enums[key] {
            guard allowed.contains(text(item)) else { throw HostError("Invalid setting: \(key)") }
        } else if let num = fallback as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            guard let val = item as? NSNumber, CFGetTypeID(val) == CFBooleanGetTypeID() else { throw HostError("Expected boolean: \(key)") }
            if ["macAutoRelaunch", "autoCheckUpdates", "autoInstallUpdates"].contains(key), val.boolValue {
                throw HostError("Use the native launcher and native distribution to manage startup and updates")
            }
        } else if fallback is String {
            guard let str = item as? String, str.utf8.count <= 2048,
                  str.rangeOfCharacter(from: .controlCharacters) == nil else { throw HostError("Invalid text: \(key)") }
            if key == "customFont", str.range(of: "[;{}\\\\<>]", options: .regularExpression) != nil { throw HostError("Invalid font") }
            if key == "userBubbleColor", str.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) == nil { throw HostError("Invalid color") }
            if key == "proxyUrl", !str.isEmpty { _ = try ProxyConfiguration(url: str) }
            if key == "syncDir", !str.isEmpty, !str.hasPrefix("/") { throw HostError("Sync directory must be absolute") }
            if key == "syncSshHosts" { _ = try SSHConfiguration.hosts(str) }
        } else {
            guard let num = item as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), num.doubleValue.isFinite else { throw HostError("Invalid number: \(key)") }
            guard num.doubleValue.rounded() == num.doubleValue else { throw HostError("Expected an integer: \(key)") }
            let limits: [String: ClosedRange<Double>] = ["pasteCollapseThreshold": 200...100000, "userBubbleStrength": 10...100,
                "composerWorkingBeamSpeed": 25...200, "sidebarRunningBeamSpeed": 25...200]
            if let range = limits[key], !range.contains(num.doubleValue) { throw HostError("Out of range: \(key)") }
            let choices = ["customFontWeight": [0, 300, 400, 500, 600, 700], "contextLimit": [0, 256000, 500000, 1000000],
                           "sidebarProjectLimit": [-1, 0, 1, 2, 3, 4, 5, 10]]
            if let allowed = choices[key], !allowed.contains(num.intValue) { throw HostError("Invalid choice: \(key)") }
        }
    }

    @discardableResult func set(_ patch: Object) throws -> Object {
        for (key, item) in patch { try validate(key, item) }
        var next = value.merging(patch, uniquingKeysWith: { _, new in new })
        if let hosts = patch["syncSshHosts"] as? String { next["syncSshHosts"] = try SSHConfiguration.hosts(hosts).joined(separator: ", ") }
        try writeObject(next, to: path)
        value = next
        return next
    }

    func reset() throws -> Object { try set(defaults) }

    func export() -> Object {
        var portable = value
        for key in ["enabled", "multiAccount", "autoSwitchAccount", "autoSwitchQuotaGroup", "autoAllow", "syncEnabled", "syncDir", "syncDeviceName", "syncSshHosts", "macAutoRelaunch", "autoCheckUpdates", "autoInstallUpdates"] { portable.removeValue(forKey: key) }
        var stripped = false
        if var url = URLComponents(string: text(portable["proxyUrl"])) {
            stripped = url.user != nil || url.password != nil
            url.user = nil; url.password = nil; portable["proxyUrl"] = url.string ?? ""
        }
        return ["format": "agy-powertools-settings", "schemaVersion": 1, "pluginVersion": version, "settings": portable,
                "exportedAt": ISO8601DateFormatter().string(from: Date()), "strippedProxyAuth": stripped]
    }

    func importPayload(_ input: Any?) throws -> Object {
        let payload: Object
        if let raw = input as? String {
            guard raw.utf8.count <= 128 * 1024 else { throw HostError("Settings import exceeds 128 KB") }
            payload = try object(Data(raw.utf8))
        } else { payload = dict(input) }
        guard text(payload["format"]) == "agy-powertools-settings", integer(payload["schemaVersion"]) == 1 else { throw HostError("Unsupported settings format") }
        let portable = dict(export()["settings"])
        var patch: Object = [:], skipped: [String] = []
        for (key, item) in dict(payload["settings"]) {
            guard portable[key] != nil else { skipped.append(key); continue }
            try validate(key, item)
            if key == "proxyUrl", var url = URLComponents(string: text(item)) { url.user = nil; url.password = nil; patch[key] = url.string ?? "" }
            else { patch[key] = item }
        }
        guard !patch.isEmpty else { throw HostError("No applicable settings") }
        return ["settings": try set(patch), "appliedCount": patch.count, "importedKeys": Array(patch.keys), "skippedKeys": skipped]
    }
}
