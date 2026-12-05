import Foundation
import SQLite3

struct Proto {
    enum Value { case integer(UInt64), bytes(Data) }
    private var fields: [Int: [Value]] = [:]

    init(_ data: Data = Data()) throws {
        let bytes = [UInt8](data)
        var cursor = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard cursor < bytes.count else { throw HostError("Truncated protobuf varint") }
                let byte = bytes[cursor]; cursor += 1
                if shift == 63 && byte > 1 { throw HostError("Protobuf integer overflow") }
                value |= UInt64(byte & 127) << shift
                if byte & 128 == 0 { return value }
            }
            throw HostError("Invalid protobuf varint")
        }
        while cursor < bytes.count {
            let tag = try varint(), field = Int(tag >> 3), wire = tag & 7
            guard field > 0 else { throw HostError("Invalid protobuf field") }
            if wire == 0 { fields[field, default: []].append(.integer(try varint())); continue }
            guard [UInt64(1), 2, 5].contains(wire) else { throw HostError("Unsupported protobuf wire type") }
            let rawLength = wire == 2 ? try varint() : (wire == 1 ? 8 : 4)
            guard rawLength <= UInt64(bytes.count - cursor) else { throw HostError("Truncated protobuf field") }
            let length = Int(rawLength)
            fields[field, default: []].append(.bytes(Data(bytes[cursor..<(cursor + length)])))
            cursor += length
        }
    }

    func has(_ field: Int) -> Bool { fields[field] != nil }
    var isEmpty: Bool { fields.isEmpty }
    func count(_ field: Int) -> Int { fields[field]?.count ?? 0 }
    func number(_ field: Int) -> Double {
        guard case .integer(let value) = fields[field]?.first else { return 0 }
        return Double(Int64(bitPattern: value))
    }
    func bytes(_ field: Int) -> Data {
        guard case .bytes(let value) = fields[field]?.first else { return Data() }
        return value
    }
    func string(_ field: Int) -> String { String(decoding: bytes(field), as: UTF8.self) }
    func nested(_ field: Int) throws -> Proto { try Proto(bytes(field)) }
    func messages(_ field: Int) throws -> [Proto] {
        try (fields[field] ?? []).compactMap { value in if case .bytes(let data) = value { return try Proto(data) }; return nil }
    }
    func time(_ field: Int) throws -> Any {
        guard has(field) else { return null }
        let timestamp = try nested(field)
        return timestamp.number(1) * 1000 + timestamp.number(2) / 1_000_000
    }
    func packed(_ field: Int) throws -> [Int] {
        var result: [Int] = []
        for item in fields[field] ?? [] {
            if case .integer(let value) = item { result.append(Int(truncatingIfNeeded: value)); continue }
            guard case .bytes(let data) = item else { continue }
            var value: UInt64 = 0, shift = 0
            for byte in data {
                guard shift <= 63, shift != 63 || byte <= 1 else { throw HostError("Invalid packed protobuf") }
                value |= UInt64(byte & 127) << shift
                if byte & 128 != 0 { shift += 7 }
                else { result.append(Int(truncatingIfNeeded: value)); value = 0; shift = 0 }
            }
            guard shift == 0 else { throw HostError("Truncated packed protobuf") }
        }
        return result
    }
}

final class ReadOnlyDatabase {
    private var connection: OpaquePointer?
    init(_ url: URL) throws {
        let status = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard status == SQLITE_OK else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open SQLite database"
            sqlite3_close(connection); connection = nil
            throw HostError(message)
        }
        sqlite3_busy_timeout(connection, 1000)
    }
    deinit { sqlite3_close(connection) }
    func rows(_ sql: String, _ visit: (Object) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            throw HostError(String(cString: sqlite3_errmsg(connection)))
        }
        defer { sqlite3_finalize(statement) }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW else { throw HostError(String(cString: sqlite3_errmsg(connection))) }
            var row: Object = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row[name] = Int64(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, column)
                case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(statement, column))
                case SQLITE_BLOB:
                    if let bytes = sqlite3_column_blob(statement, column) { row[name] = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column))) }
                    else { row[name] = Data() }
                default: row[name] = null
                }
            }
            try visit(row)
        }
    }
}

