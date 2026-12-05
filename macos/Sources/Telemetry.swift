import Foundation
import CryptoKit

actor Telemetry {
    private let paths: Paths
    private var stateCache: [String: (stamp: String, value: Object, cost: Int)] = [:]
    private var recency: [String] = []
    private let cacheBudget = 8 * 1024 * 1024
    private let maxTranscriptBytes = 64 * 1024 * 1024
    private var dashboardCache: (at: Double, value: Object)?

    init(paths: Paths) { self.paths = paths }

    private func transcript(_ id: String, base: URL? = nil) throws -> URL {
        guard validID(id) else { throw HostError("Invalid conversation ID") }
        return (base ?? paths.appData).appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
    }

    func lines(_ url: URL, limit: Int? = nil) throws -> [Object] {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= (limit ?? maxTranscriptBytes) else { throw HostError("\(url.lastPathComponent) exceeds the native reader's size limit") }
        let raw = try String(contentsOf: url, encoding: .utf8)
        let records = raw.split(separator: "\n", omittingEmptySubsequences: true)
        var rows: [Object] = []
        for (index, line) in records.enumerated() {
            do { rows.append(try object(Data(line.utf8))) }
            catch {
                // A running conversation can end with one incomplete append.
                if index == records.count - 1 && !raw.hasSuffix("\n") { break }
                throw HostError("Invalid JSONL record \(index + 1) in \(url.path)")
            }
        }
        return rows
    }

    private func firstPrompt(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var buffer = Data(), read = 0
        while read < 1024 * 1024 {
            let block = try handle.read(upToCount: 16384) ?? Data()
            if block.isEmpty { break }
            read += block.count; buffer.append(block)
            while let end = buffer.firstIndex(of: 10) {
                if end == buffer.startIndex { buffer.removeFirst(); continue }
                let row = try object(Data(buffer[..<end]))
                buffer.removeSubrange(...end)
                if text(row["type"]) == "USER_INPUT" {
                    let prompt = cleanPrompt(text(row["content"]))
                    return String((prompt.components(separatedBy: .newlines).first ?? prompt).prefix(60))
                }
            }
        }
        return "会话"
    }

    func recent() throws -> [Object] {
        let brain = paths.appData.appendingPathComponent("brain")
        guard fileManager.fileExists(atPath: brain.path) else { return [] }
        let entries = try fileManager.contentsOfDirectory(at: brain, includingPropertiesForKeys: [.isDirectoryKey])
        let candidates: [(String, Double)] = try entries.compactMap { entry in
            let id = entry.lastPathComponent
            guard validID(id), try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return nil }
            let file = try transcript(id)
            guard fileManager.fileExists(atPath: file.path) else { return nil }
            let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
            return (id, date.timeIntervalSince1970 * 1000)
        }
        return try candidates.sorted { $0.1 > $1.1 }.prefix(12).map { id, date in
            ["conversationId": id, "updatedAtMs": date, "updatedAtIso": iso(date), "title": try firstPrompt(transcript(id))]
        }
    }

    func snapshot(_ id: String, execution: Object = [:], includeSessions: Bool = true) throws -> (Object, String) {
        guard validID(id) else { throw HostError("Invalid conversation ID") }
        let file = try transcript(id), dbURL = paths.appData.appendingPathComponent("conversations/\(id).db")
        let logsDir = file.deletingLastPathComponent()
        let hookURL = logsDir.appendingPathComponent("powertools-telemetry.jsonl")
        let taskURL = paths.appData.appendingPathComponent("brain/\(id)/task.md")
        let revision = [file, dbURL, URL(fileURLWithPath: dbURL.path + "-wal"), hookURL, taskURL].map(stamp).joined(separator: "|")
        var raw: Object
        if let cached = stateCache[id], cached.stamp == revision { raw = cached.value }
        else {
            let steps = fileManager.fileExists(atPath: file.path) ? try lines(file) : []
            let database: Any = fileManager.fileExists(atPath: dbURL.path) ? try serialize(DatabaseReader.read(dbURL)) : null
            let hookEvents = fileManager.fileExists(atPath: hookURL.path) ? (try? lines(hookURL, limit: 4 * 1024 * 1024)) ?? [] : []
            var task: Any = null
            if fileManager.fileExists(atPath: taskURL.path) {
                let attrs = try taskURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                guard (attrs.fileSize ?? 0) <= 1024 * 1024 else { throw HostError("task.md exceeds 1 MB") }
                task = ["markdown": try String(contentsOf: taskURL, encoding: .utf8), "updatedAtMs": (attrs.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000]
            }
            raw = ["conversationId": id, "steps": steps, "database": database, "task": task, "hookEvents": hookEvents]
            let cost = try JSONSerialization.data(withJSONObject: raw).count * 3
            stateCache.removeValue(forKey: id)
            recency.removeAll { $0 == id }
            while !recency.isEmpty && stateCache.values.reduce(cost, { $0 + $1.cost }) > cacheBudget {
                stateCache.removeValue(forKey: recency.removeFirst())
            }
            if cost <= cacheBudget { stateCache[id] = (revision, raw, cost) }
        }
        recency.removeAll { $0 == id }
        if stateCache[id] != nil { recency.append(id) }
        raw["execution"] = execution.isEmpty ? null : execution as Any
        raw["sessions"] = includeSessions ? try recent() : []
        return (raw, revision)
    }

    func conversationPath(_ id: String) throws -> String {
        let compact = try transcript(id)
        for url in [compact, compact.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")] {
            if fileManager.fileExists(atPath: url.path) { return url.path }
        }
        return compact.deletingLastPathComponent().path
    }

    func exportSnapshot(_ id: String) throws -> Object {
        var (raw, _) = try snapshot(id, includeSessions: false)
        let full = try transcript(id).deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")
        if fileManager.fileExists(atPath: full.path) {
            let fullSteps = try lines(full)
            let compact = objects(raw["steps"])
            if compact.isEmpty { raw["steps"] = fullSteps }
            else {
                var byIndex: [Int: Object] = [:]
                for step in fullSteps { byIndex[integer(step["step_index"])] = step }
                raw["steps"] = compact.map { step -> Object in
                    guard !(step["truncated_fields"] as? [String] ?? []).isEmpty,
                          let fullStep = byIndex[integer(step["step_index"])] else { return step }
                    var hydrated = step
                    for key in ["content", "thinking", "thought", "thoughts"] {
                        if let value = fullStep[key] { hydrated[key] = value }
                    }
                    return hydrated
                }
            }
        }
        return raw
    }

    private func serialize(_ db: DatabaseSnapshot) -> Object {
        ["generations": db.generations, "times": Dictionary(uniqueKeysWithValues: db.times.map { (String($0.key), $0.value) }),
         "checkpointSteps": db.checkpointSteps, "latestCheckpoint": db.latestCheckpoint.isEmpty ? null : db.latestCheckpoint as Any,
         "checkpointRequests": db.checkpointRequests, "workspace": db.workspace.isEmpty ? null : db.workspace as Any]
    }

    func dashboard(force: Bool = false) throws -> Object {
        if !force, let cache = dashboardCache, nowMs() - cache.at < 30000 { return cache.value }
        let cli = ProcessInfo.processInfo.environment["ANTIGRAVITY_CLI_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? paths.home.appendingPathComponent(".gemini/antigravity-cli")
        var requests: [Object] = [], total = 0
        let disk = paths.data.appendingPathComponent("native-events")
        try fileManager.createDirectory(at: disk, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var activeCaches = Set<String>()
        for base in Set([paths.appData, cli]) {
            let directory = base.appendingPathComponent("conversations")
            guard fileManager.fileExists(atPath: directory.path) else { continue }
            for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "db" {
                let id = url.deletingPathExtension().lastPathComponent
                guard validID(id) else { continue }
                let hash = SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
                let cacheURL = disk.appendingPathComponent(hash + ".json")
                activeCaches.insert(cacheURL.lastPathComponent)
                let revision = stamp(url) + "|" + stamp(URL(fileURLWithPath: url.path + "-wal"))
                let events: [Object]
                if !force, fileManager.fileExists(atPath: cacheURL.path), let cached = try? readObject(cacheURL), integer(cached["version"]) == 2, text(cached["stamp"]) == revision {
                    events = objects(cached["events"])
                } else {
                    do {
                        events = Self.events(try DatabaseReader.read(url), conversationID: id)
                        try writeObject(["version": 2, "stamp": revision, "events": events], to: cacheURL)
                    } catch {
                        log("Skipping unreadable database \(url.lastPathComponent): \(error.localizedDescription)")
                        continue
                    }
                }
                total += events.count
                requests.append(contentsOf: events)
                if requests.count > 20000 { requests = Array(requests.sorted { number($0["timestampMs"]) > number($1["timestampMs"]) }.prefix(20000)) }
            }
        }
        for cacheURL in try fileManager.contentsOfDirectory(at: disk, includingPropertiesForKeys: nil) where !activeCaches.contains(cacheURL.lastPathComponent) {
            try fileManager.removeItem(at: cacheURL)
        }
        var unique: [String: Object] = [:]
        for request in requests { unique[text(request["id"])] = request }
        requests = unique.values.sorted { number($0["timestampMs"]) > number($1["timestampMs"]) }
        let value: Object = ["requests": requests, "totalRequests": requests.count, "sourceRequestCount": total,
                             "truncated": total > 20000, "updatedAtMs": nowMs(), "days": [], "errors": requests.filter { !text($0["error"]).isEmpty }]
        dashboardCache = (nowMs(), value)
        return value
    }

    static func events(_ db: DatabaseSnapshot, conversationID: String) -> [Object] {
        var rows: [Object] = []
        let filtered = db.generations.filter { !text($0["modelName"]).isEmpty || !text($0["error"]).isEmpty || number($0["outputTokens"]) > 0 || number($0["inputTokens"]) > 0 || number($0["cacheReadTokens"]) > 0 }
        let knownExecutionEnum = filtered.first(where: { number($0["executionModelEnum"]) > 0 }).map { number($0["executionModelEnum"]) } ?? 0
        for item in filtered {
            let indices = item["stepIndices"] as? [Int] ?? []
            let created = indices.compactMap { db.times[$0]?["createdMs"] as? Double }.min() ?? 0
            var event = item
            if text(event["role"]).isEmpty, knownExecutionEnum > 0, number(item["modelEnum"]) > 0 {
                event["role"] = number(item["modelEnum"]) == knownExecutionEnum ? "execution" : "planner"
            }
            event["stepIndex"] = indices.min().map { $0 as Any } ?? null
            event["id"] = text(item["requestId"]).isEmpty ? "\(conversationID):\(text(item["executionId"])):\(integer(item["index"])):\(created):\(text(item["modelName"]))" : text(item["requestId"])
            event["timestampMs"] = created
            if indices.count == 1, let timing = db.times[indices[0]] {
                let start = timing["createdMs"] as? Double ?? timing["startedMs"] as? Double
                let visible = timing["viewableMs"] as? Double
                let end = timing["finishedMs"] as? Double ?? timing["completedMs"] as? Double
                if !(event["ttftMs"] is Double), let start, let visible, visible > start { event["ttftMs"] = visible - start }
                if !(event["streamingMs"] is Double), let visible, let end, end > visible { event["streamingMs"] = end - visible }
                if let start, let end, end > start { event["durationMs"] = end - start }
            }
            rows.append(event)
        }
        for item in db.checkpointRequests {
            var event = item
            event["kind"] = item["isCompaction"] as? Bool == false ? "checkpoint" : "compaction"
            event["role"] = event["kind"]
            event["id"] = text(item["requestId"]).isEmpty ? "checkpoint:\(conversationID):\(integer(item["stepIndex"])):\(number(item["timestampMs"]))" : text(item["requestId"])
            rows.append(event)
        }
        return rows.map { row in
            let keys = ["stepIndex", "id", "timestampMs", "role", "kind", "inputTokens", "cacheReadTokens", "outputTokens", "thinkingTokens", "responseTokens", "ttftMs", "streamingMs"]
            var event = row.filter { keys.contains($0.key) }
            let input = number(row["inputTokens"]), cached = number(row["cacheReadTokens"]), output = number(row["outputTokens"])
            let ttft = row["ttftMs"] as? Double, stream = row["streamingMs"] as? Double
            let duration = row["durationMs"] as? Double ?? (ttft != nil && stream != nil ? ttft! + stream! : 0)
            let buffered = duration > 0 && stream != nil && stream! < 1500 && stream! / duration < 0.06 && output >= 500
            let streamed = stream != nil && stream! >= 500 && output >= 20 && !buffered
            let tpsDuration = streamed ? stream! : duration
            event["conversationId"] = conversationID
            event["projectName"] = text(db.workspace["name"])
            event["projectPath"] = text(db.workspace["path"])
            event["model"] = row["modelName"]
            event["cacheHitPercent"] = input + cached > 0 ? ((cached / (input + cached) * 1000).rounded() / 10) as Any : null
            event["durationMs"] = duration > 0 ? duration as Any : null
            event["tpsDurationMs"] = tpsDuration > 0 ? tpsDuration as Any : null
            event["tps"] = tpsDuration > 0 ? (output * 10000 / tpsDuration).rounded() / 10 as Any : null
            event["wholeTps"] = duration > 0 ? (output * 10000 / duration).rounded() / 10 as Any : null
            event["tpsMode"] = tpsDuration > 0 ? (streamed ? "stream" : "whole") as Any : null
            event["error"] = text(row["error"])
            event["retries"] = integer(row["retries"])
            event["retryErrors"] = row["retryErrors"] as? [String] ?? []
            event["status"] = !text(row["error"]).isEmpty ? "error" : (output > 0 ? "success" : "recorded")
            return event
        }.sorted { number($0["timestampMs"]) < number($1["timestampMs"]) }
    }

    func search(_ request: Object) throws -> Object {
        let query = text(request["query"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count >= 2 || query.unicodeScalars.contains(where: { $0.value > 127 }) else {
            return ["query": query, "scope": "all", "results": [], "scannedConversations": 0, "truncated": false]
        }
        let brain = paths.appData.appendingPathComponent("brain")
        guard fileManager.fileExists(atPath: brain.path) else { return ["query": query, "results": [], "scannedConversations": 0, "truncated": false] }
        let ids = request["conversationIds"] as? [String], excluded = Set(request["excludeIds"] as? [String] ?? [])
        let entries = try fileManager.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil)
            .filter { validID($0.lastPathComponent) && !excluded.contains($0.lastPathComponent) && (ids == nil || ids!.contains($0.lastPathComponent)) }
            .sorted { stamp($0) > stamp($1) }
        let limit = min(max(request["maxResults"] == nil ? 40 : integer(request["maxResults"]), 1), 100), scope = text(request["scope"])
        var results: [Object] = [], scanned = 0, truncated = entries.count > 250
        for entry in entries.prefix(250) {
            let id = entry.lastPathComponent, url = try transcript(id)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            scanned += 1
            var turn = 0, turnStart = 0, title = "会话", hits: [Object] = []
            for step in try lines(url) {
                if text(step["type"]) == "USER_INPUT" { turn += 1; turnStart = integer(step["step_index"]); if turn == 1 { title = String(cleanPrompt(text(step["content"])).prefix(60)) } }
                var candidates: [(String, String)] = []
                let content = text(step["content"])
                if scope != "code" { candidates.append((text(step["type"]) == "USER_INPUT" ? "user" : "assistant", content)) }
                if scope != "text" {
                    let regex = try NSRegularExpression(pattern: "```[^\\n]*\\n([\\s\\S]*?)```")
                    let ns = content as NSString
                    for match in regex.matches(in: content, range: NSRange(location: 0, length: ns.length)) { candidates.append(("code", ns.substring(with: match.range(at: 1)))) }
                    for call in objects(step["tool_calls"]) {
                        for (key, val) in dict(call["args"]) where ["CommandLine", "command", "code"].contains(key) { candidates.append(("command", text(val))) }
                    }
                }
                for (kind, candidate) in candidates {
                    guard let range = candidate.range(of: query, options: .caseInsensitive) else { continue }
                    let prefix = String(candidate[..<range.lowerBound].suffix(70)), suffix = String(candidate[range.upperBound...].prefix(100))
                    hits.append(["conversationId": id, "fallbackTitle": title, "turnNumber": max(1, turn), "stepIndexStart": turnStart,
                        "stepIndex": integer(step["step_index"]), "kind": kind, "snippet": prefix + String(candidate[range]) + suffix,
                        "matchIndex": prefix.utf16.count, "matchLength": query.utf16.count, "copyText": String(candidate.prefix(600)), "timestampMs": nowMs()])
                    break
                }
            }
            results.append(contentsOf: hits.suffix(3).reversed())
            if results.count >= limit { results = Array(results.prefix(limit)); truncated = true; break }
        }
        return ["query": query, "scope": scope.isEmpty ? "all" : scope, "results": results, "scannedConversations": scanned, "truncated": truncated]
    }
    static func handleHook(event: String, paths: Paths, input: Data? = nil) {
        defer { print("{}") }
        do {
            let settings = try Settings(paths: paths)
            guard settings.value["enabled"] as? Bool == true else { return }
            let raw = input ?? FileHandle.standardInput.readDataToEndOfFile()
            let payload = raw.isEmpty ? [:] : try object(raw)
            let logURL: URL?
            if !text(payload["transcriptPath"]).isEmpty {
                logURL = URL(fileURLWithPath: text(payload["transcriptPath"])).deletingLastPathComponent().appendingPathComponent("powertools-telemetry.jsonl")
            } else if !text(payload["artifactDirectoryPath"]).isEmpty {
                logURL = URL(fileURLWithPath: text(payload["artifactDirectoryPath"])).appendingPathComponent(".system_generated/logs/powertools-telemetry.jsonl")
            } else {
                logURL = nil
            }
            guard let logURL else { return }
            try fileManager.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let ts = nowMs()
            let entry: Object = [
                "pluginId": "agy-powertools",
                "event": event.isEmpty ? "Unknown" : event,
                "ts": ts,
                "iso": iso(ts),
                "conversationId": text(payload["conversationId"]),
                "invocationNum": payload["invocationNum"] ?? null,
                "initialNumSteps": payload["initialNumSteps"] ?? null,
                "modelName": text(payload["modelName"]),
            ]
            let line = Data((try json(entry) + "\n").utf8)
            if !fileManager.fileExists(atPath: logURL.path) {
                fileManager.createFile(atPath: logURL.path, contents: line, attributes: [.posixPermissions: 0o600])
            } else {
                let handle = try FileHandle(forWritingTo: logURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            }
        } catch {
            log("Hook error: \(error.localizedDescription)")
        }
    }
}

private func cleanPrompt(_ value: String) -> String {
    if let start = value.range(of: "<USER_REQUEST>"), let end = value.range(of: "</USER_REQUEST>", range: start.upperBound..<value.endIndex) {
        return value[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return value.trimmingCharacters(in: .whitespacesAndNewlines)
}
