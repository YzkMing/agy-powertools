import AppKit
import Foundation
import Security
import CryptoKit

struct ProxyConfiguration {
    let components: URLComponents
    init(url: String) throws {
        guard let parsed = URLComponents(string: url), ["http", "https", "socks5", "socks5h"].contains(parsed.scheme ?? ""),
              let host = parsed.host, !host.isEmpty, parsed.path.isEmpty || parsed.path == "/",
              parsed.query == nil, parsed.fragment == nil else { throw HostError("Invalid proxy URL") }
        components = parsed
    }
    var dictionary: [AnyHashable: Any] {
        let host = components.host!, socks = components.scheme?.hasPrefix("socks") == true
        let port = components.port ?? (socks ? 1080 : components.scheme == "https" ? 443 : 80)
        if socks {
            var result: [AnyHashable: Any] = ["SOCKSEnable": 1, "SOCKSProxy": host, "SOCKSPort": port]
            if let user = components.user { result["SOCKSUser"] = user; result["SOCKSPassword"] = components.password ?? "" }
            return result
        }
        return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port, "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
    }
    var chromiumServer: String {
        var clean = components
        clean.user = nil; clean.password = nil
        if clean.scheme == "socks5h" { clean.scheme = "socks5" }
        return clean.string!
    }
}