struct DatabaseSnapshot {
    var generations: [Object] = []
    var times: [Int: Object] = [:]
    var checkpointSteps: [Int] = []
    var latestCheckpoint: Object = [:]
    var checkpointRequests: [Object] = []
    var workspace: Object = [:]
}

enum DatabaseReader {
    private static let knownModels: Result<Object, Error> = Result { try readObject(Resources.url("model-enums.json")) }

    static func generation(_ bytes: Data, index: Int) throws -> Object {
        let knownModels = try Self.knownModels.get()
        let root = try Proto(bytes), chat = try root.nested(1), usage = try chat.nested(4), start = try chat.nested(9)
        let planner = try root.nested(3), execution = try planner.nested(60), context = try start.nested(10)
        let breakdown = try context.nested(3)
        let modelEnum = chat.number(3), executionEnum = execution.number(1)
        var categories: [Object] = []
        for (i, group) in try breakdown.messages(1).enumerated() {
            let children: [Object] = try group.messages(5).map { ["label": $0.string(1), "tokens": $0.number(3)] }
            categories.append(["key": "group-\(i)", "label": group.string(1), "tokens": group.number(4), "children": children, "tone": "active"])
        }
        let metadata: Any = context.number(4) > 0 ? ["usedTokens": context.number(1), "maxTokens": context.number(4), "categories": categories] as Object : null
        var requestID = ""
        for entry in try chat.messages(20) where entry.string(1) == "request_id" { requestID = entry.string(2) }
        return ["index": index, "executionId": root.string(4), "error": root.string(5), "stepIndices": try root.packed(2),
                "modelName": !chat.string(21).isEmpty ? chat.string(21) : (!chat.string(19).isEmpty ? chat.string(19) : text(knownModels[String(Int(modelEnum))])), "modelEnum": modelEnum,
                "executionModelEnum": executionEnum, "role": executionEnum > 0 ? (executionEnum == modelEnum ? "execution" : "planner") : "",
                "providerInputTokens": usage.has(2) || usage.has(5) ? (usage.number(2) + usage.number(5)) as Any : null,
                "inputTokens": usage.number(2), "cacheReadTokens": usage.number(5), "outputTokens": usage.number(3),
                "thinkingTokens": usage.number(9), "responseTokens": usage.number(10), "requestId": requestID,
                "retries": chat.number(14), "retryErrors": try chat.messages(17).map { $0.string(3) }.filter { !$0.isEmpty },
                "ttftMs": try chat.time(11), "streamingMs": try chat.time(12), "context": metadata]
    }

