import Foundation

struct PricingRate {
    let model: String
    let input: Double
    let cache: Double
    let output: Double
    let until: String?
    let nextInput: Double?
    let nextCache: Double?
    let nextOutput: Double?
}

enum NativePricing {
    static let rates: [PricingRate] = [
        PricingRate(model: "gemini-4-carbon", input: 2, cache: 0.1, output: 10, until: "2026-12-01", nextInput: 4, nextCache: 0.2, nextOutput: 20),
        PricingRate(model: "gemini-4-argon", input: 2, cache: 0.1, output: 10, until: "2026-12-01", nextInput: 4, nextCache: 0.2, nextOutput: 20),
        PricingRate(model: "gemini-4-neon", input: 3, cache: 0.15, output: 15, until: nil, nextInput: nil, nextCache: nil, nextOutput: nil),
        PricingRate(model: "gemini-4-hydrogen", input: 1.5, cache: 0.075, output: 7.5, until: nil, nextInput: nil, nextCache: nil, nextOutput: nil),
        PricingRate(model: "claude-opus-5-5", input: 4, cache: 0.2, output: 20, until: nil, nextInput: nil, nextCache: nil, nextOutput: nil),
        PricingRate(model: "claude-sonnet-5-5", input: 2, cache: 0.1, output: 10, until: nil, nextInput: nil, nextCache: nil, nextOutput: nil),
    ]

    static func modelKey(_ label: String) -> String {
        label.lowercased()
            .replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
            .replacingOccurrences(of: "(claude-(?:opus|sonnet|haiku)-\\d+)\\.(\\d+)", with: "$1-$2", options: .regularExpression)
    }

    static func pricingKey(model: String, role: String) -> String {
        let raw = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.range(of: "orchestrator", options: .caseInsensitive) != nil {
            if role == "execution" && raw.range(of: "^orchestrator\\b", options: [.regularExpression, .caseInsensitive]) != nil {
                return "gemini-4-hydrogen"
            }
            if let regex = try? NSRegularExpression(pattern: "claude[\\s-]*(opus|sonnet|haiku)[\\s-]*(\\d+)[.-](\\d+)", options: .caseInsensitive),
               let m = regex.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
                let ns = raw as NSString
                return "claude-\(ns.substring(with: m.range(at: 1)).lowercased())-\(ns.substring(with: m.range(at: 2)))-\(ns.substring(with: m.range(at: 3)))"
            }
            if let regex = try? NSRegularExpression(pattern: "gemini[\\s-]*(\\d+(?:\\.\\d+)?)[\\s-]*flash", options: .caseInsensitive),
               let m = regex.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
                return "gemini-\((raw as NSString).substring(with: m.range(at: 1)))-flash"
            }
            let lower = raw.lowercased()
            if lower.contains("hydrogen") { return "gemini-4-hydrogen" }
            if lower.contains("neon") { return "gemini-4-neon" }
            if lower.contains("argon") { return "gemini-4-argon" }
            if lower.contains("carbon") { return "gemini-4-carbon" }
            return role == "execution" ? "gemini-4-hydrogen" : "gemini-4-carbon"
        }
        return modelKey(raw)
    }

    private static let dayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    static func estimateCost(_ request: Object, pricingMode: String) -> Double? {
        let key = pricingKey(model: text(request["model"]), role: text(request["role"]))
        guard let rate = rates.first(where: { key == $0.model || key.hasPrefix($0.model + "-") }) else { return nil }
        let ts = number(request["timestampMs"])
        let day = dayFormatter.string(from: ts > 0 ? Date(timeIntervalSince1970: ts / 1000) : Date())
        let useNext: Bool
        if let until = rate.until, rate.nextInput != nil {
            useNext = pricingMode == "standard" || day >= until
        } else {
            useNext = false
        }
        let inPrice = useNext ? (rate.nextInput ?? rate.input) : rate.input
        let cachePrice = useNext ? (rate.nextCache ?? rate.cache) : rate.cache
        let outPrice = useNext ? (rate.nextOutput ?? rate.output) : rate.output
        let cost = (number(request["inputTokens"]) * inPrice +
                    number(request["cacheReadTokens"]) * cachePrice +
                    number(request["outputTokens"]) * outPrice) / 1_000_000.0
        return cost.isFinite ? cost : nil
    }
}

