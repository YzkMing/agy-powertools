import AppKit
import Foundation

@MainActor final class NativeHost {
    private final class Client {
        let connection: CDPConnection
        let origin: String
        var names: [String] = []
        var frame = ""
        var contexts = Set<Int>()
        var scriptID = ""
        var inFlight = Set<Int>()
        var isRemote = false
        var sshHost = ""
        var title = ""
        init(connection: CDPConnection, origin: String) { self.connection = connection; self.origin = origin }
    }
    private final class SwarmClient {
        let connection: CDPConnection
        let url: String
        var scriptID = ""
        init(connection: CDPConnection, url: String) { self.connection = connection; self.url = url }
    }
    let paths: Paths
    let settings: Settings
    private let telemetry: Telemetry
    private let system: MacSystem
    private let sync: UsageSync
    private let ssh: RemoteSSH
    private let quotaTracker: QuotaTracker
    private var auxPane: AuxPaneServer?
    private var sshSyncTask: Task<Void, Never>?
    private var sshSyncAt = 0.0
    private var sshSyncKey = ""
    private var sshSyncErrors: [String: String] = [:]
    private var clients: [String: Client] = [:]
    private var swarmClients: [String: SwarmClient] = [:]
    private var stopped = false
    private var lastError = ""
    private var lastCompatibilityError = ""
    private var customStamp = ""
    private var cssStamp = ""
    private var cssRevision = 0
    private var fxRates: Object = [:]
    private var fxRate = 6.7
    private var fxAt = 0.0
    private var fxAttemptAt = 0.0
    private let http: URLSession

    init(paths: Paths, settings: Settings) throws {
        self.paths = paths; self.settings = settings
        telemetry = Telemetry(paths: paths)
        system = try MacSystem(paths: paths, settings: settings)
        sync = try UsageSync(paths: paths)
        ssh = RemoteSSH(paths: paths)
        quotaTracker = QuotaTracker(paths: paths)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 4
        http = URLSession(configuration: config)
        let currencies = try readObject(Resources.url("currencies.json"))
        fxRates = currencies.mapValues { number(dict($0)["fallback"]) }
        let fxPath = paths.data.appendingPathComponent("native-fx.json")
        if fileManager.fileExists(atPath: fxPath.path) {
            let fx = try readObject(fxPath)
            if (3...15).contains(number(fx["rate"])) { fxRate = number(fx["rate"]) }
            for (code, value) in dict(fx["rates"]) {
                let meta = dict(currencies[code]), rate = number(value)
                if !meta.isEmpty && rate >= number(meta["min"]) && rate <= number(meta["max"]) { fxRates[code] = rate }
            }
            if dict(fx["rates"]).count == currencies.count { fxAt = number(fx["at"]) }
        }
        system.onRelaunch = { [paths] request in try Installation.scheduleRelaunch(paths: paths, request: request) }
    }

    func healthStatus() -> Object {
        let enabled = settings.value["enabled"] as? Bool != false
        let connected = !clients.isEmpty
        return [
            "healthy": connected && lastCompatibilityError.isEmpty,
            "connected": connected,
            "compatibilityError": lastCompatibilityError,
            "lastError": lastError,
            "enabled": enabled,
            "language": text(settings.value["language"]).isEmpty ? "zh-CN" : text(settings.value["language"]),
            "platform": "darwin",
            "host": "swift",
            "mode": "local",
            "manualCommand": Installation.manualLaunchCommand(paths),
            "proxy": system.proxyStatus(),
        ]
    }