    static func read(_ url: URL) throws -> DatabaseSnapshot {
        let db = try ReadOnlyDatabase(url)
        var result = DatabaseSnapshot(), models: [Int: String] = [:], covered = Set<Int>(), requestIDs = Set<String>()
        let enums = try Self.knownModels.get()
        for (key, value) in enums { if let index = Int(key) { models[index] = text(value) } }
        try db.rows("SELECT idx, data FROM gen_metadata ORDER BY idx") { row in
            guard let data = row["data"] as? Data else { throw HostError("Missing generation protobuf") }
            let item = try generation(data, index: integer(row["idx"]))
            result.generations.append(item)
            if !text(item["modelName"]).isEmpty { models[integer(item["modelEnum"])] = text(item["modelName"]) }
            covered.formUnion(item["stepIndices"] as? [Int] ?? [])
            if !text(item["requestId"]).isEmpty { requestIDs.insert(text(item["requestId"])) }
        }
        var hasWorkspaceTable = false
        try db.rows("SELECT name FROM sqlite_master WHERE type='table' AND name='trajectory_metadata_blob'") { _ in hasWorkspaceTable = true }
        if hasWorkspaceTable {
            try db.rows("SELECT data FROM trajectory_metadata_blob WHERE id='main'") { row in
                guard let data = row["data"] as? Data else { return }
                for entry in try Proto(data).messages(1) {
                    let uri = entry.string(1).isEmpty ? entry.string(2) : entry.string(1)
                    guard !uri.isEmpty else { continue }
                    let path = URLComponents(string: uri)?.path.removingPercentEncoding ?? uri
                    if !path.isEmpty { result.workspace = ["name": URL(fileURLWithPath: path).lastPathComponent, "path": path]; break }
                }
            }
        }
        var columns = Set<String>()
        try db.rows("PRAGMA table_info(steps)") { columns.insert(text($0["name"])) }
        guard columns.contains("metadata"), columns.contains("idx") else { throw HostError("Unsupported Antigravity steps schema") }
        let hasType = columns.contains("step_type"), hasStatus = columns.contains("status"), hasPayload = columns.contains("step_payload")
        var selected = ["idx", "metadata"]
        if hasType { selected.append("step_type") }
        if hasStatus { selected.append("status") }
        if hasPayload && hasType { selected.append("CASE WHEN step_type = 23 THEN step_payload ELSE NULL END AS step_payload") }
        try db.rows("SELECT \(selected.joined(separator: ",")) FROM steps ORDER BY idx") { row in
            let index = integer(row["idx"]), meta = try Proto(row["metadata"] as? Data ?? Data())
            let timing: Object = ["createdMs": try meta.time(1), "viewableMs": try meta.time(6), "finishedMs": try meta.time(7),
                                  "completedMs": try meta.time(8), "startedMs": try meta.time(32)]
            result.times[index] = timing
            guard hasType, integer(row["step_type"]) == 23 else { return }
            let payload = try Proto(row["step_payload"] as? Data ?? Data()), checkpoint = try payload.nested(30)
            let summary = checkpoint.string(5), status = integer(row["status"])
            let compaction = !summary.isEmpty || (checkpoint.isEmpty && status == 5) || (!hasPayload && (!hasStatus || status == 3))
            if compaction {
                result.checkpointSteps.append(index)
                if !hasStatus || status == 3 {
                    var summaryTokens = estimateTokens(summary)
                    for entry in try checkpoint.messages(30) { summaryTokens += estimateTokens(entry.string(1)) }
                    summaryTokens += min(checkpoint.count(14), 200) * 35
                    result.latestCheckpoint = ["stepIndex": index, "summaryTokens": summaryTokens > 0 ? max(500, summaryTokens) : 0]
                }
            }
            guard !covered.contains(index) else { return }
            var usage = try meta.nested(9)
            if usage.number(2) + usage.number(3) + usage.number(5) == 0 { usage = try meta.nested(28).nested(2) }
            guard usage.number(2) + usage.number(3) + usage.number(5) > 0 else { return }
            let requestID = !usage.string(7).isEmpty ? usage.string(7) : (!usage.string(11).isEmpty ? usage.string(11) : meta.string(35))
            if !requestID.isEmpty && requestIDs.contains(requestID) { return }
            let preceding = result.generations.filter { ($0["stepIndices"] as? [Int] ?? []).max().map { $0 < index } ?? false }
            let modelEnum = Int(usage.number(1))
            let matching = preceding.filter { integer($0["modelEnum"]) == modelEnum }
            let source = (matching.isEmpty ? preceding : matching).max {
                let lhs = ($0["stepIndices"] as? [Int] ?? []).max() ?? -1
                let rhs = ($1["stepIndices"] as? [Int] ?? []).max() ?? -1
                return lhs == rhs ? integer($0["index"]) < integer($1["index"]) : lhs < rhs
            }
            let model = !matching.isEmpty ? text(source?["modelName"]) : (text(enums[String(modelEnum)]).isEmpty ? text(source?["modelName"]) : text(enums[String(modelEnum)]))
            if !requestID.isEmpty { requestIDs.insert(requestID) }
            let start = number(timing["createdMs"]) > 0 ? number(timing["createdMs"]) : number(timing["startedMs"])
            let end = number(timing["completedMs"]) > 0 ? number(timing["completedMs"]) : number(timing["finishedMs"])
            result.checkpointRequests.append(["stepIndex": index, "modelName": model, "requestId": requestID,
                "timestampMs": start > 0 ? start : end, "durationMs": end >= start && start > 0 ? (end - start) as Any : null,
                "inputTokens": usage.number(2), "cacheReadTokens": usage.number(5), "outputTokens": usage.number(3),
                "thinkingTokens": usage.number(9), "responseTokens": usage.number(10), "isCompaction": compaction])
        }
        return result
    }

    private static func estimateTokens(_ value: String) -> Int {
        var cjk = 0
        for scalar in value.unicodeScalars where (0x3400...0x9FFF).contains(scalar.value) || (0x3000...0x303F).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value) { cjk += 1 }
        return Int(ceil(Double(cjk) * 1.15 + Double(max(0, value.utf16.count - cjk)) / 3.8))
    }
}
