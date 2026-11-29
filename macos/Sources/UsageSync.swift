import Foundation
import CryptoKit

actor UsageSync {
    private let paths: Paths
    private let deviceID: String
    private var lastExport = 0.0

    init(paths: Paths) throws {
        self.paths = paths
        let path = paths.data.appendingPathComponent("native-device.json")
        if fileManager.fileExists(atPath: path.path) {
            let id = text(try readObject(path)["deviceId"])
            guard validID(id) else { throw HostError("Invalid native device identity") }
            deviceID = id
        } else {
            deviceID = UUID().uuidString.lowercased()
            try writeObject(["deviceId": deviceID], to: path)
        }
    }

    func status(settings: Object) throws -> Object {
        let hosts = try SSHConfiguration.hosts(text(settings["syncSshHosts"]))
        return ["enabled": settings["syncEnabled"] as? Bool == true, "deviceId": deviceID, "deviceName": name(settings),
                "syncDir": text(settings["syncDir"]), "sshHosts": hosts, "discoveredSshHosts": try SSHConfiguration.discover(paths: paths),
                "lastExportAtMs": lastExport, "privacyMode": settings["syncPrivacyMode"] as? Bool == true,
                "agentPrompt": "在本机 Powertools 中启用用量同步，SSH 主机设为 \(hosts.joined(separator: ", "))，共享目录设为 \(text(settings["syncDir"]))。远端无需安装插件，需已有支持 node:sqlite 的 Node.js 或 agy-node。"]
    }

    private func name(_ settings: Object) -> String {
        text(settings["syncDeviceName"]).isEmpty ? ProcessInfo.processInfo.hostName : text(settings["syncDeviceName"])
    }

    private func sshDeviceID(_ host: String) -> String {
        "ssh-" + SHA256.hash(data: Data(host.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func peerRequests(_ requests: [Object], privacy: Bool) -> [Object] {
        let keys = Set(["id", "conversationId", "timestampMs", "stepIndex", "model", "role", "kind", "inputTokens", "cacheReadTokens", "outputTokens", "thinkingTokens", "responseTokens", "ttftMs", "streamingMs", "durationMs", "tpsDurationMs", "tps", "wholeTps", "tpsMode", "status", "retries", "error", "retryErrors", "accountEmail"])
        let cutoff = nowMs() - 90 * 86400000
        return requests.filter { number($0["timestampMs"]) >= cutoff }.prefix(20000).map { item in
            var row = item.filter { keys.contains($0.key) }
            if privacy {
                // Keep anonymization idempotent when a cached peer is exported again.
                let rawID = text(row["conversationId"])
                if !rawID.hasPrefix("anon-") {
                    row["conversationId"] = "anon-" + SHA256.hash(data: Data(rawID.utf8)).map { String(format: "%02x", $0) }.joined()
                }
                row["error"] = ""; row["retryErrors"] = []
            }
            return row
        }
    }

    func recordSSH(host: String, dashboard: Object, settings: Object) throws {
        let host = try SSHConfiguration.destination(host), id = sshDeviceID(host)
        let privacy = settings["syncPrivacyMode"] as? Bool == true
        let snapshot: Object = ["format": "agy-powertools-usage-sync", "schemaVersion": 1, "deviceId": id,
                                "deviceName": String(host.prefix(64)), "kind": "ssh", "privacyMode": privacy,
                                "updatedAtMs": nowMs(), "truncated": dashboard["truncated"] as? Bool == true,
                                "requests": peerRequests(objects(dashboard["requests"]), privacy: privacy)]
        try writeObject(snapshot, to: paths.data.appendingPathComponent("native-ssh-peers/\(id).json"))
    }

    func merge(_ dashboard: Object, settings: Object, force: Bool = false) throws -> Object {
        var result = dashboard
        let baseStatus = try status(settings: settings), deviceName = name(settings)
        let device: Object = ["deviceId": deviceID, "deviceName": deviceName, "isLocal": true]
        var local = objects(dashboard["requests"]).map { $0.merging(["deviceId": deviceID, "deviceName": deviceName, "isRemotePeer": false]) { _, new in new } }
        result["devices"] = [device]; result["localDevice"] = device
        result["requests"] = local; result["syncStatus"] = baseStatus
        guard settings["syncEnabled"] as? Bool == true else { return result }
        let hosts = try SSHConfiguration.hosts(text(settings["syncSshHosts"]))
        let rawDir = text(settings["syncDir"])
        guard !rawDir.isEmpty || !hosts.isEmpty else { throw HostError("Configure a shared directory or SSH hosts first") }
        let directory: URL?
        if rawDir.isEmpty { directory = nil }
        else {
            guard rawDir.hasPrefix("/") else { throw HostError("Shared sync directory must be absolute") }
            let target = URL(fileURLWithPath: rawDir).standardizedFileURL
            guard target.path != "/", target.path != paths.home.path, target.path != paths.appData.path,
                  !target.path.hasPrefix(paths.appData.path + "/"), target.path != paths.installed.path,
                  !target.path.hasPrefix(paths.installed.path + "/") else { throw HostError("Choose a dedicated shared sync folder") }
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            directory = target
        }
        let exportDue = force || nowMs() - lastExport >= 15000
        let privacy = settings["syncPrivacyMode"] as? Bool == true
        if let directory, exportDue {
            let snapshot: Object = ["format": "agy-powertools-usage-sync", "schemaVersion": 1, "deviceId": deviceID,
                                    "deviceName": deviceName, "kind": "device", "privacyMode": privacy,
                                    "updatedAtMs": nowMs(), "requests": peerRequests(local, privacy: privacy)]
            try writeObject(snapshot, to: directory.appendingPathComponent("device-\(deviceID).json"))
            lastExport = nowMs()
        }
        // Prefer the latest directly collected SSH snapshot over a shared copy of the same device.
        var files: [URL] = []
        let privatePeers = paths.data.appendingPathComponent("native-ssh-peers")
        for host in hosts {
            let file = privatePeers.appendingPathComponent("\(sshDeviceID(host)).json")
            if fileManager.fileExists(atPath: file.path) { files.append(file) }
        }
        if let directory {
            files += try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey])
                .filter { ($0.lastPathComponent.hasPrefix("device-") || $0.lastPathComponent.hasPrefix("ssh-")) && $0.pathExtension == "json" && $0.lastPathComponent != "device-\(deviceID).json" }
        }
        guard files.count <= 64 else { throw HostError("Sync sources contain more than 64 device snapshots") }
        var devices = [device], peers: [Object] = [], seen = Set([deviceID])
        for file in files {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, (values.fileSize ?? 0) <= 32 * 1024 * 1024 else { throw HostError("Unsafe or oversized sync snapshot: \(file.lastPathComponent)") }
            let peer = try readObject(file), id = text(peer["deviceId"])
            guard text(peer["format"]) == "agy-powertools-usage-sync", integer(peer["schemaVersion"]) == 1, validID(id) else { throw HostError("Invalid sync snapshot: \(file.lastPathComponent)") }
            guard seen.insert(id).inserted else { continue }
            let peerName = String(text(peer["deviceName"]).prefix(64)), cutoff = nowMs() - 90 * 86400000
            for item in objects(peer["requests"]).prefix(20000) {
                guard !text(item["id"]).isEmpty, number(item["timestampMs"]) >= cutoff, number(item["timestampMs"]) <= nowMs() + 86400000,
                      ["inputTokens", "cacheReadTokens", "outputTokens"].allSatisfy({
                          guard let value = item[$0] as? NSNumber else { return false }
                          return value.doubleValue.isFinite && value.doubleValue >= 0
                      }) else { throw HostError("Invalid peer usage record") }
                local.append(item.merging(["deviceId": id, "deviceName": peerName, "isRemotePeer": true]) { _, new in new })
            }
            if local.count > 20000 {
                local = Array(local.sorted { number($0["timestampMs"]) > number($1["timestampMs"]) }.prefix(20000))
                result["truncated"] = true
            }
            if peer["truncated"] as? Bool == true { result["truncated"] = true }
            devices.append(["deviceId": id, "deviceName": peerName, "isLocal": false])
            peers.append(["deviceId": id, "deviceName": peerName, "updatedAtMs": peer["updatedAtMs"] ?? null])
            if let directory, exportDue, file.deletingLastPathComponent() == privatePeers {
                var exported = peer
                exported["requests"] = peerRequests(objects(peer["requests"]), privacy: privacy)
                exported["privacyMode"] = privacy
                try writeObject(exported, to: directory.appendingPathComponent("\(id).json"))
            }
        }
        var unique: [String: Object] = [:]
        for row in local {
            let key = text(row["id"])
            if unique[key] == nil || row["isRemotePeer"] as? Bool == false { unique[key] = row }
        }
        result["requests"] = unique.values.sorted { number($0["timestampMs"]) > number($1["timestampMs"]) }
        result["totalRequests"] = unique.count; result["devices"] = devices
        result["syncStatus"] = baseStatus.merging(["peers": peers, "peerCount": peers.count, "lastExportAtMs": lastExport]) { _, new in new }
        return result
    }
}