final class QuotaTracker {
    private static let fiveHoursMs: Double = 5 * 60 * 60 * 1000
    private static let sevenDaysMs: Double = 7 * 24 * 60 * 60 * 1000
    private static let maxTimelineEntries = 256

    private struct TimelineEntry { let email: String; let sinceMs: Double }
    private struct Checkpoint {
        let atMs: Double
        let fraction: Double
        var observedCost: Double
        var observedTokens: Double
        var observedRequests: Int
        let pricingMode: String
    }
    private struct SampleRecord {
        let id: String
        let resetTimeMs: Double
        let active: Bool
        let lastAt: Double
        let checkpoints: [Checkpoint]
    }

    private let samplesURL: URL
    private let timelineURL: URL
    private var history: [SampleRecord] = []
    private var timeline: [TimelineEntry] = []

    init(paths: Paths) {
        samplesURL = paths.data.appendingPathComponent("native-quota-samples.json")
        timelineURL = paths.data.appendingPathComponent("native-account-timeline.json")
        load(legacyURL: paths.data.appendingPathComponent("native-quota.json"))
    }

    private func load(legacyURL: URL) {
        if let data = try? Data(contentsOf: samplesURL),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Object] {
            for item in arr {
                let id = text(item["id"]), reset = number(item["resetTimeMs"])
                guard !id.isEmpty, reset > 0 else { continue }
                let cps: [Checkpoint] = objects(item["checkpoints"]).compactMap { cp in
                    guard let at = cp["atMs"] as? Double, let frac = cp["fraction"] as? Double,
                          let cost = cp["observedCost"] as? Double, let tok = cp["observedTokens"] as? Double else { return nil }
                    let mode = text(cp["pricingMode"]).isEmpty ? "promo" : text(cp["pricingMode"])
                    return Checkpoint(atMs: at, fraction: frac, observedCost: cost, observedTokens: tok, observedRequests: integer(cp["observedRequests"]), pricingMode: mode)
                }
                history.append(SampleRecord(id: id, resetTimeMs: reset, active: item["active"] as? Bool != false, lastAt: number(item["lastAt"]), checkpoints: cps))
            }
        }
        if let data = try? Data(contentsOf: timelineURL),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Object] {
            let sorted = arr.compactMap { item -> TimelineEntry? in
                let email = Self.normalizeEmail(text(item["email"])), since = number(item["sinceMs"])
                guard !email.isEmpty, since >= 0 else { return nil }
                return TimelineEntry(email: email, sinceMs: since)
            }.sorted { $0.sinceMs < $1.sinceMs }
            for entry in sorted where timeline.last?.email != entry.email { timeline.append(entry) }
            if timeline.count > Self.maxTimelineEntries { timeline = Array(timeline.suffix(Self.maxTimelineEntries)) }
        } else if fileManager.fileExists(atPath: legacyURL.path), let legacy = try? readObject(legacyURL) {
            let sorted = objects(legacy["accounts"]).compactMap { item -> TimelineEntry? in
                let email = Self.normalizeEmail(text(item["email"])), at = number(item["at"])
                guard !email.isEmpty, at >= 0 else { return nil }
                return TimelineEntry(email: email, sinceMs: at)
            }.sorted { $0.sinceMs < $1.sinceMs }
            for entry in sorted where timeline.last?.email != entry.email { timeline.append(entry) }
        }
    }

    private func saveArray(_ value: [Object], to url: URL) {
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
            guard fileManager.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
            defer { try? fileManager.removeItem(at: tmp) }
            _ = rename(tmp.path, url.path)
        } catch { log("Failed writing \(url.lastPathComponent): \(error.localizedDescription)") }
    }

    private func saveTimeline() {
        saveArray(timeline.map { ["email": $0.email, "sinceMs": $0.sinceMs] }, to: timelineURL)
    }

    private func saveHistory() {
        let rows: [Object] = history.map { rec in
            [
                "id": rec.id,
                "resetTimeMs": rec.resetTimeMs,
                "active": rec.active,
                "lastAt": rec.lastAt,
                "checkpoints": rec.checkpoints.map { cp in
                    ["atMs": cp.atMs, "fraction": cp.fraction, "observedCost": cp.observedCost,
                     "observedTokens": cp.observedTokens, "observedRequests": cp.observedRequests, "pricingMode": cp.pricingMode] as Object
                }
            ]
        }
        saveArray(rows, to: samplesURL)
    }

    static func normalizeEmail(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func quotaBucketPoolKey(groupName: String, bucketId: String) -> String {
        let combined = "\(groupName) \(bucketId)".lowercased()
        if combined.contains("argon") { return "argon" }
        if combined.range(of: "claude|gpt|\\b3p\\b", options: .regularExpression) != nil { return "claude" }
        if combined.contains("gemini") { return "gemini" }
        return ""
    }

    static func requestQuotaPoolKey(model: String, hasArgonPool: Bool) -> String {
        let lower = model.lowercased()
        if lower.contains("claude") || lower.contains("gpt") { return "claude" }
        if hasArgonPool && lower.contains("argon") { return "argon" }
        if lower.contains("gemini") || lower.contains("orchestrator") { return "gemini" }
        return ""
    }

    func recordAccount(_ email: String, now: Double = nowMs(), knownAccountCount: Int = 0) {
        let normalized = Self.normalizeEmail(email)
        guard !normalized.isEmpty else { return }
        if timeline.isEmpty {
            timeline.append(TimelineEntry(email: normalized, sinceMs: knownAccountCount > 1 ? now : 0))
            saveTimeline()
            return
        }
        guard let last = timeline.last, last.email != normalized else { return }
        let since = now > last.sinceMs ? now : last.sinceMs + 1
        timeline.append(TimelineEntry(email: normalized, sinceMs: since))
        if timeline.count > Self.maxTimelineEntries { timeline = Array(timeline.suffix(Self.maxTimelineEntries)) }
        saveTimeline()
    }

    func emailAt(_ timestampMs: Double) -> String {
        guard timestampMs.isFinite, !timeline.isEmpty else { return "" }
        for entry in timeline.reversed() where timestampMs >= entry.sinceMs { return entry.email }
        return ""
    }

    func observe(groups: [Object], requests: [Object], now: Double = nowMs(), accountKey: String = "", pricingMode: String = "promo", knownAccountCount: Int = 0) throws -> Object {
        guard groups.count <= 10 else { throw HostError("Invalid quota groups payload") }
        let scope = Self.normalizeEmail(accountKey)
        if !scope.isEmpty { recordAccount(scope, now: now, knownAccountCount: knownAccountCount) }
        let distinctEmails = Set(timeline.map(\.email))
        let hasExplicitEmails = requests.contains { !Self.normalizeEmail(text($0["accountEmail"])).isEmpty }
        let isolateByAccount = !scope.isEmpty && (distinctEmails.count > 1 || hasExplicitEmails || (timeline.first?.sinceMs ?? 0) > 0)
        let mode = pricingMode == "standard" ? "standard" : "promo"
        let hasArgonPool = groups.contains { g in
            objects(g["buckets"]).contains { b in
                b["disabled"] as? Bool != true && Self.quotaBucketPoolKey(groupName: text(g["displayName"]), bucketId: text(b["bucketId"])) == "argon"
            }
        }

        var estimates: [Object] = []
        for group in groups {
            let groupName = text(group["displayName"])
            for bucket in objects(group["buckets"]) {
                let id = text(bucket["bucketId"])
                guard !id.isEmpty, let fraction = bucket["remainingFraction"] as? Double, fraction.isFinite, (0...1).contains(fraction) else { continue }
                let historyID = scope.isEmpty ? id : "\(scope)::\(id)"
                let resetTimeMs = (bucket["resetTimeMs"] as? Double).flatMap { $0.isFinite ? $0 : nil }
                let poolKey = Self.quotaBucketPoolKey(groupName: groupName, bucketId: id)
                let isWeekly = text(bucket["window"]) == "weekly" || id.lowercased().contains("weekly")
                let windowMs = isWeekly ? Self.sevenDaysMs : Self.fiveHoursMs
                var cycleStartMs = (resetTimeMs ?? now) - windowMs

                if let resetTimeMs, fraction < 1 {
                    if let previous = history.filter({ $0.id == historyID && $0.active && $0.resetTimeMs != resetTimeMs && $0.resetTimeMs > cycleStartMs && $0.resetTimeMs < resetTimeMs })
                        .max(by: { $0.resetTimeMs < $1.resetTimeMs }) {
                        let boundary = previous.lastAt > 0 ? min(previous.resetTimeMs, previous.lastAt) : previous.resetTimeMs
                        if boundary > cycleStartMs { cycleStartMs = boundary }
                    }
                }

                let delta = 1.0 - fraction
                var observedCost = 0.0, observedTokens = 0.0, count = 0
                var cycleEntries: [(billedAt: Double, cost: Double, tokens: Double)] = []
                if delta > 0 && !poolKey.isEmpty {
                    for req in requests {
                        guard Self.requestQuotaPoolKey(model: text(req["model"]), hasArgonPool: hasArgonPool) == poolKey else { continue }
                        guard let ts = req["timestampMs"] as? Double, ts.isFinite else { continue }
                        let dur = (req["durationMs"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
                        let billedAt = ts + dur
                        guard billedAt > cycleStartMs && billedAt <= now else { continue }
                        if isolateByAccount {
                            let reqEmail = Self.normalizeEmail(text(req["accountEmail"])).isEmpty ? emailAt(billedAt) : Self.normalizeEmail(text(req["accountEmail"]))
                            guard reqEmail == scope else { continue }
                        }
                        guard let cost = NativePricing.estimateCost(req, pricingMode: mode) else { continue }
                        let tokens = number(req["inputTokens"]) + number(req["cacheReadTokens"]) + number(req["outputTokens"])
                        cycleEntries.append((billedAt, cost, tokens))
                        observedCost += cost; observedTokens += tokens; count += 1
                    }
                }

                func measureUntil(_ limitMs: Double) -> (cost: Double, tokens: Double, count: Int) {
                    var c = 0.0, t = 0.0, n = 0
                    for e in cycleEntries where e.billedAt <= limitMs { c += e.cost; t += e.tokens; n += 1 }
                    return (c, t, n)
                }

                var activeCheckpoints: [Checkpoint] = []
                if let resetTimeMs, fraction < 1 {
                    let currentIdx = history.firstIndex { $0.id == historyID && $0.resetTimeMs == resetTimeMs }
                    let existing = currentIdx.map { history[$0] }
                    let prevCps: [Checkpoint] = (existing?.checkpoints ?? []).filter { $0.pricingMode == mode }.map { cp in
                        let rec = measureUntil(cp.atMs)
                        let recovered = rec.tokens >= cp.observedTokens && (
                            rec.count > cp.observedRequests ||
                            (rec.count == cp.observedRequests && abs(rec.cost - cp.observedCost) > 1e-9)
                        )
                        return recovered ? Checkpoint(atMs: cp.atMs, fraction: cp.fraction, observedCost: rec.cost, observedTokens: rec.tokens, observedRequests: rec.count, pricingMode: cp.pricingMode) : cp
                    }
                    var nextCps = prevCps
                    let currentCp = Checkpoint(atMs: now, fraction: fraction, observedCost: observedCost, observedTokens: observedTokens, observedRequests: count, pricingMode: mode)
                    if let last = nextCps.last {
                        if count > 0 && count >= last.observedRequests && observedTokens >= last.observedTokens &&
                            (abs(last.fraction - fraction) >= 0.005 || (fraction < last.fraction && count > last.observedRequests)) {
                            nextCps.append(currentCp)
                        }
                    } else {
                        nextCps.append(currentCp)
                    }
                    activeCheckpoints = Array(nextCps.suffix(16))
                    let record = SampleRecord(id: historyID, resetTimeMs: resetTimeMs, active: true, lastAt: now, checkpoints: activeCheckpoints)
                    if let currentIdx { history[currentIdx] = record } else { history.append(record) }
                }

                var estimateUsd: Double? = nil, estimateTokens: Double? = nil
                var effectiveRequests = count, effectiveCost = observedCost
                if delta > 0 {
                    var points = activeCheckpoints
                    let needsAppend: Bool = {
                        guard let last = points.last else { return true }
                        return last.atMs < now || last.fraction != fraction || last.observedRequests != count || last.observedTokens != observedTokens
                    }()
                    if needsAppend {
                        points.append(Checkpoint(atMs: now, fraction: fraction, observedCost: observedCost, observedTokens: observedTokens, observedRequests: count, pricingMode: mode))
                    }
                    var hasRemoteGap = !points.isEmpty && points[0].fraction <= 0.95 && points[0].observedRequests == 0
                    var historyRegressed = false
                    if !hasRemoteGap && points.count > 1 {
                        for i in 1..<points.count {
                            let dFrac = points[i - 1].fraction - points[i].fraction
                            let dReqs = points[i].observedRequests - points[i - 1].observedRequests
                            let dtMs = points[i].atMs - points[i - 1].atMs
                            if dReqs < 0 || points[i].observedTokens < points[i - 1].observedTokens {
                                historyRegressed = true; break
                            }
                            if dFrac >= 0.02 && dReqs == 0 && dtMs >= 60_000 {
                                hasRemoteGap = true; break
                            }
                        }
                    }
                    if hasRemoteGap || historyRegressed {
                        var segDelta = 0.0, segCost = 0.0, segTokens = 0.0, segReqs = 0
                        if historyRegressed, let first = points.first, first.observedRequests > 0 {
                            segDelta = 1.0 - first.fraction
                            segCost = first.observedCost
                            segTokens = first.observedTokens
                            segReqs = first.observedRequests
                        }
                        if points.count > 1 {
                            for i in 1..<points.count {
                                let prev = points[i - 1], cur = points[i]
                                let dFrac = prev.fraction - cur.fraction
                                let dCost = cur.observedCost - prev.observedCost
                                let dTok = cur.observedTokens - prev.observedTokens
                                let dReqs = cur.observedRequests - prev.observedRequests
                                if dFrac > 0 && dReqs > 0 && dCost > 0 && dTok >= 0 {
                                    segDelta += dFrac; segCost += dCost; segTokens += max(0, dTok); segReqs += dReqs
                                }
                            }
                        }
                        effectiveRequests = segReqs; effectiveCost = segCost
                        if segDelta >= 0.01 && segReqs >= 3 && segCost > 0 {
                            estimateUsd = segCost / segDelta
                            estimateTokens = segTokens / segDelta
                        }
                    } else if delta >= 0.01 && count >= 3 && observedCost > 0 {
                        estimateUsd = observedCost / delta
                        estimateTokens = observedTokens / delta
                    }
                }

                let confidence = estimateUsd == nil ? "unknown" : (delta >= 0.05 && effectiveRequests >= 8 ? "medium" : "low")
                estimates.append([
                    "bucketId": id,
                    "cycleStartMs": cycleStartMs,
                    "resetTimeMs": resetTimeMs as Any? ?? null,
                    "estimateUsd": estimateUsd as Any? ?? null,
                    "estimateTokens": estimateTokens as Any? ?? null,
                    "remainingTokens": estimateTokens.map { $0 * fraction } as Any? ?? null,
                    "remainingUsd": estimateUsd.map { $0 * fraction } as Any? ?? null,
                    "confidence": confidence,
                    "observedRequests": effectiveRequests,
                    "observedCostUsd": effectiveCost,
                ])
            }
        }
        history = Array(history.filter { $0.resetTimeMs > now - Self.sevenDaysMs }.suffix(96))
        saveHistory()
        return ["estimates": estimates]
    }

    func samples(accountKey: String = "", now: Double = nowMs()) -> [Object] {
        let scope = Self.normalizeEmail(accountKey)
        let active = history.filter { $0.active && $0.resetTimeMs > now - Self.sevenDaysMs }
        let hasScoped = active.contains { $0.id.contains("::") }
        let scoped = scope.isEmpty ? [] : active.filter { $0.id.hasPrefix("\(scope)::") }
        let chosen = !scoped.isEmpty ? scoped : ((scope.isEmpty || !hasScoped) ? active.filter { !$0.id.contains("::") } : [])
        var latest: [String: SampleRecord] = [:]
        for entry in chosen {
            let bucketID: String
            if let range = entry.id.range(of: "::") { bucketID = String(entry.id[range.upperBound...]) }
            else { bucketID = entry.id }
            guard !bucketID.isEmpty else { continue }
            if let prev = latest[bucketID] {
                if entry.lastAt > prev.lastAt || (entry.lastAt == prev.lastAt && entry.resetTimeMs > prev.resetTimeMs) {
                    latest[bucketID] = entry
                }
            } else {
                latest[bucketID] = entry
            }
        }
        return latest.map { bucketID, entry in
            ["bucketId": bucketID, "resetTimeMs": entry.resetTimeMs, "lastAt": entry.lastAt > 0 ? entry.lastAt as Any : null]
        }
    }
}
