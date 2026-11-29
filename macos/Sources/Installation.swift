import AppKit
import CryptoKit
import Foundation
import Darwin

@MainActor enum Installation {
    static let launcherID = "local.agy-powertools.launcher"
    static func launcherURL(_ paths: Paths) -> URL { paths.home.appendingPathComponent("Applications/Antigravity Powertools.app") }

    static func sourceApp(_ paths: Paths) throws -> URL {
        for url in [URL(fileURLWithPath: "/Applications/Antigravity.app"), paths.home.appendingPathComponent("Applications/Antigravity.app")] {
            if fileManager.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path) { return url }
        }
        throw HostError("Antigravity.app was not found in /Applications or ~/Applications")
    }

    static func executable() -> URL { URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath() }

    private static func assertOwned(_ url: URL, under root: URL) throws {
        let base = root.standardizedFileURL.path + "/", path = url.standardizedFileURL.path
        guard path.hasPrefix(base) else { throw HostError("Installation path escapes its root") }
        var current = url
        while current.path.hasPrefix(base) || current.path == root.path {
            if fileManager.fileExists(atPath: current.path), try current.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                throw HostError("Installation paths cannot contain symbolic links: \(current.path)")
            }
            if current.path == root.path { break }
            current.deleteLastPathComponent()
        }
    }

    static func install(paths: Paths) async throws {
        _ = try sourceApp(paths)
        let root = paths.home.appendingPathComponent(".gemini")
        try assertOwned(paths.installed, under: root)
        try assertOwned(paths.config, under: root)
        try assertOwned(paths.data, under: root)
        let lockURL = paths.data.appendingPathComponent("native-install.lock")
        try fileManager.createDirectory(at: paths.data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw HostError("Cannot open installation lock") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw HostError("Another installation is running") }
        defer { flock(descriptor, LOCK_UN) }
        let stage = paths.data.appendingPathComponent("native-stage-\(UUID().uuidString)"), backup = paths.data.appendingPathComponent("native-backup-\(UUID().uuidString)")
        let oldConfig = fileManager.fileExists(atPath: paths.config.path) ? try readObject(paths.config) : [:]
        var promoted = false, backedUp = false
        defer { try? fileManager.removeItem(at: stage) }
        do {
            try fileManager.createDirectory(at: stage.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try fileManager.copyItem(at: executable(), to: stage.appendingPathComponent("bin/powertools-host"))
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stage.appendingPathComponent("bin/powertools-host").path)
            try fileManager.copyItem(at: Bundle.module.bundleURL, to: stage.appendingPathComponent("bin/\(Bundle.module.bundleURL.lastPathComponent)"))
            try writeObject(["name": "agy-powertools", "displayName": "Agy Powertools macOS", "version": version,
                             "description": "Native macOS host for Antigravity UI and local telemetry."], to: stage.appendingPathComponent("plugin.json"))
            let installedBin = paths.installed.appendingPathComponent("bin/powertools-host").path
            try writeObject([
                "command": installedBin,
                "args": ["--serve"],
                "restart_policy": "always",
                "display_name": "Powertools",
                "description": "Native macOS context telemetry, full conversation forks, and turn completion timestamps.",
                "has_web_ui": true,
                "agent_permissions": ["allows_user_interactions": false],
                "ui_config": [
                    "display_name": "Powertools",
                    "views": [[
                        "path": "/",
                        "entrypoint": "SIDECAR_UI_ENTRYPOINT_AUX_PANE",
                        "title": "Powertools"
                    ]]
                ]
            ], to: stage.appendingPathComponent("sidecars/inspector/sidecar.json"))
            let quotedBin = installedBin.replacingOccurrences(of: "'", with: "'\\''")
            try writeObject([
                "agy-powertools-telemetry": [
                    "enabled": false,
                    "PreInvocation": [["type": "command", "command": "'\(quotedBin)' --hook PreInvocation", "timeout": 5]],
                    "PostInvocation": [["type": "command", "command": "'\(quotedBin)' --hook PostInvocation", "timeout": 5]]
                ]
            ], to: stage.appendingPathComponent("hooks.json"))
            var disabled = oldConfig, disabledPlugins = dict(disabled["plugins"])
            disabledPlugins["agy-powertools"] = dict(disabledPlugins["agy-powertools"]).merging(["enabled": false]) { _, new in new }
            disabled["plugins"] = disabledPlugins
            try writeObject(disabled, to: paths.config)
            try stopNativeRuntime(paths)
            try await stopLegacyRuntimes(paths)
            if fileManager.fileExists(atPath: paths.installed.path) {
                let manifest = try readObject(paths.installed.appendingPathComponent("plugin.json"))
                guard text(manifest["name"]) == "agy-powertools" else { throw HostError("Installation directory belongs to another project") }
                try fileManager.moveItem(at: paths.installed, to: backup); backedUp = true
            }
            try fileManager.createDirectory(at: paths.installed.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: stage, to: paths.installed); promoted = true
            var config = oldConfig, plugins = dict(config["plugins"])
            var entry = dict(plugins["agy-powertools"]); entry["enabled"] = true
            plugins["agy-powertools"] = entry; config["plugins"] = plugins
            try writeObject(config, to: paths.config)
            _ = try createLauncher(paths)
            if backedUp { try fileManager.removeItem(at: backup) }
            print("Installed Agy Powertools macOS \(version) at \(paths.installed.path)")
            print("Finish your current task, quit Antigravity, then open \(launcherURL(paths).path).")
        } catch {
            if promoted { try? fileManager.removeItem(at: paths.installed) }
            if backedUp { try? fileManager.moveItem(at: backup, to: paths.installed) }
            try writeObject(oldConfig, to: paths.config)
            throw error
        }
    }

    static func stopNativeRuntime(_ paths: Paths) throws {
        let file = paths.data.appendingPathComponent("native-runtime.json")
        guard fileManager.fileExists(atPath: file.path) else { return }
        let record = try readObject(file), pid = Int32(integer(record["pid"]))
        guard pid > 1, pid != getpid() else { return }
        let command = try? run("/bin/ps", ["-p", String(pid), "-o", "command="])
        let prefix = paths.installed.appendingPathComponent("bin/powertools-host").path + " --serve"
        if let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), command == prefix || command.hasPrefix(prefix + " ") {
            guard kill(pid, SIGTERM) == 0 || errno == ESRCH else { throw HostError("Cannot stop native host") }
        }
        try? fileManager.removeItem(at: file)
    }

    private static func stopLegacyRuntimes(_ paths: Paths) async throws {
        let directory = paths.data.appendingPathComponent("runtime")
        guard fileManager.fileExists(atPath: directory.path) else { return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for file in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            let record = try readObject(file), port = integer(record["port"]), pid = Int32(integer(record["pid"]))
            guard (1...65535).contains(port), pid > 1, !text(record["token"]).isEmpty else { throw HostError("Invalid legacy runtime record") }
            if kill(pid, 0) != 0 && errno == ESRCH { continue }
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/stop")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(text(record["token"]))", forHTTPHeaderField: "Authorization")
            let (_, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HostError("Legacy host refused to stop; installation was rolled back") }
        }
    }

    static func createLauncher(_ paths: Paths) throws -> Object {
        let app = launcherURL(paths)
        try assertOwned(app, under: paths.home.appendingPathComponent("Applications"))
        if fileManager.fileExists(atPath: app.path) {
            guard Bundle(url: app)?.bundleIdentifier == launcherID else { throw HostError("Launcher path belongs to another application") }
        }
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try fileManager.createDirectory(at: macOS, withIntermediateDirectories: true)
        var info: Object = ["CFBundleIdentifier": launcherID, "CFBundleExecutable": "launcher", "CFBundleName": "Antigravity Powertools",
                            "CFBundlePackageType": "APPL", "LSUIElement": true, "CFBundleVersion": "1"]
        let original = try sourceApp(paths)
        if let iconName = Bundle(url: original)?.infoDictionary?["CFBundleIconFile"] as? String {
            let source = original.appendingPathComponent("Contents/Resources/\(iconName.hasSuffix(".icns") ? iconName : iconName + ".icns")")
            if fileManager.fileExists(atPath: source.path) {
                let target = app.appendingPathComponent("Contents/Resources/icon.icns")
                try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
                try fileManager.copyItem(at: source, to: target)
                info["CFBundleIconFile"] = "icon"
            }
        }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"), options: .atomic)
        let path = paths.installed.appendingPathComponent("bin/powertools-host").path.replacingOccurrences(of: "'", with: "'\\''")
        let script = "#!/bin/sh\nexec '\(path)' --launch \"$@\"\n"
        try Data(script.utf8).write(to: macOS.appendingPathComponent("launcher"), options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macOS.appendingPathComponent("launcher").path)
        return launcherStatus(paths)
    }

    static func manualLaunchCommand(_ paths: Paths) -> String {
        let appPath = (try? sourceApp(paths).path) ?? "/Applications/Antigravity.app"
        let escaped = appPath.replacingOccurrences(of: "'", with: "'\\''")
        return "open -n -a '\(escaped)' --args --remote-debugging-port=0"
    }

    static func launcherStatus(_ paths: Paths) -> Object {
        let app = launcherURL(paths)
        let exists = fileManager.fileExists(atPath: app.path)
        var iconUpToDate = true
        if exists, let original = try? sourceApp(paths),
           let iconName = Bundle(url: original)?.infoDictionary?["CFBundleIconFile"] as? String {
            let source = original.appendingPathComponent("Contents/Resources/\(iconName.hasSuffix(".icns") ? iconName : iconName + ".icns")")
            let target = app.appendingPathComponent("Contents/Resources/icon.icns")
            if let srcData = try? Data(contentsOf: source) {
                if let dstData = try? Data(contentsOf: target) {
                    iconUpToDate = SHA256.hash(data: srcData) == SHA256.hash(data: dstData)
                } else {
                    iconUpToDate = false
                }
            }
        }
        return ["ok": true, "supported": true, "exists": exists, "appPath": app.path,
                "optIn": true, "iconUpToDate": iconUpToDate, "manualCommand": manualLaunchCommand(paths)]
    }

    static func removeLauncher(_ paths: Paths) throws -> Object {
        let app = launcherURL(paths)
        if fileManager.fileExists(atPath: app.path) {
            guard Bundle(url: app)?.bundleIdentifier == launcherID else { throw HostError("Unrecognized launcher") }
            try assertOwned(app, under: paths.home.appendingPathComponent("Applications"))
            try fileManager.removeItem(at: app)
        }
        return launcherStatus(paths)
    }

    static func launch(paths: Paths, settings: Settings) async throws {
        let app = try sourceApp(paths), config = NSWorkspace.OpenConfiguration()
        let bundleID = Bundle(url: app)?.bundleIdentifier ?? ""
        if !bundleID.isEmpty, !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            throw HostError("Antigravity is already running. Quit it first so startup parameters can take effect.")
        }
        var args = ["--remote-debugging-port=0"], env = ProcessInfo.processInfo.environment
        let wasManaged = env["AGY_POWERTOOLS_PROXY_SPEC"] != nil
        for key in Array(env.keys) where key.hasPrefix("ANTIGRAVITY_") || key.hasPrefix("AGY_") || ["NODE_OPTIONS", "ELECTRON_RUN_AS_NODE", "NODE_USE_ENV_PROXY"].contains(key) { env.removeValue(forKey: key) }
        if wasManaged {
            for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy"] { env.removeValue(forKey: key) }
            if let debug = env["GODEBUG"] {
                env["GODEBUG"] = debug.split(separator: ",").filter { $0 != "http2client=0" }.joined(separator: ",")
            }
        }
        if settings.value["proxyEnabled"] as? Bool == true, !text(settings.value["proxyUrl"]).isEmpty {
            let raw = text(settings.value["proxyUrl"]), spec = try ProxyConfiguration(url: raw), bypass = text(settings.value["proxyBypass"])
            args += ["--proxy-server=\(spec.chromiumServer)", "--proxy-bypass-list=\(bypass.replacingOccurrences(of: ",", with: ";"))"]
            for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] { env[key] = raw }
            env["NO_PROXY"] = bypass; env["no_proxy"] = bypass
            env["AGY_POWERTOOLS_PROXY_SPEC"] = "\(raw)|\(bypass)|\(settings.value["proxyForceHttp1"] as? Bool == true ? "h1" : "auto")"
            if settings.value["proxyForceHttp1"] as? Bool == true {
                let previous = (env["GODEBUG"] ?? "").split(separator: ",").filter { !$0.hasPrefix("http2client=") }
                env["GODEBUG"] = (previous.map(String.init) + ["http2client=0"]).joined(separator: ",")
            }
        }
        config.arguments = args; config.environment = env
        _ = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
    }

    static func scheduleRelaunch(paths: Paths, request: Object) throws -> Object {
        let app = try sourceApp(paths), id = UUID().uuidString
        let accountID = text(request["accountId"])
        if !accountID.isEmpty {
            try assertNoExternalClients(appPath: app.path)
        }
        let job = paths.data.appendingPathComponent("native-jobs/\(id).json")
        var payload: Object = [
            "id": id,
            "requestedAt": nowMs(),
            "appPath": app.path,
            "accountId": accountID,
            "expectedEmail": text(request["expectedEmail"]),
            "expectedHash": text(request["expectedHash"]),
        ]
        if let onboarding = request["onboardingSync"] as? Object, !text(onboarding["email"]).isEmpty {
            payload["onboardingSync"] = onboarding
        }
        try writeObject(payload, to: job)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = [paths.installed.appendingPathComponent("bin/powertools-host").path, "--relaunch-worker", job.path]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
        let logURL = paths.data.appendingPathComponent("native-relaunch.log")
        if !fileManager.fileExists(atPath: logURL.path) { fileManager.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let logHandle = try FileHandle(forWritingTo: logURL)
        try logHandle.seekToEnd()
        process.standardError = logHandle
        try process.run()
        return ["ok": true, "relaunching": true, "scheduled": true, "manualRestartRequired": false,
                "manualCommand": manualLaunchCommand(paths), "jobId": id]
    }

    struct ProcessRecord: Equatable {
        let pid: Int32
        let ppid: Int32
        let uid: UInt32
        let isZombie: Bool
        let startedAt: String
        let executable: String
        var identity: String { "\(pid)\0\(startedAt)\0\(executable)" }
    }

    static func parseProcessTable(_ output: String) throws -> [ProcessRecord] {
        // Matches: PID PPID UID STAT "Day Mon DD HH:MM:SS YYYY" EXECUTABLE (under LC_ALL=C)
        let regex = try NSRegularExpression(pattern: "^\\s*(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\S+)\\s+(\\S+\\s+\\S+\\s+\\d+\\s+\\S+\\s+\\d+)\\s+(.+)$")
        var rows: [ProcessRecord] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let ns = rawLine as NSString
            guard let m = regex.firstMatch(in: rawLine, range: NSRange(location: 0, length: ns.length)),
                  let pid = Int32(ns.substring(with: m.range(at: 1))),
                  let ppid = Int32(ns.substring(with: m.range(at: 2))),
                  let uid = UInt32(ns.substring(with: m.range(at: 3))) else {
                throw HostError("Cannot parse macOS process table; aborting relaunch")
            }
            let stat = ns.substring(with: m.range(at: 4))
            let started = ns.substring(with: m.range(at: 5)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let exec = ns.substring(with: m.range(at: 6))
            rows.append(ProcessRecord(pid: pid, ppid: ppid, uid: uid, isZombie: stat.contains("Z"), startedAt: started, executable: exec))
        }
        return rows
    }

    private static func readProcessTable() throws -> [ProcessRecord] {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        let output = try run("/bin/ps", ["-ww", "-axo", "pid=,ppid=,uid=,stat=,lstart=,comm="], environment: env)
        return try parseProcessTable(output)
    }

    private static func excludedSelfTree(in rows: [ProcessRecord], selfPID: Int32) -> Set<Int32> {
        var excluded: Set<Int32> = [selfPID]
        var changed = true
        while changed {
            changed = false
            for row in rows where excluded.contains(row.ppid) && !excluded.contains(row.pid) {
                excluded.insert(row.pid); changed = true
            }
        }
        return excluded
    }

    private static func externalClientTree(in eligible: [ProcessRecord], appPrefix: String) -> (roots: [ProcessRecord], pids: Set<Int32>) {
        var appTree = Set(eligible.filter { $0.executable.hasPrefix(appPrefix) }.map(\.pid))
        var changed = true
        while changed {
            changed = false
            for row in eligible where appTree.contains(row.ppid) && !appTree.contains(row.pid) {
                appTree.insert(row.pid); changed = true
            }
        }
        var roots: [ProcessRecord] = []
        var extPids = Set<Int32>()
        for row in eligible where !appTree.contains(row.pid) {
            let base = URL(fileURLWithPath: row.executable).lastPathComponent
            let isIDE = row.executable.contains("/Antigravity IDE.app/Contents/")
            let isCLI = base == "agy" || base == "antigravity"
            if isIDE || isCLI {
                roots.append(row)
                extPids.insert(row.pid)
            }
        }
        changed = true
        while changed {
            changed = false
            for row in eligible where extPids.contains(row.ppid) && !extPids.contains(row.pid) {
                extPids.insert(row.pid); changed = true
            }
        }
        return (roots, extPids)
    }

    static func externalClientProcesses(
        in rows: [ProcessRecord],
        appPath: String,
        uid: UInt32 = getuid(),
        selfPID: Int32 = getpid()
    ) -> [ProcessRecord] {
        let excluded = excludedSelfTree(in: rows, selfPID: selfPID)
        let eligible = rows.filter { $0.uid == uid && !$0.isZombie && !excluded.contains($0.pid) }
        let appPrefix = appPath.hasSuffix("/") ? appPath + "Contents/" : appPath + "/Contents/"
        return externalClientTree(in: eligible, appPrefix: appPrefix).roots
    }

    private static func assertNoExternalClients(appPath: String) throws {
        let external = externalClientProcesses(in: try readProcessTable(), appPath: appPath)
        guard external.isEmpty else {
            let labels = external.prefix(6).map { row -> String in
                if row.executable.contains("/Antigravity IDE.app/Contents/") { return "Antigravity IDE (PID \(row.pid))" }
                return "\(URL(fileURLWithPath: row.executable).lastPathComponent) CLI (PID \(row.pid))"
            }.joined(separator: ", ")
            throw HostError("External Antigravity clients are running (\(labels)). Quit Antigravity IDE / agy CLI first before switching accounts.")
        }
    }

    static func relatedAntigravityProcesses(
        in rows: [ProcessRecord],
        appPath: String,
        uid: UInt32 = getuid(),
        selfPID: Int32 = getpid(),
        tracked: [String: ProcessRecord] = [:]
    ) -> [ProcessRecord] {
        // Never include the relaunch worker itself or its temporary child processes (e.g. ps).
        let excluded = excludedSelfTree(in: rows, selfPID: selfPID)
        let eligible = rows.filter { $0.uid == uid && !$0.isZombie && !excluded.contains($0.pid) }
        let appPrefix = appPath.hasSuffix("/") ? appPath + "Contents/" : appPath + "/Contents/"
        let extPids = externalClientTree(in: eligible, appPrefix: appPrefix).pids
        var selected: [Int32: ProcessRecord] = [:]
        for row in eligible where !extPids.contains(row.pid) {
            let base = URL(fileURLWithPath: row.executable).lastPathComponent
            let isAppProc = row.executable.hasPrefix(appPrefix)
            let isDetachedEngine = base.hasPrefix("language_server") && row.executable.localizedCaseInsensitiveContains("antigravity")
            if isAppProc || isDetachedEngine || tracked[row.identity] != nil {
                selected[row.pid] = row
            }
        }
        var changed = true
        while changed {
            changed = false
            for row in eligible where !extPids.contains(row.pid) && selected[row.ppid] != nil && selected[row.pid] == nil {
                selected[row.pid] = row; changed = true
            }
        }
        return Array(selected.values)
    }

    private static func isGuiMainProcess(_ row: ProcessRecord, appPath: String) -> Bool {
        let macOSDir = (appPath.hasSuffix("/") ? appPath : appPath + "/") + "Contents/MacOS/"
        guard row.executable.hasPrefix(macOSDir) else { return false }
        return !row.executable.dropFirst(macOSDir.count).contains("/")
    }

    static func clearCredentialUserScope(userData: URL) throws -> Data? {
        let scopeURL = userData.appendingPathComponent("credential-user-scope")
        guard fileManager.fileExists(atPath: scopeURL.path) else { return nil }
        let backup = try Data(contentsOf: scopeURL)
        try fileManager.removeItem(at: scopeURL)
        return backup
    }

    static func restoreCredentialUserScope(_ backup: Data?, userData: URL) throws {
        guard let backup else { return }
        let scopeURL = userData.appendingPathComponent("credential-user-scope")
        try fileManager.createDirectory(at: scopeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fileManager.createFile(atPath: scopeURL.path, contents: backup, attributes: [.posixPermissions: 0o600]) else {
            throw HostError("Cannot restore credential-user-scope")
        }
    }

    static func applyOnboardingSync(_ sync: Object, userData: URL) {
        let email = text(sync["email"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return }
        let storage = userData.appendingPathComponent("app_storage.json")
        guard fileManager.fileExists(atPath: storage.path), var obj = try? readObject(storage) else { return }
        obj["agy.onboarding.lastLoginUsername"] = email
        if let isGcpTos = sync["isGcpTos"] as? Bool {
            obj["agy.onboarding.lastLoginIsGcpTos"] = isGcpTos ? "true" : "false"
        }
        try? writeObject(obj, to: storage)
    }

    static func relaunchWorker(paths: Paths, jobURL: URL) async throws {
        guard jobURL.deletingLastPathComponent().standardizedFileURL == paths.data.appendingPathComponent("native-jobs").standardizedFileURL else { throw HostError("Invalid relaunch job path") }
        let job = try readObject(jobURL)
        guard abs(nowMs() - number(job["requestedAt"])) < 120000 else { throw HostError("Expired relaunch job") }
        let app = try sourceApp(paths)
        guard text(job["appPath"]) == app.path, let bundleID = Bundle(url: app)?.bundleIdentifier else { throw HostError("Relaunch application mismatch") }
        let accountID = text(job["accountId"])
        if !accountID.isEmpty {
            try assertNoExternalClients(appPath: app.path)
        }
        // Let the CDP reply reach the UI before asking the application to quit.
        try await Task.sleep(nanoseconds: 700_000_000)

        var tracked: [String: ProcessRecord] = [:]
        func refreshRunning() throws -> [ProcessRecord] {
            let current = relatedAntigravityProcesses(in: try readProcessTable(), appPath: app.path, tracked: tracked)
            for row in current { tracked[row.identity] = row }
            return current
        }
        _ = try refreshRunning()

        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        for application in applications {
            guard application.terminate() else { throw HostError("Antigravity declined to quit; no credentials were changed") }
        }
        let guiDeadline = nowMs() + 10000
        var running = try refreshRunning()
        while running.contains(where: { isGuiMainProcess($0, appPath: app.path) }) && nowMs() < guiDeadline {
            try await Task.sleep(nanoseconds: 200_000_000)
            running = try refreshRunning()
        }
        guard !running.contains(where: { isGuiMainProcess($0, appPath: app.path) }) else {
            throw HostError("Antigravity did not exit cleanly; no credentials were changed")
        }

        // Wait for remaining helpers / detached language_server processes; send SIGTERM only after verifying
        // (pid, lstart, executable) identity to prevent PID-reuse misfires. Never send SIGKILL.
        var signalled = Set<String>()
        let deadline = nowMs() + 15000
        while !running.isEmpty && nowMs() < deadline {
            if running.contains(where: { isGuiMainProcess($0, appPath: app.path) }) {
                throw HostError("Antigravity restarted while stopping; no credentials were changed")
            }
            let freshTable = try readProcessTable()
            for row in running where !signalled.contains(row.identity) {
                if freshTable.contains(where: { $0.pid == row.pid && !$0.isZombie && $0.uid == getuid() && $0.identity == row.identity }) {
                    _ = kill(row.pid, SIGTERM)
                    signalled.insert(row.identity)
                }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
            running = try refreshRunning()
        }
        guard running.isEmpty else {
            let list = running.map { "\($0.pid) (\(URL(fileURLWithPath: $0.executable).lastPathComponent))" }.joined(separator: ", ")
            throw HostError("Antigravity helper processes are still running (\(list)); no credentials were changed")
        }

        if !accountID.isEmpty {
            let expectedEmail = text(job["expectedEmail"]).lowercased()
            guard validID(accountID), let credential = try Keychain.read(service: "agy-powertools-account", account: accountID),
                  try Keychain.identity(credential) == expectedEmail else { throw HostError("Relaunch credential identity mismatch") }
            let expectedHash = text(job["expectedHash"])
            if !expectedHash.isEmpty && Keychain.credentialHashes(credential).credHash != expectedHash {
                throw HostError("Relaunch credential hash mismatch")
            }
            // Final check before mutating Keychain in case user reopened Antigravity or external IDE/CLI.
            try assertNoExternalClients(appPath: app.path)
            guard try refreshRunning().isEmpty else {
                throw HostError("Antigravity restarted before credential switch; no credentials were changed")
            }
            let previous = try Keychain.read(service: "gemini", account: "antigravity")
            let previousEmail = try previous.map(Keychain.identity)
            var scopeBackup: Data? = nil
            var wroteKeychain = false
            do {
                try Keychain.writeVerified(credential, service: "gemini", account: "antigravity", expectedEmail: expectedEmail, allowCreate: false)
                wroteKeychain = true
                scopeBackup = try clearCredentialUserScope(userData: paths.userData)
                if let onboarding = job["onboardingSync"] as? Object {
                    applyOnboardingSync(onboarding, userData: paths.userData)
                }
            } catch {
                if wroteKeychain, let previous, let previousEmail {
                    do {
                        try Keychain.writeVerified(previous, service: "gemini", account: "antigravity", expectedEmail: previousEmail, allowCreate: false)
                        try restoreCredentialUserScope(scopeBackup, userData: paths.userData)
                    } catch {
                        log("Rollback failed after switch error: \(error.localizedDescription)")
                    }
                }
                throw error
            }
        }
        try await launch(paths: paths, settings: Settings(paths: paths))
        try fileManager.removeItem(at: jobURL)
    }

    static func uninstall(paths: Paths, keepSettings: Bool) throws {
        try assertOwned(paths.installed, under: paths.home.appendingPathComponent(".gemini"))
        guard text(try readObject(paths.installed.appendingPathComponent("plugin.json"))["name"]) == "agy-powertools" else { throw HostError("Unrecognized installed plugin") }
        try stopNativeRuntime(paths)
        var config = try readObject(paths.config), plugins = dict(config["plugins"])
        plugins.removeValue(forKey: "agy-powertools"); config["plugins"] = plugins
        try writeObject(config, to: paths.config)
        _ = try removeLauncher(paths)
        try fileManager.removeItem(at: paths.installed)
        if !keepSettings {
            // Remove only native-host records; legacy account credentials and chat history stay intact.
            for name in ["settings-macos.json", "accounts-macos.json", "native-events", "native-jobs", "native-runtime.json", "native-relaunch.log", "native-install.lock", "native-device.json", "native-quota.json", "native-quota-samples.json", "native-account-timeline.json", "native-fx.json", "native-ssh-peers"] {
                let url = paths.data.appendingPathComponent(name)
                if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            }
        }
        print("Uninstalled Agy Powertools macOS. Conversation history was preserved.")
    }
}
