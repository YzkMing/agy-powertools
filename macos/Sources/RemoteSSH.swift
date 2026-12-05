import Foundation

enum SSHConfiguration {
    static func destination(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "`'\"\\;$|&<>"))
        guard !value.isEmpty, value.utf8.count <= 255, !value.hasPrefix("-"),
              value.rangeOfCharacter(from: forbidden) == nil else { throw HostError("Invalid SSH destination") }
        return value
    }

    static func hosts(_ raw: String) throws -> [String] {
        guard raw.utf8.count <= 512 else { throw HostError("SSH host list exceeds 512 bytes") }
        let parts = raw.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
        var result: [String] = [], seen = Set<String>()
        for part in parts where !part.isEmpty {
            let host = try destination(part)
            if seen.insert(host).inserted { result.append(host) }
        }
        guard result.count <= 16 else { throw HostError("Configure at most 16 SSH hosts") }
        return result
    }

    static func titleHost(_ title: String) -> String? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for (marker, closing) in [("(SSH:", ")"), ("[SSH:", "]")] where clean.hasSuffix(closing) {
            guard let start = clean.range(of: marker, options: [.caseInsensitive, .backwards]) else { continue }
            return try? destination(String(clean[start.upperBound..<clean.index(before: clean.endIndex)]))
        }
        return nil
    }

    static func remoteTitle(_ title: String) -> Bool {
        title.range(of: "(SSH:", options: .caseInsensitive) != nil || title.range(of: "[SSH:", options: .caseInsensitive) != nil
    }

    private static func recentConnections(paths: Paths) throws -> [Object] {
        var result: [Object] = []
        let windows = paths.userData.appendingPathComponent("ssh_windows.json")
        if fileManager.fileExists(atPath: windows.path) { result += objects(try readObject(windows)["windows"]) }
        let storage = paths.userData.appendingPathComponent("app_storage.json")
        if fileManager.fileExists(atPath: storage.path) {
            let raw = try readObject(storage)["ssh.recentConnections"]
            if let encoded = raw as? String, !encoded.isEmpty {
                result += objects(try JSONSerialization.jsonObject(with: Data(encoded.utf8)))
            } else { result += objects(raw) }
        }
        return result
    }

    static func configFile(host: String, paths: Paths) throws -> String? {
        for entry in try recentConnections(paths: paths) where text(entry["host"]).trimmingCharacters(in: .whitespacesAndNewlines) == host {
            let path = text(entry["configFile"])
            if path.isEmpty { continue }
            guard path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil,
                  fileManager.fileExists(atPath: path) else { throw HostError("SSH config file is unavailable: \(path)") }
            return path
        }
        return nil
    }

    static func discover(paths: Paths) throws -> [String] {
        var candidates = try recentConnections(paths: paths).map { text($0["host"]) }
        let config = paths.home.appendingPathComponent(".ssh/config")
        if fileManager.fileExists(atPath: config.path) {
            guard (try config.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 256 * 1024 else { throw HostError("SSH config exceeds 256 KB") }
            for line in try String(contentsOf: config, encoding: .utf8).components(separatedBy: .newlines) {
                let fields = (line.components(separatedBy: "#").first ?? "").split(whereSeparator: { $0.isWhitespace })
                if fields.first?.lowercased() == "host" { candidates += fields.dropFirst().map(String.init) }
            }
        }
        var result: [String] = [], seen = Set<String>()
        for raw in candidates where !raw.contains(where: { "*?!".contains($0) }) {
            guard let host = try? destination(raw), seen.insert(host).inserted else { continue }
            result.append(host)
            if result.count == 12 { break }
        }
        return result
    }

    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

private actor SSHInput {
    private let handle: FileHandle
    private var closed = false
    init(_ handle: FileHandle) { self.handle = handle }
    func write(_ data: Data) throws {
        guard !closed else { throw HostError("SSH input closed") }
        try handle.write(contentsOf: data)
    }
    func close() { if !closed { closed = true; try? handle.close() } }
}

@MainActor private final class SSHSession {
    private let process = Process()
    private let output = Pipe(), errors = Pipe()
    private let input: Pipe
    private let writer: SSHInput
    private let payload: Data
    private var buffer = Data(), stderr = Data()
    private var connecting: Task<Void, Error>?
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var connectDeadline: Task<Void, Never>?
    private var idleDeadline: Task<Void, Never>?
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var sequence = 0
    private var ready = false, payloadSent = false
    private(set) var closed = false
    private(set) var touchedAt = nowMs()
    var busy: Bool { !pending.isEmpty || connecting != nil }

    init(host: String, configFile: String?, payload: Data) throws {
        self.payload = payload
        let stdin = Pipe()
        input = stdin
        writer = SSHInput(stdin.fileHandleForWriting)
        let binary = ProcessInfo.processInfo.environment["ANTIGRAVITY_SSH_BIN"] ?? "/usr/bin/ssh"
        guard binary.hasPrefix("/"), fileManager.isExecutableFile(atPath: binary) else { throw HostError("SSH executable is unavailable") }
        process.executableURL = URL(fileURLWithPath: binary)
        var args = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=15",
                    "-o", "ServerAliveCountMax=3", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                    "-o", "ForwardX11Trusted=no", "-o", "RemoteCommand=none", "-o", "ControlMaster=no",
                    "-o", "ControlPath=none", "-o", "LogLevel=ERROR"]
        if let configFile { args += ["-F", configFile] }
        let loader = try Resources.string("remote-loader.js")
        let bootstrap = try Resources.string("remote-bootstrap.sh").replacingOccurrences(of: "__AGY_LOADER__", with: SSHConfiguration.shellQuote(loader))
        args += ["--", host, "sh -c " + SSHConfiguration.shellQuote(bootstrap)]
        process.arguments = args
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
    }

    func connect() async throws {
        guard !closed else { throw HostError("SSH session is closed") }
        if ready { return }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.start() }
        connecting = task
        defer { connecting = nil }
        try await task.value
    }

    private func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            readyWaiter = continuation
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                Task { @MainActor in self?.receive(data) }
            }
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil; return }
                Task { @MainActor in
                    guard let self else { return }
                    self.stderr.append(data)
                    if self.stderr.count > 65536 { self.stderr = Data(self.stderr.suffix(65536)) }
                }
            }
            process.terminationHandler = { [weak self] process in
                let status = process.terminationStatus
                Task { @MainActor in
                    guard let self else { return }
                    let detail = String(decoding: self.stderr.suffix(2048), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.finish(HostError("SSH exited (\(status))\(detail.isEmpty ? "" : ": " + detail)"))
                }
            }
            connectDeadline = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                self?.finish(HostError("SSH telemetry connection timed out"))
            }
            do { try process.run() } catch { finish(error) }
        }
    }

    private func receive(_ data: Data) {
        guard !closed else { return }
        if data.isEmpty { finish(HostError("SSH output closed")); return }
        buffer.append(data)
        while let index = buffer.firstIndex(of: 10) {
            guard index - buffer.startIndex <= 32 * 1024 * 1024 else { finish(HostError("SSH response exceeds 32 MB")); return }
            let line = String(decoding: buffer[..<index], as: UTF8.self).trimmingCharacters(in: .newlines)
            buffer.removeSubrange(...index)
            guard line.hasPrefix("__AGY_PT__:") else { continue }
            do {
                let message = try object(Data(line.dropFirst("__AGY_PT__:".count).utf8))
                switch text(message["type"]) {
                case "boot":
                    guard !payloadSent else { throw HostError("Duplicate SSH worker bootstrap") }
                    payloadSent = true
                    Task { [weak self, writer, payload] in
                        do { try await writer.write(payload) } catch { self?.finish(error) }
                    }
                case "ready":
                    ready = true
                    connectDeadline?.cancel(); connectDeadline = nil
                    readyWaiter?.resume(); readyWaiter = nil
                    touch()
                case "error": finish(HostError(text(message["message"]))); return
                case "res":
                    let id = integer(message["id"])
                    guard let waiting = pending.removeValue(forKey: id) else { continue }
                    deadlines.removeValue(forKey: id)?.cancel()
                    if let error = message["error"] as? String { waiting.resume(throwing: HostError(error)) }
                    else { waiting.resume(returning: dict(message["result"])) }
                    touch()
                default: throw HostError("Unknown SSH telemetry response")
                }
            } catch { finish(error); return }
        }
        if buffer.count > 32 * 1024 * 1024 { finish(HostError("SSH response buffer exceeds 32 MB")) }
    }

    func call(_ method: String, params: Object) async throws -> Object {
        try await connect()
        guard !closed, pending.count < 32 else { throw HostError("SSH telemetry is unavailable or busy") }
        touch(); sequence += 1
        let id = sequence, data = Data((try json(["id": id, "method": method, "params": params]) + "\n").utf8)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            deadlines[id] = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                self?.finish(HostError("SSH \(method) timed out"))
            }
            Task { [weak self, writer] in
                do { try await writer.write(data) } catch { self?.finish(error) }
            }
        }
    }

    private func touch() {
        touchedAt = nowMs()
        idleDeadline?.cancel()
        idleDeadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
            guard let self else { return }
            if self.busy { self.touch() } else { self.finish(HostError("SSH session closed after five idle minutes")) }
        }
    }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true
        connectDeadline?.cancel(); idleDeadline?.cancel()
        readyWaiter?.resume(throwing: error); readyWaiter = nil
        for waiter in pending.values { waiter.resume(throwing: error) }
        pending.removeAll()
        for task in deadlines.values { task.cancel() }
        deadlines.removeAll(); buffer.removeAll()
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        Task { [writer] in await writer.close() }
        if process.isRunning { process.terminate() }
    }

    func close() { connecting?.cancel(); finish(HostError("SSH telemetry stopped")) }
}

