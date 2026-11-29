import Darwin
import Foundation

struct AuxHTTPResponse {
    let status: Int
    let contentType: String
    let body: Data
}

@MainActor final class AuxPaneRouter {
    private let token: String
    private let preloadJS: String
    private let getStatus: () async -> Object
    private let onRelaunch: () async throws -> Object

    init(token: String, preloadJS: String, getStatus: @escaping () async -> Object, onRelaunch: @escaping () async throws -> Object) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preloadJS = preloadJS
        self.getStatus = getStatus
        self.onRelaunch = onRelaunch
    }

    static func timingSafeEqual(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8), rhs = Array(b.utf8)
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in lhs.indices { diff |= lhs[i] ^ rhs[i] }
        return diff == 0
    }

    private func authorized(headers: [String: String], queryToken: String?) -> Bool {
        guard !token.isEmpty else { return false }
        let provided = headers["x-sidecar-token"] ?? queryToken ?? ""
        return Self.timingSafeEqual(provided, token)
    }

    func handle(method: String, target: String, headers: [String: String]) async -> AuxHTTPResponse {
        let comps = URLComponents(string: "http://127.0.0.1\(target.hasPrefix("/") ? target : "/" + target)")
        let path = comps?.path ?? "/"
        let queryToken = comps?.queryItems?.first(where: { $0.name == "token" })?.value

        if method == "GET" && path == "/preload.js" {
            return AuxHTTPResponse(status: 200, contentType: "application/javascript; charset=utf-8", body: Data(preloadJS.utf8))
        }
        if method == "GET" && path == "/" {
            let status = await getStatus()
            let html = Self.renderHTML(language: text(status["language"]))
            return AuxHTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
        }
        guard authorized(headers: headers, queryToken: queryToken) else {
            return AuxHTTPResponse(status: 401, contentType: "application/json; charset=utf-8", body: Data("{\"error\":\"unauthorized\"}".utf8))
        }
        if method == "GET" && path == "/api/status" {
            var status = await getStatus()
            status["version"] = version
            let data = (try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])) ?? Data("{}".utf8)
            return AuxHTTPResponse(status: 200, contentType: "application/json; charset=utf-8", body: data)
        }
        if method == "POST" && path == "/api/relaunch" {
            do {
                let result = try await onRelaunch()
                let data = (try? JSONSerialization.data(withJSONObject: result.merging(["ok": true]) { _, new in new })) ?? Data("{\"ok\":true}".utf8)
                return AuxHTTPResponse(status: 200, contentType: "application/json; charset=utf-8", body: data)
            } catch {
                let err = (try? json(["ok": false, "error": error.localizedDescription])) ?? "{\"ok\":false}"
                return AuxHTTPResponse(status: 500, contentType: "application/json; charset=utf-8", body: Data(err.utf8))
            }
        }
        return AuxHTTPResponse(status: 404, contentType: "text/plain; charset=utf-8", body: Data("Not found".utf8))
    }

    static func loadPreloadJS(paths: Paths) -> String {
        let candidates = [
            paths.appData.appendingPathComponent("lib/node_modules/sidecar_sdk/preload.js"),
            paths.home.appendingPathComponent(".gemini/antigravity/lib/node_modules/sidecar_sdk/preload.js"),
        ]
        for url in candidates where fileManager.fileExists(atPath: url.path) {
            if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        }
        return ""
    }

    static func renderHTML(language: String) -> String {
        let lang = ["zh-CN", "zh-TW", "en"].contains(language) ? language : "en"
        return """
        <!doctype html>
        <html lang="\(lang)">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <title>Powertools</title>
          <script src="/preload.js"></script>
          <style>
            :root { color-scheme: light dark; }
            * { box-sizing: border-box; }
            [hidden] { display: none !important; }
            body { margin: 0; padding: 16px; background: var(--background, #fafafa); color: var(--foreground, #1f2328); font: 13px/1.5 -apple-system, BlinkMacSystemFont, sans-serif; }
            .card { border: 1px solid var(--border, rgba(127,127,127,.22)); background: var(--card, rgba(127,127,127,.05)); border-radius: 12px; padding: 16px; display: flex; flex-direction: column; gap: 12px; }
            .badge { font-size: 12px; font-weight: 500; color: var(--muted-foreground, #667085); }
            h1 { margin: 0; font-size: 15px; font-weight: 600; }
            p { margin: 0; color: var(--muted-foreground, #57606a); }
            .actions { display: flex; flex-wrap: wrap; gap: 8px; }
            button { border: 1px solid var(--border, rgba(127,127,127,.28)); background: transparent; color: inherit; border-radius: 8px; padding: 6px 12px; font: inherit; cursor: pointer; }
            button.primary { background: var(--primary, #2563eb); color: var(--primary-foreground, #fff); border-color: transparent; }
            button:disabled { opacity: .6; cursor: default; }
            pre { margin: 0; padding: 10px; border-radius: 8px; background: rgba(127,127,127,.1); overflow-x: auto; font-size: 11px; user-select: all; }
            .msg { font-size: 12px; color: var(--muted-foreground, #57606a); }
          </style>
        </head>
        <body>
          <div class="card">
            <div class="badge" id="badge">Agy Powertools macOS · Swift</div>
            <h1 id="title">Powertools</h1>
            <p id="desc"></p>
            <div class="actions">
              <button class="primary" id="relaunch" hidden></button>
              <button id="copyCmd" hidden></button>
              <button id="copyDiag"></button>
            </div>
            <pre id="cmd" hidden></pre>
            <div class="msg" id="msg" hidden></div>
          </div>
          <script>
            (() => {
              const token = new URLSearchParams(location.search).get('token') || '';
              const headers = token ? { 'x-sidecar-token': token } : {};
              const copy = {
                'zh-CN': {
                  activeTitle: 'Powertools 原生宿主运行正常',
                  activeDesc: 'Swift 原生宿主已接入当前窗口，左侧栏 Powertools 面板与原生增强功能已启用。',
                  upgradeTitle: '请通过直启入口重启 Antigravity 以启用 Powertools',
                  upgradeDesc: '当前窗口未开启本地调试端口（直接打开原版图标时会出现）。点击下方按钮可带参数重启，或退出后打开 ~/Applications/Antigravity Powertools.app。',
                  proxyTitle: '代理配置尚未生效，请重启 Antigravity',
                  proxyDesc: '已配置免 TUN 本地代理，点击下方按钮可带代理参数重启客户端。',
                  disabledTitle: 'Powertools 当前已暂停',
                  disabledDesc: '可在左侧栏 Powertools 设置页中重新开启总开关。',
                  compatTitle: '检测到界面兼容异常',
                  relaunch: '带参数重启启用',
                  relaunchProxy: '带代理重启启用',
                  relaunching: '正在重启 Antigravity…',
                  copyCmd: '复制启动命令',
                  copied: '已复制',
                  copyDiag: '复制诊断信息'
                },
                'zh-TW': {
                  activeTitle: 'Powertools 原生宿主運行正常',
                  activeDesc: 'Swift 原生宿主已接入目前視窗，左側欄 Powertools 面板與原生增強功能已啟用。',
                  upgradeTitle: '請透過直啟入口重新啟動 Antigravity 以啟用 Powertools',
                  upgradeDesc: '目前視窗未開啟本機偵錯連接埠。點擊下方按鈕可帶參數重啟，或退出後打開 ~/Applications/Antigravity Powertools.app。',
                  proxyTitle: '代理設定尚未生效，請重新啟動 Antigravity',
                  proxyDesc: '已設定免 TUN 本機代理，點擊下方按鈕可帶代理參數重啟用戶端。',
                  disabledTitle: 'Powertools 目前已暫停',
                  disabledDesc: '可在左側欄 Powertools 設定頁中重新開啟總開關。',
                  compatTitle: '偵測到介面相容異常',
                  relaunch: '帶參數重啟啟用',
                  relaunchProxy: '帶代理重啟啟用',
                  relaunching: '正在重新啟動 Antigravity…',
                  copyCmd: '複製啟動指令',
                  copied: '已複製',
                  copyDiag: '複製診斷資訊'
                },
                en: {
                  activeTitle: 'Powertools Native Host is Active',
                  activeDesc: 'The Swift native host is connected and Powertools enhancements are active in this window.',
                  upgradeTitle: 'Restart Antigravity to Enable Powertools',
                  upgradeDesc: 'Local debugging port is not enabled in this session. Click Relaunch below or open ~/Applications/Antigravity Powertools.app after quitting Antigravity.',
                  proxyTitle: 'Proxy Configuration Pending Restart',
                  proxyDesc: 'A local proxy is configured but not yet active in this window. Click below to relaunch with proxy flags.',
                  disabledTitle: 'Powertools is Paused',
                  disabledDesc: 'Re-enable Powertools from the Powertools Settings panel in the sidebar.',
                  compatTitle: 'Compatibility Error Detected',
                  relaunch: 'Relaunch with Debug Port',
                  relaunchProxy: 'Relaunch with Proxy',
                  relaunching: 'Relaunching Antigravity…',
                  copyCmd: 'Copy Launch Command',
                  copied: 'Copied',
                  copyDiag: 'Copy Diagnostics'
                }
              };
              let latest = {};
              const el = id => document.getElementById(id);
              function t() { return copy[latest.language] || copy['\(lang)'] || copy.en; }
              function render(st) {
                latest = st || {};
                const c = t();
                el('badge').textContent = 'Agy Powertools macOS ' + (st.version || '') + ' · Swift';
                el('copyCmd').textContent = c.copyCmd;
                el('copyDiag').textContent = c.copyDiag;
                const proxyPending = st.proxy && st.proxy.configured && !st.proxy.active;
                if (st.compatibilityError) {
                  el('title').textContent = c.compatTitle;
                  el('desc').textContent = st.compatibilityError;
                  el('relaunch').hidden = true;
                } else if (st.enabled === false) {
                  el('title').textContent = c.disabledTitle;
                  el('desc').textContent = c.disabledDesc;
                  el('relaunch').hidden = true;
                } else if (st.healthy && !proxyPending) {
                  el('title').textContent = c.activeTitle;
                  el('desc').textContent = c.activeDesc;
                  el('relaunch').hidden = true;
                } else if (proxyPending) {
                  el('title').textContent = c.proxyTitle;
                  el('desc').textContent = c.proxyDesc;
                  el('relaunch').textContent = c.relaunchProxy;
                  el('relaunch').hidden = false;
                } else {
                  el('title').textContent = c.upgradeTitle;
                  el('desc').textContent = c.upgradeDesc;
                  el('relaunch').textContent = c.relaunch;
                  el('relaunch').hidden = false;
                }
                const showCmd = Boolean(st.manualCommand && (!st.healthy || proxyPending));
                el('cmd').hidden = !showCmd;
                el('copyCmd').hidden = !showCmd;
                if (showCmd) el('cmd').textContent = st.manualCommand;
              }
              async function poll() {
                try {
                  const res = await fetch('/api/status' + (token ? '?token=' + encodeURIComponent(token) : ''), { headers });
                  if (res.ok) render(await res.json());
                } catch {}
              }
              el('relaunch').addEventListener('click', async () => {
                const c = t();
                el('relaunch').disabled = true;
                el('msg').hidden = false;
                el('msg').textContent = c.relaunching;
                try {
                  const res = await fetch('/api/relaunch' + (token ? '?token=' + encodeURIComponent(token) : ''), { method: 'POST', headers });
                  const data = await res.json();
                  if (!res.ok || !data.ok) throw new Error(data.error || 'Relaunch failed');
                } catch (e) {
                  el('msg').textContent = e.message;
                  el('relaunch').disabled = false;
                }
              });
              el('copyCmd').addEventListener('click', async () => {
                if (!latest.manualCommand) return;
                await navigator.clipboard.writeText(latest.manualCommand).catch(() => {});
                el('copyCmd').textContent = t().copied;
                setTimeout(() => { el('copyCmd').textContent = t().copyCmd; }, 1500);
              });
              el('copyDiag').addEventListener('click', async () => {
                await navigator.clipboard.writeText(JSON.stringify(latest, null, 2)).catch(() => {});
                el('copyDiag').textContent = t().copied;
                setTimeout(() => { el('copyDiag').textContent = t().copyDiag; }, 1500);
              });
              poll();
              setInterval(poll, 3000);
            })();
          </script>
        </body>
        </html>
        """
    }
}