    func run() async throws {
        try writeObject(["pid": getpid(), "version": version, "startedAtMs": nowMs()], to: paths.data.appendingPathComponent("native-runtime.json"))
        let env = ProcessInfo.processInfo.environment
        if let portStr = env["ANTIGRAVITY_SIDECAR_WEB_PORT"], let port = Int(portStr), (1...65535).contains(port) {
            let router = AuxPaneRouter(
                token: env["ANTIGRAVITY_SIDECAR_UI_TOKEN"] ?? "",
                preloadJS: AuxPaneRouter.loadPreloadJS(paths: paths),
                getStatus: { [weak self] in self?.healthStatus() ?? ["healthy": false] },
                onRelaunch: { [paths] in try Installation.scheduleRelaunch(paths: paths, request: [:]) }
            )
            auxPane = AuxPaneServer(port: port, router: router)
        }
        if settings.value["currency"] as? String != "USD" { await refreshFXIfNeeded() }
        defer { http.invalidateAndCancel() }
        while !stopped && !Task.isCancelled {
            do {
                try await poll()
                if !lastError.isEmpty { log("Connected to Antigravity"); lastError = "" }
            } catch {
                if lastError != error.localizedDescription { lastError = error.localizedDescription; log(lastError) }
            }
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { break }
        }
        await stop()
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        auxPane?.stop(); auxPane = nil
        sshSyncTask?.cancel()
        ssh.close()
        for client in Array(clients.values) {
            if !client.scriptID.isEmpty { _ = try? await client.connection.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": client.scriptID], timeout: 2) }
            _ = try? await client.connection.evaluate("globalThis.__agyPowertools?.dispose();delete globalThis.__agyPowertoolsHost;delete globalThis.__agyNativeReceive;delete globalThis.__agyResolveRemotePath;delete globalThis.__agyIsRemoteSsh;delete globalThis.__agyRemoteHost;true")
            client.connection.close()
        }
        clients.removeAll()
        for swarm in Array(swarmClients.values) {
            if !swarm.scriptID.isEmpty { _ = try? await swarm.connection.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": swarm.scriptID], timeout: 2) }
            _ = try? await swarm.connection.evaluate("globalThis.__agyLocalization?.apply('en',false);true")
            swarm.connection.close()
        }
        swarmClients.removeAll()
        let record = paths.data.appendingPathComponent("native-runtime.json")
        if let data = try? readObject(record), integer(data["pid"]) == Int(getpid()) { try? fileManager.removeItem(at: record) }
    }

    private func poll() async throws {
        guard fileManager.fileExists(atPath: paths.portFile.path) else { throw HostError("Open the Antigravity Powertools launcher to enable the local debug port") }
        let raw = try String(contentsOf: paths.portFile, encoding: .utf8)
        guard let first = raw.split(separator: "\n").first, let port = Int(first), (1...65535).contains(port) else { throw HostError("Invalid DevToolsActivePort") }
        let (data, response) = try await http.data(from: URL(string: "http://127.0.0.1:\(port)/json/list")!)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let targets = try JSONSerialization.jsonObject(with: data) as? [Object] else { throw HostError("Invalid CDP targets response") }
        var active = Set<String>()
        var activeSwarms = Set<String>()
        var compatError = ""
        for target in targets {
            let id = text(target["id"]), targetType = text(target["type"]), targetURL = text(target["url"])
            guard !id.isEmpty else { continue }
            if targetType == "iframe", targetURL.range(of: "^plugin://swarm--swarm_board-", options: [.regularExpression, .caseInsensitive]) != nil {
                activeSwarms.insert(id)
                if let swarm = swarmClients[id], !swarm.connection.closed, swarm.url == targetURL {
                    await checkSwarm(swarm)
                    continue
                }
                swarmClients.removeValue(forKey: id)?.connection.close()
                if let socketURL = URL(string: text(target["webSocketDebuggerUrl"])), socketURL.host == "127.0.0.1" || socketURL.host == "localhost" {
                    await attachSwarm(id: id, socket: socketURL, url: targetURL)
                }
                continue
            }
            guard targetType == "page", let url = URL(string: targetURL),
                  url.scheme == "https", ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host ?? "") else { continue }
            active.insert(id)
            if let client = clients[id], !client.connection.closed {
                client.title = text(target["title"])
                let compatibility = try await client.connection.evaluate("globalThis.__agyCompatibilityError||''")
                if !text(compatibility).isEmpty { compatError = text(compatibility); throw HostError(compatError) }
                // Self-heal if the renderer reloaded or lost its Powertools mount without closing CDP.
                let needsRestore = try await client.connection.evaluate(
                    "location.origin===\(try json(client.origin))&&(!globalThis.__agyPowertools||globalThis.__agyPowertools.status?.healthy===false)&&!globalThis.__agyNativeBootPending&&!globalThis.__agyPowertoolsPending&&document.readyState!=='loading'"
                ) as? Bool == true
                if needsRestore && !client.names.isEmpty {
                    let restored = try NativeSource.build(origin: client.origin, names: client.names, paths: paths, settings: settings, fxRate: fxRate, fxRates: fxRates,
                                                          isRemote: client.isRemote, sshHost: client.sshHost)
                    _ = try await client.connection.evaluate(restored)
                    log("Restored native UI")
                }
                continue
            }
            guard let socketURL = URL(string: text(target["webSocketDebuggerUrl"])), socketURL.host == "127.0.0.1" || socketURL.host == "localhost" else { continue }
            let origin = "\(url.scheme!)://\(url.host!)\(url.port.map { ":\($0)" } ?? "")"
            try await attach(id: id, socket: socketURL, origin: origin, title: text(target["title"]))
        }
        lastCompatibilityError = compatError
        for id in Array(clients.keys) where !active.contains(id) { clients.removeValue(forKey: id)?.connection.close() }
        for id in Array(swarmClients.keys) where !activeSwarms.contains(id) { swarmClients.removeValue(forKey: id)?.connection.close() }
        let nextStamp = stamp(paths.data.appendingPathComponent("custom-i18n.json"))
        if nextStamp != customStamp { customStamp = nextStamp; try await broadcastSettings() }
        let nextCSSStamp = stamp(paths.data.appendingPathComponent("custom.css"))
        if nextCSSStamp != cssStamp { cssStamp = nextCSSStamp; cssRevision += 1; try await broadcastSettings() }
    }

    private func attachSwarm(id: String, socket: URL, url: String) async {
        let connection = CDPConnection(url: socket), swarm = SwarmClient(connection: connection, url: url)
        do {
            connection.onClose = { [weak self, weak swarm] in
                if self?.swarmClients[id] === swarm { self?.swarmClients.removeValue(forKey: id) }
            }
            let source = try NativeSource.swarmI18n(paths: paths, settings: settings)
            _ = try? await connection.send("Page.enable")
            if let registered = try? await connection.send("Page.addScriptToEvaluateOnNewDocument", ["source": source]) {
                swarm.scriptID = text(registered["identifier"])
            }
            swarmClients[id] = swarm
            _ = try await connection.evaluate(source)
        } catch {
            swarmClients.removeValue(forKey: id)
            connection.close()
        }
    }

    private func checkSwarm(_ swarm: SwarmClient) async {
        do {
            let enabled = settings.value["enabled"] as? Bool != false
            let wantLang = enabled ? text(settings.value["language"]) : "en"
            let state = dict(try await swarm.connection.evaluate("({ready:Boolean(globalThis.__agyLocalization),lang:globalThis.__agyLocalization?.language||''})"))
            if state["ready"] as? Bool != true {
                let source = try NativeSource.swarmI18n(paths: paths, settings: settings)
                _ = try await swarm.connection.evaluate(source)
            } else if text(state["lang"]) != wantLang {
                let pack = try NativeSource.locale(wantLang)
                let custom = try NativeSource.custom(paths: paths, language: wantLang)
                _ = try await swarm.connection.evaluate("globalThis.__agyLocalePack=\(try json(pack));globalThis.__agyCustomI18n=\(try json(custom));globalThis.__agyLocalization?.apply(\(try json(wantLang)),false);true")
            }
        } catch {
            swarm.connection.close()
        }
    }

    private func attach(id: String, socket: URL, origin: String, title: String) async throws {
        let connection = CDPConnection(url: socket), client = Client(connection: connection, origin: origin)
        do {
            let probe = dict(try await connection.evaluate(Self.windowProbe))
            guard probe["hub"] as? Bool == true else { connection.close(); return }
            client.title = text(probe["title"]).isEmpty ? title : text(probe["title"])
            let parsedHost = SSHConfiguration.titleHost(client.title)
            client.isRemote = probe["ssh"] as? Bool == true || SSHConfiguration.remoteTitle(client.title)
            client.sshHost = text(probe["host"]).isEmpty ? (parsedHost ?? "") : try SSHConfiguration.destination(text(probe["host"]))
            let tree = try await connection.send("Page.getFrameTree")
            client.frame = text(dict(dict(tree["frameTree"])["frame"])["id"])
            connection.onEvent = { [weak self, weak client] event in
                guard let self, let client else { return }
                await self.event(event, client: client)
            }
            connection.onClose = { [weak self, weak client] in
                if self?.clients[id] === client { self?.clients.removeValue(forKey: id) }
            }
            _ = try await connection.send("Runtime.enable")
            _ = try await connection.send("Runtime.addBinding", ["name": "__agyPowertoolsNativeHost"])
            _ = try await connection.send("Page.enable")
            let extracted = try await connection.evaluate("""
                fetch('/main.js').then(async r=>{
                  if(!r.ok)throw Error('Cannot read native UI bundle');
                  const s=await r.text();
                  if(s.length>33554432)throw Error('Native UI bundle exceeds 32 MB');
                  const set=new Set();
                  const re=/(?:\\b(?:var|const|let)\\s+|[,;])([A-Za-z_$][\\w$]*)\\s*=/g;
                  for(const m of s.matchAll(re))set.add(m[1]);
                  return [...set].sort();
                })
                """)
            let names = (extracted as? [String]) ?? []
            guard !names.isEmpty else { throw HostError("No native component declarations found") }
            client.names = names
            let injected = try NativeSource.build(origin: origin, names: names, paths: paths, settings: settings, fxRate: fxRate, fxRates: fxRates,
                                                  isRemote: client.isRemote, sshHost: client.sshHost)
            let registered = try await connection.send("Page.addScriptToEvaluateOnNewDocument", ["source": injected])
            client.scriptID = text(registered["identifier"])
            clients[id] = client
            _ = try await connection.evaluate(injected)
            log(client.isRemote ? "Attached SSH window: \(client.sshHost)" : "Attached native UI")
        } catch {
            clients.removeValue(forKey: id)
            connection.close()
            throw error
        }
    }

    private func event(_ event: Object, client: Client) async {
        let method = text(event["method"]), params = dict(event["params"])
        if method == "Runtime.executionContextCreated" {
            let context = dict(params["context"]), aux = dict(context["auxData"])
            if text(context["origin"]) == client.origin, aux["isDefault"] as? Bool == true, text(aux["frameId"]) == client.frame { client.contexts.insert(integer(context["id"])) }
            return
        }
        if method == "Runtime.executionContextDestroyed" { client.contexts.remove(integer(params["executionContextId"])); return }
        if method == "Runtime.executionContextsCleared" { client.contexts.removeAll(); return }
        guard method == "Runtime.bindingCalled", text(params["name"]) == "__agyPowertoolsNativeHost", client.contexts.contains(integer(params["executionContextId"])) else { return }
        let payload = text(params["payload"])
        guard payload.utf8.count <= 512 * 1024, let request = try? object(Data(payload.utf8)), let id = request["id"] as? Int,
              !client.inFlight.contains(id), client.inFlight.count < 64 else { return }
        client.inFlight.insert(id)
        defer { client.inFlight.remove(id) }
        let reply: Object
        do { reply = try await dispatch(request, client: client) }
        catch { reply = ["error": error.localizedDescription] }
        do {
            _ = try await client.connection.evaluate("globalThis.__agyNativeReceive?.(\(id),\(try json(reply)));true", context: integer(params["executionContextId"]))
        } catch { if !client.connection.closed { log("Could not deliver native response: \(error.localizedDescription)") } }
    }

    private static let windowProbe = """
    (async()=>{
      const remote=globalThis.sshRemote;
      let host='';
      if(remote?.kind==='ssh'&&typeof remote.getState==='function'){
        try{const state=await remote.getState();host=typeof state?.currentHost==='string'?state.currentHost.trim():'';}catch{}
      }
      return{hub:Boolean(globalThis.electronNative||globalThis.createFileRoute),ssh:remote?.kind==='ssh',host,title:document.title||''};
    })()
    """

    private func remoteHost(_ client: Client) async throws -> String? {
        let probe = dict(try await client.connection.evaluate(Self.windowProbe))
        let title = text(probe["title"]).isEmpty ? client.title : text(probe["title"])
        let parsed = SSHConfiguration.titleHost(title)
        let remote = probe["ssh"] as? Bool == true || SSHConfiguration.remoteTitle(title)
        // An unresolved remote window must never read the local machine's conversations.
        if client.isRemote && !remote { throw HostError("SSH window state is not ready") }
        if !remote { return nil }
        let host = text(probe["host"]).isEmpty ? (parsed ?? "") : text(probe["host"])
        guard !host.isEmpty else { throw HostError("Cannot identify the SSH window's current host") }
        let verified = try SSHConfiguration.destination(host)
        if !client.isRemote || client.sshHost != verified {
            _ = try await client.connection.evaluate("globalThis.__agyIsRemoteSsh=true;globalThis.__agyRemoteHost=\(try json(verified));true")
        }
        client.isRemote = true
        client.sshHost = verified
        return client.sshHost
    }

    private func dispatch(_ request: Object, client: Client) async throws -> Object {
        let method = text(request["method"])
        guard settings.value["enabled"] as? Bool == true || method.hasPrefix("settings.") || method == "i18n.pack" || method.hasPrefix("customCss.") || method.hasPrefix("update.") else { throw HostError("Powertools is disabled") }
        let needsHost = !method.hasPrefix("settings.") && method != "i18n.pack" && !method.hasPrefix("update.")
        let host = needsHost ? try await remoteHost(client) : nil
        if let host {
            if method == "quota.observe" { return ["estimates": [], "skipped": true, "isRemoteSsh": true] }
            if method.hasPrefix("accounts.") {
                if method == "accounts.list" || method == "accounts.syncActive" {
                    return ["isRemoteSsh": true, "activeId": "", "accounts": [], "vaultSupported": false]
                }
                if method == "accounts.autoSwitchCandidate" { return ["candidate": null, "candidates": [], "cooldownRemainingMs": 0, "isRemoteSsh": true] }
                throw HostError("Local Keychain account switching is unavailable in SSH windows")
            }
            if method == "proxy.status" { return ["isRemoteSsh": true, "canRelaunch": false, "configured": false, "reason": "ssh-remote"] }
            if method.hasPrefix("proxy.") || method.hasPrefix("launcher.") || method.hasPrefix("sync.") {
                throw HostError("Configure local proxy, launchers and device sync in a local Antigravity window")
            }
            if method.hasPrefix("file.") { return try await remoteFile(request, client: client, host: host) }
        }
        switch method {
        case "settings.get": return settings.value
        case "settings.set":
            let value = try settings.set(dict(request["settings"]))
            if value["syncEnabled"] as? Bool != true { sshSyncTask?.cancel() }
            if value["currency"] as? String != "USD" { await refreshFXIfNeeded() }
            try await broadcastSettings()
            return value
        case "settings.reset":
            let value = try settings.reset(); try await broadcastSettings(); return value
        case "settings.export": return settings.export()
        case "settings.import":
            let value = try settings.importPayload(request["payload"] ?? request["data"])
            try await broadcastSettings(); return value
        case "i18n.pack":
            let language = text(request["language"])
            return ["pack": try NativeSource.locale(language), "custom": try NativeSource.custom(paths: paths, language: language)]
        case "customCss.get", "customCss.set":
            let url = paths.data.appendingPathComponent("custom.css")
            if method == "customCss.set" {
                guard let css = request["css"] as? String, css.utf8.count <= 256 * 1024 else { throw HostError("Custom CSS must be text within 256 KB") }
                try Data(css.utf8).write(to: url, options: .atomic)
                cssStamp = stamp(url); cssRevision += 1
                try await broadcastSettings()
            }
            let css = try NativeSource.customCSS(paths: paths)
            return ["ok": true, "css": css, "path": url.path, "bytes": css.utf8.count, "maxBytes": 256 * 1024,
                    "enabled": settings.value["customCssEnabled"] as? Bool == true,
                    "active": settings.value["enabled"] as? Bool == true && settings.value["customCssEnabled"] as? Bool == true,
                    "revision": cssRevision]
        case "session.conversationPath":
            if let host { return try await ssh.call(host: host, method: "conversationPath", params: ["conversationId": text(request["conversationId"])]) }
            return ["ok": true, "path": try await telemetry.conversationPath(text(request["conversationId"]))]
        case "session.exportMarkdown":
            if let host { return try await ssh.call(host: host, method: "exportMarkdown", params: request.filter { !["id", "method"].contains($0.key) }) }
            return ["snapshot": try await telemetry.exportSnapshot(text(request["conversationId"])), "title": text(request["title"]),
                    "options": ["includeTools": request["includeTools"] as? Bool == true, "includeThinking": request["includeThinking"] as? Bool == true]]
        case "autoAllow.log":
            log("Auto-allow: \(text(dict(request["entry"])["action"]))")
            return ["ok": true]
        case "state":
            let id = text(request["conversationId"])
            if settings.value["currency"] as? String != "USD" { await refreshFXIfNeeded() }
            if let host {
                let remote = try await ssh.call(host: host, method: "snapshot", params: ["conversationId": id, "execution": request["execution"] ?? null])
                return remote.merging(["settings": settings.value, "fxRate": fxRate, "fxRates": fxRates, "isRemoteSsh": true, "sshHost": host]) { _, new in new }
            }
            let (snapshot, revision) = try await telemetry.snapshot(id, execution: dict(request["execution"]))
            return ["snapshot": snapshot, "settings": settings.value, "fxRate": fxRate, "fxRates": fxRates, "stateRev": revision]
        case "subagents.stats":
            if let host {
                let reply = try await ssh.call(host: host, method: "snapshots", params: ["conversationIds": request["conversationIds"] ?? []])
                return reply.merging(["pricingMode": text(settings.value["pricingMode"]), "isRemoteSsh": true]) { _, new in new }
            }
            var snapshots: Object = [:]
            for id in Set(request["conversationIds"] as? [String] ?? []).prefix(64) {
                let (snapshot, _) = try await telemetry.snapshot(id, includeSessions: false)
                snapshots[id] = snapshot
            }
            return ["snapshots": snapshots, "pricingMode": text(settings.value["pricingMode"])]
        case "dashboard":
            if let host {
                var data = try await ssh.call(host: host, method: "dashboard", params: ["force": request["force"] as? Bool == true], force: request["force"] as? Bool == true)
                if settings.value["currency"] as? String != "USD" { await refreshFXIfNeeded() }
                data["isRemoteSsh"] = true; data["sshHost"] = host
                data["pricingMode"] = text(settings.value["pricingMode"]); data["fxRate"] = fxRate; data["fxRates"] = fxRates
                data["accountEmails"] = []; data["quotaSamples"] = []; data["devices"] = []; data["localDevice"] = null
                return data
            }
            return try await dashboard(request)
        case "sessions.search":
            guard settings.value["sessionSearch"] as? Bool == true else { throw HostError("Session search is disabled") }
            if let host { return try await ssh.call(host: host, method: "search", params: request.filter { !["id", "method"].contains($0.key) }) }
            return try await telemetry.search(request)
        case "quota.observe": return try await observeQuota(request)
        case "proxy.status": return system.proxyStatus()
        case "proxy.test": return await system.testProxy(text(request["proxyUrl"]).isEmpty ? text(settings.value["proxyUrl"]) : text(request["proxyUrl"]))
        case "proxy.detect": return try await system.detectProxies()
        case "proxy.relaunch": return try Installation.scheduleRelaunch(paths: paths, request: [:])
        case "launcher.macStatus": return Installation.launcherStatus(paths)
        case "launcher.macCreate": return try Installation.createLauncher(paths)
        case "launcher.macRemove": return try Installation.removeLauncher(paths)
        case "launcher.macReveal": NSWorkspace.shared.activateFileViewerSelecting([Installation.launcherURL(paths)]); return ["ok": true]
        case "sync.status": return try await syncStatus()
        case "sync.run":
            let value = try await dashboard(request.merging(["force": true]) { _, new in new }, forceSync: true)
            let status = dict(value["syncStatus"]), error = text(status["lastError"])
            return ["ok": error.isEmpty, "error": error, "status": status]
        case "update.status": return ["status": "idle", "currentVersion": version]
        case "update.autoCheck", "update.dismiss": return ["status": "disabled", "reason": "native-distribution"]
        default:
            if method.hasPrefix("file.") { return try await system.file(method, request: request) }
            if method.hasPrefix("accounts.") {
                let reply = try await system.accounts(method, request: request)
                if method == "accounts.syncActive", reply["canRecordQuota"] as? Bool == true {
                    let confirmed = text(reply["confirmedQuotaEmail"])
                    if !confirmed.isEmpty {
                        quotaTracker.recordAccount(confirmed, knownAccountCount: objects(reply["accounts"]).count)
                    }
                }
                return reply
            }
            throw HostError("Unsupported native operation: \(method)")
        }
    }

    private func remoteFile(_ request: Object, client: Client, host: String) async throws -> Object {
        guard settings.value["fileContextMenu"] as? Bool == true else { throw HostError("File actions are disabled") }
        let method = text(request["method"])
        if method == "file.openWithList" { return ["ok": true, "sshUnsupported": true, "apps": []] }
        guard method == "file.path" || method == "file.attach" else {
            throw HostError("Cannot open or copy a file from SSH host \(host) as a local file; use Copy path or a remote reference")
        }
        let uri = text(request["uri"])
        let path = text(try await client.connection.evaluate("globalThis.__agyResolveRemotePath(\(try json(uri)))"))
        guard path.hasPrefix("/") else { throw HostError("Invalid remote file path") }
        if method == "file.path" { return ["ok": true, "path": path] }
        let isDirectory = request["isDirectory"] as? Bool == true
        return ["ok": true, "mode": "mention", "kind": isDirectory ? "directory" : "file", "uri": uri, "path": path,
                "name": URL(fileURLWithPath: path).lastPathComponent, "isDirectory": isDirectory]
    }

    private func syncStatus() async throws -> Object {
        sshStatus(try await sync.status(settings: settings.value))
    }

    private func sshStatus(_ base: Object) -> Object {
        var status = base
        let hosts = base["sshHosts"] as? [String] ?? []
        let errors = hosts.compactMap { host in sshSyncErrors[host].map { "\(host): \($0)" } }
        status["sshSyncing"] = sshSyncTask != nil
        status["lastSshSyncAtMs"] = sshSyncAt
        status["lastError"] = errors.joined(separator: "; ")
        return status
    }

    private func refreshSSHUsage(wait: Bool) async throws {
        guard settings.value["syncEnabled"] as? Bool == true else { return }
        let hosts = try SSHConfiguration.hosts(text(settings.value["syncSshHosts"]))
        guard !hosts.isEmpty else { return }
        let key = hosts.joined(separator: "\0") + "|\(settings.value["syncPrivacyMode"] as? Bool == true)"
        if let task = sshSyncTask {
            if wait {
                await task.value
                if sshSyncKey != key { try await refreshSSHUsage(wait: true) }
            }
            return
        }
        if !wait, sshSyncKey == key, nowMs() - sshSyncAt < 300000 { return }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.sshSyncTask = nil }
            var errors: [String: String] = [:]
            await withTaskGroup(of: (String, String?).self) { group in
                for host in hosts.prefix(4) {
                    group.addTask { @MainActor in (host, await self.collectSSHUsage(host, force: wait)) }
                }
                var next = min(4, hosts.count)
                for await (host, error) in group {
                    if let error { errors[host] = error }
                    if next < hosts.count && !Task.isCancelled {
                        let host = hosts[next]; next += 1
                        group.addTask { @MainActor in (host, await self.collectSSHUsage(host, force: wait)) }
                    }
                }
            }
            guard !Task.isCancelled, !self.stopped else { return }
            self.sshSyncErrors = errors
            self.sshSyncKey = key
            self.sshSyncAt = nowMs()
        }
        sshSyncTask = task
        if wait { await task.value }
    }

    private func collectSSHUsage(_ host: String, force: Bool) async -> String? {
        do {
            let data = try await ssh.call(host: host, method: "dashboard", params: ["force": force], force: force)
            guard !stopped, !Task.isCancelled else { return nil }
            guard settings.value["syncEnabled"] as? Bool == true,
                  try SSHConfiguration.hosts(text(settings.value["syncSshHosts"])).contains(host) else { return nil }
            try await sync.recordSSH(host: host, dashboard: data, settings: settings.value)
            return nil
        } catch { return error.localizedDescription }
    }

    private func sshSyncErrorPrefix() -> String {
        switch text(settings.value["language"]) {
        case "zh-CN": return "SSH 同步错误："
        case "zh-TW": return "SSH 同步錯誤："
        default: return "SSH sync error: "
        }
    }

    private func dashboard(_ request: Object, forceSync: Bool = false) async throws -> Object {
        try await refreshSSHUsage(wait: forceSync)
        var value = try await telemetry.dashboard(force: request["force"] as? Bool == true)
        value["requests"] = objects(value["requests"]).map { row in
            var item = row
            if text(item["accountEmail"]).isEmpty {
                item["accountEmail"] = quotaTracker.emailAt(number(row["timestampMs"]))
            }
            return item
        }
        var data = try await sync.merge(value, settings: settings.value, force: forceSync)
        let status = sshStatus(dict(data["syncStatus"]))
        data["syncStatus"] = status
        if !text(status["lastError"]).isEmpty { data["notice"] = sshSyncErrorPrefix() + text(status["lastError"]) }
        if settings.value["currency"] as? String != "USD" { await refreshFXIfNeeded() }
        let email = text(request["accountKey"]).lowercased()
        data["isRemoteSsh"] = false; data["fxRate"] = fxRate; data["fxRates"] = fxRates; data["pricingMode"] = text(settings.value["pricingMode"])
        data["quotaSamples"] = quotaTracker.samples(accountKey: email)
        data["activeAccountEmail"] = email
        data["accountEmails"] = Array(Set(objects(data["requests"]).map { text($0["accountEmail"]) }.filter { !$0.isEmpty })).sorted()
        return data
    }

    private func observeQuota(_ request: Object) async throws -> Object {
        let email = text(request["accountKey"]).lowercased(), groups = objects(request["groups"])
        let cachedDash = (try? await telemetry.dashboard(force: false)) ?? [:]
        let requests = objects(cachedDash["requests"])
        let pricingMode = text(settings.value["pricingMode"]).isEmpty ? "promo" : text(settings.value["pricingMode"])
        let knownAccounts = objects(system.accountState["accounts"]).count
        return try quotaTracker.observe(
            groups: groups,
            requests: requests,
            accountKey: email,
            pricingMode: pricingMode,
            knownAccountCount: knownAccounts
        )
    }

    private func broadcastFXRate() async {
        for client in Array(clients.values) where !client.connection.closed {
            _ = try? await client.connection.evaluate("globalThis.__agyFxRate=\(fxRate);globalThis.__agyFxRates=\(try json(fxRates));globalThis.__agyPowertoolsSetFxRate?.(\(fxRate),\(try json(fxRates)));true")
        }
    }

    private func refreshFXIfNeeded(force: Bool = false) async {
        let now = nowMs()
        if !force && now - fxAt <= 12 * 3600000 { return }
        if !force && now - fxAttemptAt < 5 * 60000 { return }
        fxAttemptAt = now
        do {
            let session = try system.networkSession()
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(from: URL(string: "https://open.er-api.com/v6/latest/USD")!)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HostError("Exchange rate request failed") }
            let fetched = dict(try object(data)["rates"])
            let currencies = try readObject(Resources.url("currencies.json"))
            var next: Object = [:]
            for (code, item) in currencies {
                let meta = dict(item), rate = number(fetched[code])
                guard rate >= number(meta["min"]) && rate <= number(meta["max"]) else { throw HostError("Invalid \(code) exchange rate") }
                next[code] = rate
            }
            fxRates = next; fxRate = number(next["CNY"]); fxAt = nowMs()
            try writeObject(["rate": fxRate, "rates": next, "at": fxAt], to: paths.data.appendingPathComponent("native-fx.json"))
            await broadcastFXRate()
        } catch {
            log("FX refresh skipped (using \(fxRate)): \(error.localizedDescription)")
        }
    }

    private func broadcastSettings() async throws {
        let enabled = settings.value["enabled"] as? Bool != false
        let language = enabled ? text(settings.value["language"]) : "en"
        let pack = try NativeSource.locale(language)
        let custom = try NativeSource.custom(paths: paths, language: language)
        let css = try NativeSource.customCSS(paths: paths)
        let active = enabled && settings.value["customCssEnabled"] as? Bool == true
        let expr = "globalThis.__agyApplyCustomCss?.(\(try json(css)),\(active),\(cssRevision));globalThis.__agyLocalePack=\(try json(pack));globalThis.__agyCustomI18n=\(try json(custom));globalThis.__agyLocalization?.apply(\(try json(language)),false);true"
        for client in Array(clients.values) {
            _ = try? await client.connection.evaluate(expr)
        }
        for swarm in Array(swarmClients.values) {
            _ = try? await swarm.connection.evaluate(expr)
        }
    }
}