enum Keychain {
    static func read(service: String, account: String) throws -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data else { throw HostError("Keychain read failed (\(status))") }
        return bytes
    }
    static func write(_ data: Data, service: String, account: String, allowCreate: Bool = true) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            guard allowCreate else {
                throw HostError("Active Antigravity Keychain entry not found; sign in via Antigravity first")
            }
            let create = query.merging([kSecValueData as String: data], uniquingKeysWith: { _, new in new })
            let result = SecItemAdd(create as CFDictionary, nil)
            guard result == errSecSuccess else { throw HostError("Keychain write failed (\(result))") }
        } else if status != errSecSuccess { throw HostError("Keychain update failed (\(status))") }
    }
    static func writeVerified(_ data: Data, service: String, account: String, expectedEmail: String, allowCreate: Bool = true) throws {
        let normalized = expectedEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard try identity(data) == normalized else { throw HostError("Credential identity mismatch before Keychain write") }
        try write(data, service: service, account: account, allowCreate: allowCreate)
        guard let verified = try read(service: service, account: account),
              SHA256.hash(data: verified) == SHA256.hash(data: data),
              try identity(verified) == normalized else {
            throw HostError("Keychain read-back verification failed")
        }
    }
    static func remove(service: String, account: String) throws {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw HostError("Keychain delete failed (\(status))") }
    }
    static func identity(_ bytes: Data) throws -> String {
        var data = bytes
        for _ in 0..<3 {
            let value = String(decoding: data, as: UTF8.self)
            if value.hasPrefix("go-keyring-base64:") {
                guard let decoded = Data(base64Encoded: String(value.dropFirst("go-keyring-base64:".count))) else { throw HostError("Invalid keychain credential encoding") }
                data = decoded; continue
            }
            let credential = try object(data)
            let email = text(credential["id_token_email"]).lowercased()
            if email.contains("@") { return email }
            if let wrapped = credential["token"] as? String, let decoded = Data(base64Encoded: wrapped) { data = decoded; continue }
            throw HostError("Credential has no verifiable account identity")
        }
        throw HostError("Unsupported credential wrapping")
    }

    static func credentialHashes(_ bytes: Data) -> (credHash: String, refreshHash: String) {
        let credHash = SHA256.hash(data: bytes).prefix(8).map { String(format: "%02x", $0) }.joined()
        var data = bytes, refresh = ""
        for _ in 0..<3 {
            let value = String(decoding: data, as: UTF8.self)
            if value.hasPrefix("go-keyring-base64:"),
               let decoded = Data(base64Encoded: String(value.dropFirst("go-keyring-base64:".count))) {
                data = decoded; continue
            }
            guard let credential = try? object(data) else { break }
            let token = text(credential["refresh_token"]).isEmpty ? text(credential["refreshToken"]) : text(credential["refresh_token"])
            if !token.isEmpty { refresh = token; break }
            if let wrapped = credential["token"] as? String, let decoded = Data(base64Encoded: wrapped) { data = decoded; continue }
            break
        }
        let refreshHash = refresh.isEmpty ? "" : SHA256.hash(data: Data(refresh.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return (credHash, refreshHash)
    }
}

@MainActor final class MacSystem {
    let paths: Paths
    let settings: Settings
    var onRelaunch: ((Object) async throws -> Object)?
    private(set) var accountState: Object
    private var switchAt: Double = 0
    private var preparedCredential: Data?
    private var pendingAlias = ""

    init(paths: Paths, settings: Settings) throws {
        self.paths = paths; self.settings = settings
        let url = paths.data.appendingPathComponent("accounts-macos.json")
        accountState = fileManager.fileExists(atPath: url.path) ? try readObject(url) : ["version": 1, "activeId": "", "accounts": []]
        switchAt = number(accountState["lastAutoSwitchAtMs"])
    }
    private func persistAccounts() throws { try writeObject(accountState, to: paths.data.appendingPathComponent("accounts-macos.json")) }
    private func activeCredential() throws -> Data {
        guard let data = try Keychain.read(service: "gemini", account: "antigravity") else { throw HostError("Antigravity login credential not found") }
        return data
    }
    private static let internalAccountKeys: Set<String> = ["credHash", "refreshHash", "invalidCredHash", "invalidRefreshHash", "quarantined"]

    private func publicAccount(_ account: Object) -> Object {
        account.filter { !Self.internalAccountKeys.contains($0.key) }
    }

    private func readOnboardingState(for email: String) -> (accepted: Bool, isGcpTos: Bool?) {
        let storage = paths.userData.appendingPathComponent("app_storage.json")
        guard fileManager.fileExists(atPath: storage.path), let obj = try? readObject(storage) else { return (false, nil) }
        let lastUser = text(obj["agy.onboarding.lastLoginUsername"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let accepted = !lastUser.isEmpty && lastUser == email
        var tos: Bool? = nil
        if let raw = obj["agy.onboarding.lastLoginIsGcpTos"] as? Bool { tos = raw }
        else if let str = obj["agy.onboarding.lastLoginIsGcpTos"] as? String {
            if str.lowercased() == "true" { tos = true } else if str.lowercased() == "false" { tos = false }
        }
        return (accepted, tos)
    }

    func accountList() -> Object {
        var state = accountState
        state["accounts"] = objects(accountState["accounts"]).map(publicAccount)
        state["supported"] = true; state["vaultSupported"] = true; state["backend"] = "darwin-keychain"; state["isRemoteSsh"] = false
        state["pendingAdd"] = preparedCredential != nil
        return state
    }

    static func normalizeModelCapability(_ label: String) -> String {
        var raw = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if raw.range(of: "^orchestrator\\b", options: [.regularExpression, .caseInsensitive]) != nil,
           let open = raw.firstIndex(of: "("), let close = raw.firstIndex(of: ")"), open < close {
            raw = String(raw[raw.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let s = raw.lowercased()
            .replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\b(minimal|low|medium|high|xhigh|max|thinking|extra\\s+high)\\b", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
            .replacingOccurrences(of: "(claude-(?:opus|sonnet|haiku)-\\d+)\\.(\\d+)", with: "$1-$2", options: .regularExpression)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s
    }

    static func quotaGroupKey(_ group: Object, index: Int) -> String {
        let display = text(group["displayName"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = objects(group["buckets"]).map { text($0["bucketId"]) }.joined(separator: " ")
        let combined = "\(display) \(ids)".lowercased()
        if combined.contains("argon") { return "argon" }
        if combined.range(of: "claude|gpt|\\b3p\\b", options: .regularExpression) != nil { return "claude" }
        if combined.contains("gemini") { return "gemini" }
        let slug = display.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "group-\(index)" : slug
    }

    private static func isFreeTier(_ account: Object) -> Bool {
        let tier = dict(account["tier"])
        let combined = "\(text(tier["id"])) \(text(tier["name"]))".lowercased()
        return combined.range(of: "\\bfree\\b|g1-free", options: .regularExpression) != nil
    }

    static func accountSupportsModel(_ account: Object, activeModel: String = "", depletedGroupKey: String = "") -> Bool {
        let norm = normalizeModelCapability(activeModel)
        let wantGroup = !depletedGroupKey.isEmpty ? depletedGroupKey.lowercased()
            : (norm.range(of: "claude|gpt", options: .regularExpression) != nil ? "claude" : (norm.contains("argon") ? "argon" : ""))
        let avail = (account["availableModels"] as? [String] ?? []).map(normalizeModelCapability).filter { !$0.isEmpty }
        if !norm.isEmpty, !avail.isEmpty {
            let matched = avail.contains { $0 == norm || $0.hasPrefix(norm + "-") || norm.hasPrefix($0 + "-") }
            if !matched { return false }
        }
        let groupKeys = Set(objects(account["groups"]).enumerated().map { quotaGroupKey($0.element, index: $0.offset) })
        if wantGroup == "claude" || norm.range(of: "claude|gpt", options: .regularExpression) != nil {
            if !groupKeys.isEmpty && !groupKeys.contains("claude") { return false }
            if isFreeTier(account) && !groupKeys.contains("claude") { return false }
        }
        if wantGroup == "argon" || norm.range(of: "\\bargon\\b", options: .regularExpression) != nil {
            if !groupKeys.isEmpty && !groupKeys.contains("argon") { return false }
            if isFreeTier(account) { return false }
        }
        if !norm.isEmpty, norm.range(of: "gemini-4-(?:neon|carbon)|claude-opus", options: .regularExpression) != nil, isFreeTier(account) {
            return false
        }
        return true
    }

    static func rankAutoSwitchCandidates(accounts: [Object], activeId: String, depletedGroupKey: String, now: Double, minFraction: Double = 0.05, activeModel: String = "") -> [Object] {
        struct Ranked { let account: Object; let score5h: Double; let scoreWeekly: Double; let activeWeeklyReady: Bool; let lastUsed: Double }
        let wantKey = depletedGroupKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var eligible: [Ranked] = []
        for account in accounts {
            let id = text(account["id"])
            if id.isEmpty || id == activeId || account["disabled"] as? Bool == true || account["hasCredential"] as? Bool == false { continue }
            if !accountSupportsModel(account, activeModel: activeModel, depletedGroupKey: wantKey) { continue }
            let syncedAt = account["syncedAtMs"] as? Double
            let groups = objects(account["groups"]).enumerated().map { (key: quotaGroupKey($0.element, index: $0.offset), buckets: objects($0.element["buckets"]).filter { $0["disabled"] as? Bool != true }) }
            let targetBuckets: [Object]
            if !wantKey.isEmpty, let match = groups.first(where: { $0.key == wantKey }) { targetBuckets = match.buckets }
            else if let first = groups.first { targetBuckets = first.buckets }
            else { targetBuckets = [] }

            func effective(_ bucket: Object) -> (fraction: Double?, resetMs: Double?, isReset: Bool) {
                guard let rawFrac = bucket["remainingFraction"] as? Double, rawFrac.isFinite else { return (nil, nil, false) }
                let clamped = min(1, max(0, rawFrac))
                let rawReset = (bucket["resetTimeMs"] as? Double).flatMap { $0.isFinite ? $0 : nil }
                let resetMs = (clamped >= 1 && text(bucket["description"]).isEmpty && bucket["description"] != nil) ? nil : rawReset
                let snapshotAfterReset = syncedAt != nil && resetMs != nil && syncedAt! >= resetMs!
                let isReset = !snapshotAfterReset && resetMs != nil && now >= resetMs! && clamped < 1
                return (isReset ? 1.0 : clamped, resetMs, isReset)
            }
            func isWeekly(_ bucket: Object) -> Bool { text(bucket["window"]) == "weekly" || text(bucket["bucketId"]).lowercased().contains("weekly") }

            let b5 = targetBuckets.first { !isWeekly($0) }.map(effective)
            let bw = targetBuckets.first { isWeekly($0) }.map(effective)
            if let f5 = b5?.fraction, f5 <= minFraction { continue }
            if let fw = bw?.fraction, fw <= minFraction { continue }
            let score5h = b5?.fraction ?? bw?.fraction ?? 0.5
            let scoreWeekly = bw?.fraction ?? 1.0
            let activeWeeklyReady: Bool = {
                guard let bw, let resetMs = bw.resetMs, resetMs > now, !bw.isReset,
                      let frac = bw.fraction, frac < 1.0, frac >= 0.15, score5h >= 0.15 else { return false }
                return true
            }()
            eligible.append(Ranked(account: account, score5h: score5h, scoreWeekly: scoreWeekly, activeWeeklyReady: activeWeeklyReady, lastUsed: number(account["lastUsedAtMs"])))
        }
        eligible.sort { a, b in
            if a.activeWeeklyReady != b.activeWeeklyReady { return a.activeWeeklyReady && !b.activeWeeklyReady }
            if a.score5h != b.score5h { return a.score5h > b.score5h }
            if a.scoreWeekly != b.scoreWeekly { return a.scoreWeekly > b.scoreWeekly }
            return a.lastUsed < b.lastUsed
        }
        return eligible.map(\.account)
    }

    func accounts(_ method: String, request: Object) async throws -> Object {
        guard settings.value["multiAccount"] as? Bool == true else {
            if method == "accounts.list" { return accountList() }
            throw HostError("Multi-account switching is disabled")
        }
        var list = objects(accountState["accounts"])
        let id = text(request["accountId"])
        switch method {
        case "accounts.list": return accountList()
        case "accounts.syncActive", "accounts.completeAdd":
            let snapshot = dict(request["snapshot"])
            let credential = try activeCredential(), email = try Keychain.identity(credential)
            let (credHash, refreshHash) = Keychain.credentialHashes(credential)
            let claimed = text(snapshot["email"]).isEmpty ? text(request["email"]) : text(snapshot["email"])
            guard claimed.lowercased() == email else { throw HostError("Client account and Keychain identity do not match") }
            if !refreshHash.isEmpty, list.contains(where: { text($0["email"]) != email && text($0["refreshHash"]) == refreshHash }) {
                throw HostError("Keychain credential refresh token collides with another saved account")
            }
            var switchMismatch = false
            var mismatchPayload: Object? = nil
            let pending = dict(accountState["pendingSwitch"])
            if !pending.isEmpty {
                let targetEmail = text(pending["targetEmail"]), targetID = text(pending["targetId"]), atMs = number(pending["atMs"])
                if !targetEmail.isEmpty && nowMs() - atMs < 15 * 60 * 1000 {
                    if targetEmail != email {
                        switchMismatch = true
                        if let tIdx = list.firstIndex(where: { text($0["id"]) == targetID }) {
                            list[tIdx]["hasCredential"] = false
                            list[tIdx]["invalidCredHash"] = list[tIdx]["credHash"] ?? ""
                            list[tIdx]["invalidRefreshHash"] = list[tIdx]["refreshHash"] ?? ""
                        }
                        mismatchPayload = ["expectedEmail": targetEmail, "actualEmail": email, "afterSwitch": true]
                    }
                    accountState.removeValue(forKey: "pendingSwitch")
                } else {
                    accountState.removeValue(forKey: "pendingSwitch")
                }
            }
            let index = list.firstIndex { text($0["email"]) == email }
            let accountID = index.map { text(list[$0]["id"]) } ?? UUID().uuidString.lowercased()
            try Keychain.writeVerified(credential, service: "agy-powertools-account", account: accountID, expectedEmail: email)
            var account = index.map { list[$0] } ?? ["id": accountID, "email": email, "alias": pendingAlias, "disabled": false]
            account.merge(snapshot) { _, new in new }
            let onboarding = readOnboardingState(for: email)
            let ts = nowMs()
            account["id"] = accountID; account["email"] = email; account["hasCredential"] = true
            account["credHash"] = credHash; account["refreshHash"] = refreshHash
            account["invalidCredHash"] = ""; account["invalidRefreshHash"] = ""
            account["syncedAtMs"] = ts; account["lastUsedAtMs"] = ts
            if onboarding.accepted || account["onboardingAccepted"] as? Bool == true { account["onboardingAccepted"] = true }
            if let tos = onboarding.isGcpTos { account["isGcpTos"] = tos }
            if let index { list[index] = account } else { list.append(account) }
            accountState["activeId"] = accountID
            accountState["accounts"] = list
            try persistAccounts()
            if method == "accounts.completeAdd" {
                let previousEmail = try preparedCredential.map(Keychain.identity)
                preparedCredential = nil; pendingAlias = ""
                if let previousEmail, previousEmail != email, let onRelaunch {
                    var req: Object = ["accountId": accountID, "expectedEmail": email, "expectedHash": credHash]
                    if account["onboardingAccepted"] as? Bool == true || !objects(account["groups"]).isEmpty {
                        var sync: Object = ["email": email]
                        if let tos = account["isGcpTos"] as? Bool { sync["isGcpTos"] = tos }
                        req["onboardingSync"] = sync
                    }
                    let relaunch = try await onRelaunch(req)
                    return accountList().merging(relaunch) { _, new in new }
                }
            }
            var extra: Object = ["ok": true, "canRecordQuota": !switchMismatch, "confirmedQuotaEmail": email]
            if switchMismatch {
                extra["switchMismatch"] = true
                if let mismatchPayload { extra["credentialMismatch"] = mismatchPayload }
            }
            return accountList().merging(extra) { _, new in new }
        case "accounts.prepareAdd":
            preparedCredential = try activeCredential()
            let email = try Keychain.identity(preparedCredential!)
            let (credHash, refreshHash) = Keychain.credentialHashes(preparedCredential!)
            let savedID = list.first(where: { text($0["email"]) == email }).map { text($0["id"]) } ?? UUID().uuidString.lowercased()
            try Keychain.writeVerified(preparedCredential!, service: "agy-powertools-account", account: savedID, expectedEmail: email)
            if let idx = list.firstIndex(where: { text($0["id"]) == savedID }) {
                list[idx]["credHash"] = credHash; list[idx]["refreshHash"] = refreshHash; list[idx]["hasCredential"] = true
            } else {
                list.append(["id": savedID, "email": email, "alias": "", "hasCredential": true, "disabled": false, "credHash": credHash, "refreshHash": refreshHash])
            }
            accountState["accounts"] = list; accountState["activeId"] = savedID
            try persistAccounts()
            pendingAlias = text(request["pendingAlias"])
            return ["ok": true, "prepared": true, "prevEmail": email, "prevCredHash": credHash, "prevRefreshHash": refreshHash]
        case "accounts.autoSwitchCandidate":
            let cooldown = max(0.0, 120000 - (nowMs() - switchAt))
            guard cooldown == 0 else { return ["candidate": null, "candidates": [], "cooldownRemainingMs": cooldown] }
            let ranked = Self.rankAutoSwitchCandidates(
                accounts: list,
                activeId: text(accountState["activeId"]),
                depletedGroupKey: text(request["depletedGroupKey"]),
                now: nowMs(),
                activeModel: text(request["activeModel"])
            ).map(publicAccount)
            return ["candidate": ranked.first as Any? ?? null, "candidates": ranked, "cooldownRemainingMs": 0]
        case "accounts.switch":
            guard let targetIdx = list.firstIndex(where: { text($0["id"]) == id }) else { throw HostError("Target account not found") }
            var target = list[targetIdx]
            guard target["disabled"] as? Bool != true,
                  let credential = try Keychain.read(service: "agy-powertools-account", account: id) else { throw HostError("Target account credential unavailable") }
            let (targetHash, targetRefresh) = Keychain.credentialHashes(credential)
            guard try Keychain.identity(credential) == text(target["email"]) else { throw HostError("Target credential identity mismatch") }
            if !text(target["invalidCredHash"]).isEmpty && targetHash == text(target["invalidCredHash"]) ||
               !text(target["invalidRefreshHash"]).isEmpty && !targetRefresh.isEmpty && targetRefresh == text(target["invalidRefreshHash"]) {
                throw HostError("Target account credential was previously invalidated; please re-login")
            }
            let current = try activeCredential()
            let currentEmail = try Keychain.identity(current)
            let (curHash, curRefresh) = Keychain.credentialHashes(current)
            guard let curIdx = list.firstIndex(where: { text($0["email"]) == currentEmail }) else { throw HostError("Save the current account before switching") }
            try Keychain.writeVerified(current, service: "agy-powertools-account", account: text(list[curIdx]["id"]), expectedEmail: currentEmail)
            list[curIdx]["credHash"] = curHash; list[curIdx]["refreshHash"] = curRefresh
            // Restore only after the client exits, so its credential writers cannot overwrite the switch.
            guard let onRelaunch else { throw HostError("Relaunch service unavailable") }
            let ts = nowMs()
            switchAt = ts
            target["credHash"] = targetHash; target["refreshHash"] = targetRefresh; target["lastUsedAtMs"] = ts
            list[targetIdx] = target
            accountState["accounts"] = list
            accountState["lastAutoSwitchAtMs"] = switchAt
            accountState["pendingSwitch"] = ["switchId": UUID().uuidString.lowercased(), "targetId": id, "targetEmail": text(target["email"]), "atMs": ts]
            try persistAccounts()
            var req: Object = ["accountId": id, "expectedEmail": text(target["email"]), "expectedHash": targetHash]
            if target["onboardingAccepted"] as? Bool == true || target["syncedAtMs"] != nil || !objects(target["groups"]).isEmpty {
                var sync: Object = ["email": text(target["email"])]
                if let tos = target["isGcpTos"] as? Bool { sync["isGcpTos"] = tos }
                req["onboardingSync"] = sync
            }
            return try await onRelaunch(req).merging(["account": publicAccount(target)]) { _, new in new }
        case "accounts.rename", "accounts.setDisabled", "accounts.remove":
            guard let index = list.firstIndex(where: { text($0["id"]) == id }) else { throw HostError("Unknown account") }
            if method == "accounts.rename" { list[index]["alias"] = String(text(request["alias"]).prefix(80)) }
            if method == "accounts.setDisabled" { list[index]["disabled"] = request["disabled"] as? Bool == true }
            if method == "accounts.remove" {
                guard id != text(accountState["activeId"]) else { throw HostError("Cannot remove the active account") }
                try Keychain.remove(service: "agy-powertools-account", account: id)
                list.remove(at: index)
            }
        case "accounts.reorder":
            let ids = request["orderedIds"] as? [String] ?? request["orderedAccountIds"] as? [String] ?? []
            guard ids.count == list.count, Set(ids) == Set(list.map { text($0["id"]) }) else { throw HostError("Invalid account order") }
            list = ids.compactMap { id in list.first { text($0["id"]) == id } }
        case "accounts.refreshCredentials":
            var checked = 0, valid = 0
            for index in list.indices where id.isEmpty || text(list[index]["id"]) == id {
                checked += 1
                let accountID = text(list[index]["id"])
                let saved = try Keychain.read(service: "agy-powertools-account", account: accountID)
                var correct = try saved.map(Keychain.identity) == text(list[index]["email"])
                if correct, let saved {
                    let (ch, rh) = Keychain.credentialHashes(saved)
                    if (!text(list[index]["invalidCredHash"]).isEmpty && ch == text(list[index]["invalidCredHash"])) ||
                       (!text(list[index]["invalidRefreshHash"]).isEmpty && !rh.isEmpty && rh == text(list[index]["invalidRefreshHash"])) {
                        correct = false
                    }
                }
                list[index]["hasCredential"] = correct
                if correct { valid += 1 }
            }
            accountState["accounts"] = list; try persistAccounts()
            let selected = list.first(where: { text($0["id"]) == id }).map(publicAccount)
            return accountList().merging(["ok": true, "checked": checked, "valid": valid, "invalid": checked - valid,
                                          "account": selected as Any? ?? null]) { _, new in new }
        case "accounts.refreshLocalQuotas":
            let ts = nowMs(), activeID = text(accountState["activeId"])
            if !id.isEmpty && !list.contains(where: { text($0["id"]) == id }) { throw HostError("Unknown account") }
            var updatedBuckets = 0
            for idx in list.indices where id.isEmpty || text(list[idx]["id"]) == id {
                if text(list[idx]["id"]) == activeID { continue }
                let syncedAt = list[idx]["syncedAtMs"] as? Double
                var groups = objects(list[idx]["groups"])
                for gIdx in groups.indices {
                    var buckets = objects(groups[gIdx]["buckets"])
                    for bIdx in buckets.indices {
                        guard let resetMs = buckets[bIdx]["resetTimeMs"] as? Double, resetMs.isFinite,
                              let frac = buckets[bIdx]["remainingFraction"] as? Double, frac.isFinite, frac < 1.0 else { continue }
                        let snapshotAfterReset = syncedAt != nil && syncedAt! >= resetMs
                        if !snapshotAfterReset && ts >= resetMs {
                            buckets[bIdx]["remainingFraction"] = 1.0
                            updatedBuckets += 1
                        }
                    }
                    groups[gIdx]["buckets"] = buckets
                }
                list[idx]["groups"] = groups
            }
            accountState["accounts"] = list; try persistAccounts()
            return accountList().merging(["ok": true, "updatedBuckets": updatedBuckets]) { _, new in new }
        default: throw HostError("Unsupported account operation")
        }
        accountState["accounts"] = list
        try persistAccounts()
        return accountList().merging(["ok": true]) { _, new in new }
    }

    func fileURL(_ raw: String) throws -> URL {
        let withoutAnchor = raw.replacingOccurrences(of: "#L?[0-9]+(?::[0-9]+)?$", with: "", options: .regularExpression)
        let url: URL
        if withoutAnchor.hasPrefix("file:") {
            guard let parsed = URL(string: withoutAnchor), parsed.host == nil || parsed.host == "" || parsed.host == "localhost" else { throw HostError("Only local files are supported") }
            url = parsed
        } else {
            guard withoutAnchor.hasPrefix("/") else { throw HostError("Expected an absolute local file path") }
            url = URL(fileURLWithPath: withoutAnchor)
        }
        let resolved = url.resolvingSymlinksInPath()
        guard fileManager.fileExists(atPath: resolved.path) else { throw HostError("File does not exist") }
        return resolved
    }

    func file(_ method: String, request: Object) async throws -> Object {
        guard settings.value["fileContextMenu"] as? Bool == true else { throw HostError("File actions are disabled") }
        if method == "file.openWithList" {
            return ["ok": true, "apps": try openWithApps()]
        }
        let url = try fileURL(text(request["uri"]))
        switch method {
        case "file.path": return ["ok": true, "path": url.path]
        case "file.reveal": NSWorkspace.shared.activateFileViewerSelecting([url])
        case "file.copy":
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects([url as NSURL]) else { throw HostError("Cannot copy file to clipboard") }
        case "file.open": guard NSWorkspace.shared.open(url) else { throw HostError("Cannot open file") }
        case "file.openWith":
            let id = text(request["appId"])
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { throw HostError("Application is no longer installed") }
            let config = NSWorkspace.OpenConfiguration()
            if let line = request["line"] as? Int, line > 0 {
                if id.localizedCaseInsensitiveContains("code") || id.localizedCaseInsensitiveContains("cursor") {
                    config.arguments = ["--goto", "\(url.path):\(line):\(max(1, integer(request["column"])))"]
                } else if id.localizedCaseInsensitiveContains("sublime") { config.arguments = ["\(url.path):\(line):\(max(1, integer(request["column"])))"] }
            }
            try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config)
        case "file.attach":
            let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let common: Object = ["ok": true, "uri": url.absoluteString, "path": url.path, "name": url.lastPathComponent, "isDirectory": isDirectory]
            let mimes = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "pdf": "application/pdf"]
            guard !isDirectory, size <= 20 * 1024 * 1024, let mime = mimes[url.pathExtension.lowercased()] else {
                return common.merging(["mode": "mention", "kind": isDirectory ? "directory" : "file", "size": size]) { _, new in new }
            }
            return common.merging(["mode": "media", "kind": "file", "size": size, "base64": try Data(contentsOf: url).base64EncodedString(), "mimeType": mime]) { _, new in new }
        default: throw HostError("Unsupported file operation")
        }
        return ["ok": true, "path": url.path]
    }

    private func openWithApps() throws -> [Object] {
        var result: [Object] = [], seen = Set<String>()
        for root in [URL(fileURLWithPath: "/Applications"), paths.home.appendingPathComponent("Applications"), URL(fileURLWithPath: "/System/Applications")] {
            guard fileManager.fileExists(atPath: root.path) else { continue }
            for url in try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where url.pathExtension == "app" {
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, seen.insert(id).inserted else { continue }
                result.append(["id": id, "label": text(bundle.infoDictionary?["CFBundleDisplayName"]).isEmpty ? url.deletingPathExtension().lastPathComponent : text(bundle.infoDictionary?["CFBundleDisplayName"]), "kind": "app"])
            }
        }
        return result.sorted { text($0["label"]) < text($1["label"]) }
    }

    func networkSession(proxy: String? = nil) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        let raw = proxy ?? (settings.value["proxyEnabled"] as? Bool == true ? text(settings.value["proxyUrl"]) : "")
        if !raw.isEmpty { config.connectionProxyDictionary = try ProxyConfiguration(url: raw).dictionary }
        return URLSession(configuration: config)
    }

    func testProxy(_ raw: String) async -> Object {
        do {
            _ = try ProxyConfiguration(url: raw)
            let session = try networkSession(proxy: raw)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: URL(string: "https://daily-cloudcode-pa.googleapis.com/")!)
            request.httpMethod = "HEAD"
            let start = nowMs(), (_, reply) = try await session.data(for: request)
            let latency = nowMs() - start
            guard let response = reply as? HTTPURLResponse else { throw HostError("No HTTP response") }
            if response.statusCode == 407 {
                return ["ok": false, "reachable": true, "tunnelOk": false, "verified": false, "authRequired": true, "needsAuth": true,
                        "latencyMs": latency, "status": 407, "error": "Proxy authentication required"]
            }
            return ["ok": true, "reachable": true, "tunnelOk": true, "verified": true, "authRequired": false, "needsAuth": false,
                    "latencyMs": latency, "status": response.statusCode]
        } catch {
            let msg = error.localizedDescription
            let isAuth = msg.localizedCaseInsensitiveContains("407") || msg.localizedCaseInsensitiveContains("authentication")
            return ["ok": false, "reachable": isAuth, "tunnelOk": false, "verified": false, "authRequired": isAuth, "needsAuth": isAuth, "error": msg]
        }
    }

    static func parseScutilProxies(_ output: String) -> [String] {
        var values: [String: String] = [:]
        for line in output.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        var found: [String] = []
        for (prefix, scheme) in [("HTTPS", "http"), ("HTTP", "http"), ("SOCKS", "socks5")] where values[prefix + "Enable"] == "1" {
            if let host = values[prefix + "Proxy"], let port = values[prefix + "Port"], !host.isEmpty, !port.isEmpty {
                let candidate = "\(scheme)://\(host):\(port)"
                if (try? ProxyConfiguration(url: candidate)) != nil { found.append(candidate) }
            }
        }
        return found
    }

    func detectProxies() async throws -> Object {
        var ordered: [(url: String, source: String)] = []
        var seen = Set<String>()
        func add(_ raw: String, source: String) {
            guard (try? ProxyConfiguration(url: raw)) != nil, seen.insert(raw).inserted else { return }
            ordered.append((raw, source))
        }
        if let system = try? run("/usr/sbin/scutil", ["--proxy"]) {
            for item in Self.parseScutilProxies(system) { add(item, source: "system") }
        }
        for key in ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy"] {
            if let raw = ProcessInfo.processInfo.environment[key] { add(raw, source: "env") }
        }
        for port in [7897, 7890, 10808, 10809, 1080, 20171] { add("http://127.0.0.1:\(port)", source: "local") }
        var detected: [Object] = []
        // A bounded group avoids one timeout per candidate delaying the settings UI indefinitely.
        await withTaskGroup(of: Object.self) { group in
            for item in ordered.prefix(16) {
                group.addTask { @MainActor in
                    var result = await self.testProxy(item.url)
                    if let parts = URLComponents(string: item.url) {
                        result["protocol"] = parts.scheme ?? "http"; result["host"] = parts.host ?? ""
                        result["port"] = parts.port ?? (parts.scheme?.hasPrefix("socks") == true ? 1080 : 80)
                    }
                    result["source"] = item.source
                    result["url"] = item.url
                    return result
                }
            }
            for await item in group where item["ok"] as? Bool == true || item["authRequired"] as? Bool == true {
                detected.append(item)
            }
        }
        detected.sort { a, b in
            let aOk = a["ok"] as? Bool == true, bOk = b["ok"] as? Bool == true
            if aOk != bOk { return aOk && !bOk }
            return number(a["latencyMs"]) < number(b["latencyMs"])
        }
        let selected = detected.first { $0["ok"] as? Bool == true }
        return ["ok": true, "candidates": detected, "selected": selected as Any? ?? null]
    }

    func proxyStatus() -> Object {
        let enabled = settings.value["proxyEnabled"] as? Bool == true, raw = text(settings.value["proxyUrl"])
        let configured = enabled && !raw.isEmpty
        let applied = ProcessInfo.processInfo.environment["AGY_POWERTOOLS_PROXY_SPEC"] == proxyKey()
        var display = URLComponents(string: raw); display?.user = nil; display?.password = nil
        return ["configured": configured, "active": configured && applied, "enabled": enabled, "mismatch": configured && !applied,
                "reason": !configured ? "disabled" : applied ? "active" : "not-applied", "managedByPowertools": applied,
                "displayUrl": display?.string ?? "", "configuredDisplayUrl": display?.string ?? "", "configuredUrl": raw,
                "canRelaunch": true, "forceHttp1": settings.value["proxyForceHttp1"] as? Bool == true]
    }
    func proxyKey() -> String { "\(text(settings.value["proxyUrl"]))|\(text(settings.value["proxyBypass"]))|\(settings.value["proxyForceHttp1"] as? Bool == true ? "h1" : "auto")" }
}