@MainActor final class RemoteSSH {
    private let paths: Paths
    private var sessions: [String: SSHSession] = [:]
    private var failures: [String: (until: Double, error: String)] = [:]
    private var payload: Data?
    private var closed = false

    init(paths: Paths) { self.paths = paths }

    private func workerPayload() throws -> Data {
        if let payload { return payload }
        let files = ["atomic-fs.mjs", "session-markdown.mjs", "protobuf.mjs", "database.mjs", "context.mjs", "progress.mjs", "progress-core.mjs", "dashboard.mjs",
                     "analytics.mjs", "request-events.mjs", "session-parser.mjs", "session-core.mjs", "transcript-search.mjs"]
        var modules: Object = [:]
        for file in files { modules["./" + file] = try Resources.string(file) }
        let bundle: Object = ["runtime": try Resources.string("remote-worker-runtime.js"), "modules": modules]
        let data = Data((try json(bundle) + "\n").utf8)
        guard data.count <= 4 * 1024 * 1024 else { throw HostError("SSH worker bundle exceeds 4 MB") }
        payload = data
        return data
    }

    func call(host: String, method: String, params: Object = [:], force: Bool = false) async throws -> Object {
        guard !closed else { throw HostError("SSH telemetry stopped") }
        failures = failures.filter { $0.value.until > nowMs() }
        let host = try SSHConfiguration.destination(host), config = try SSHConfiguration.configFile(host: host, paths: paths)
        let key = host + "\0" + (config ?? "")
        if !force, let failure = failures[key], failure.until > nowMs() { throw HostError(failure.error) }
        let session: SSHSession
        if let existing = sessions[key], !existing.closed { session = existing }
        else {
            sessions = sessions.filter { !$0.value.closed }
            if sessions.count >= 8 {
                guard let oldest = sessions.filter({ !$0.value.busy }).min(by: { $0.value.touchedAt < $1.value.touchedAt }) else {
                    throw HostError("All eight SSH telemetry connections are busy")
                }
                oldest.value.close(); sessions.removeValue(forKey: oldest.key)
            }
            session = try SSHSession(host: host, configFile: config, payload: workerPayload())
            sessions[key] = session
        }
        do {
            let reply = try await session.call(method, params: params)
            failures.removeValue(forKey: key)
            return reply
        } catch {
            if session.closed {
                failures[key] = (nowMs() + 15000, error.localizedDescription)
                if sessions[key] === session { sessions.removeValue(forKey: key) }
            } else { failures.removeValue(forKey: key) }
            throw error
        }
    }

    func close() {
        closed = true
        for session in sessions.values { session.close() }
        sessions.removeAll(); failures.removeAll(); payload = nil
    }
}