@MainActor final class AuxPaneServer {
    private let router: AuxPaneRouter
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?

    init?(port: Int, router: AuxPaneRouter) {
        guard (1...65535).contains(port) else { return nil }
        self.router = router
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(sock, 16) == 0 else {
            Darwin.close(sock)
            return nil
        }
        _ = fcntl(sock, F_SETFL, O_NONBLOCK)
        self.fd = sock
        let reader = DispatchSource.makeReadSource(fileDescriptor: sock, queue: .main)
        reader.setEventHandler { [weak self] in self?.acceptPending() }
        reader.resume()
        self.source = reader
    }

    private func acceptPending() {
        while fd >= 0 {
            let client = accept(fd, nil, nil)
            if client < 0 { break }
            // On macOS/BSD, accepted sockets inherit O_NONBLOCK from the listener; restore blocking mode with timeout.
            let clientFlags = fcntl(client, F_GETFL, 0)
            if clientFlags >= 0 { _ = fcntl(client, F_SETFL, clientFlags & ~O_NONBLOCK) }
            var nosig: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
            Task.detached { [router] in
                defer { Darwin.close(client) }
                var tv = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var received = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                let headerEnd = Data("\r\n\r\n".utf8)
                while received.count < 16384 {
                    let count = recv(client, &chunk, chunk.count, 0)
                    if count <= 0 { break }
                    received.append(contentsOf: chunk[0..<count])
                    if received.range(of: headerEnd) != nil { break }
                }
                guard !received.isEmpty else { return }
                let raw = String(decoding: received, as: UTF8.self)
                let lines = raw.components(separatedBy: "\r\n")
                guard let first = lines.first else { return }
                let parts = first.split(separator: " ")
                guard parts.count >= 2 else { return }
                let method = String(parts[0]), target = String(parts[1])
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if line.isEmpty { break }
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                let reply = await router.handle(method: method, target: target, headers: headers)
                let reason = reply.status == 200 ? "OK" : reply.status == 401 ? "Unauthorized" : reply.status == 404 ? "Not Found" : "Error"
                let head = "HTTP/1.1 \(reply.status) \(reason)\r\nContent-Type: \(reply.contentType)\r\nContent-Length: \(reply.body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                var payload = Data(head.utf8)
                payload.append(reply.body)
                payload.withUnsafeBytes { ptr in
                    guard let base = ptr.baseAddress else { return }
                    var sent = 0
                    while sent < payload.count {
                        let n = send(client, base.advanced(by: sent), payload.count - sent, 0)
                        if n <= 0 { break }
                        sent += n
                    }
                }
            }
        }
    }

    func stop() {
        source?.cancel()
        source = nil
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}
