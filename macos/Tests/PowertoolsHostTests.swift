import Foundation
import SQLite3
import XCTest
@testable import PowertoolsHost

final class PowertoolsHostTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("agy-pt-swift-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    private func makePaths() throws -> Paths {
        let fakeHome = tempRoot.appendingPathComponent("home")
        let appData = fakeHome.appendingPathComponent(".gemini/antigravity")
        let userData = fakeHome.appendingPathComponent("Library/Application Support/Antigravity")
        try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userData, withIntermediateDirectories: true)
        return Paths(env: [
            "ANTIGRAVITY_APP_DATA_DIR": appData.path,
            "ANTIGRAVITY_USER_DATA_DIR": userData.path,
            "ANTIGRAVITY_CDP_PORT_FILE": userData.appendingPathComponent("DevToolsActivePort").path,
        ], home: fakeHome)
    }

    // MARK: - Protobuf Helpers

    private func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return Data(out)
    }

    private func fieldVarint(_ field: Int, _ value: UInt64) -> Data {
        encodeVarint(UInt64(field << 3)) + encodeVarint(value)
    }

    private func fieldBytes(_ field: Int, _ data: Data) -> Data {
        encodeVarint(UInt64((field << 3) | 2)) + encodeVarint(UInt64(data.count)) + data
    }

    private func fieldString(_ field: Int, _ value: String) -> Data {
        fieldBytes(field, Data(value.utf8))
    }

    private func encodeTimestamp(seconds: UInt64, nanos: UInt64 = 0) -> Data {
        fieldVarint(1, seconds) + (nanos > 0 ? fieldVarint(2, nanos) : Data())
    }

    private func createSyntheticConversationDB(at url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER, step_payload BLOB);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        // Generation 0: has executionModelEnum = 1532 and modelEnum = 1532 (execution)
        let usage0 = fieldVarint(2, 1000) + fieldVarint(5, 3000) + fieldVarint(3, 500) + fieldVarint(9, 100) + fieldVarint(10, 400)
        let reqEntry0 = fieldString(1, "request_id") + fieldString(2, "req-exec-0")
        let chat0 = fieldVarint(3, 1532) + fieldBytes(4, usage0) + fieldBytes(11, encodeTimestamp(seconds: 1)) +
            fieldBytes(12, encodeTimestamp(seconds: 2)) + fieldBytes(20, reqEntry0) + fieldString(21, "Gemini 4 Neon (High)")
        let planner0 = fieldBytes(60, fieldVarint(1, 1532))
        let gen0 = fieldBytes(1, chat0) + fieldBytes(2, encodeVarint(0) + encodeVarint(1)) + fieldBytes(3, planner0) + fieldString(4, "exec-1")

        // Generation 1: omits executionModelEnum, uses modelEnum = 1402 -> should backfill role = "planner"
        let usage1 = fieldVarint(2, 200) + fieldVarint(5, 800) + fieldVarint(3, 250)
        let reqEntry1 = fieldString(1, "request_id") + fieldString(2, "req-plan-1")
        let chat1 = fieldVarint(3, 1402) + fieldBytes(4, usage1) + fieldBytes(11, encodeTimestamp(seconds: 1)) +
            fieldBytes(12, encodeTimestamp(seconds: 1)) + fieldBytes(20, reqEntry1) + fieldString(21, "Claude Opus 5.5 (High)")
        let gen1 = fieldBytes(1, chat1) + fieldBytes(2, encodeVarint(2)) + fieldString(4, "exec-1")

        // Insert gen_metadata
        for (idx, blob) in [(0, gen0), (1, gen1)] {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", -1, &stmt, nil), SQLITE_OK)
            sqlite3_bind_int(stmt, 1, Int32(idx))
            blob.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }

        // Insert steps 0, 1, 2 plus compaction checkpoint step 3 (step_type=23, status=3)
        let stepMeta0 = fieldBytes(1, encodeTimestamp(seconds: 1_700_000_000))
        let stepMeta2 = fieldBytes(1, encodeTimestamp(seconds: 1_700_000_010))
        let cpUsage = fieldVarint(1, 1532) + fieldVarint(2, 400) + fieldVarint(3, 150) + fieldVarint(5, 600) + fieldString(7, "req-cp-3")
        let stepMeta3 = fieldBytes(1, encodeTimestamp(seconds: 1_700_000_020)) +
            fieldBytes(8, encodeTimestamp(seconds: 1_700_000_025)) + fieldBytes(9, cpUsage)
        let cpPayload = fieldBytes(30, fieldString(5, "Summary of earlier work"))

        let rows: [(Int, Data, Int, Int, Data?)] = [
            (0, stepMeta0, 1, 3, nil),
            (1, stepMeta0, 2, 3, nil),
            (2, stepMeta2, 2, 3, nil),
            (3, stepMeta3, 23, 3, cpPayload),
        ]
        for (idx, meta, stepType, status, payload) in rows {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, metadata, step_type, status, step_payload) VALUES (?, ?, ?, ?, ?)", -1, &stmt, nil), SQLITE_OK)
            sqlite3_bind_int(stmt, 1, Int32(idx))
            meta.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(meta.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            sqlite3_bind_int(stmt, 3, Int32(stepType))
            sqlite3_bind_int(stmt, 4, Int32(status))
            if let payload {
                payload.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(stmt, 5, raw.baseAddress, Int32(payload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
    }

    // MARK: - 1. NativeSource & Locale Packs

    func testAllSupportedLocalesLoadCleanly() throws {
        let supported = ["zh-CN", "zh-TW", "en", "fr", "ja", "ko", "de", "es", "ru", "vi", "pt-BR", "tr", "th"]
        for lang in supported {
            let loaded = try NativeSource.locale(lang)
            if ["zh-CN", "zh-TW", "en"].contains(lang) {
                XCTAssertTrue(loaded is NSNull, "\(lang) should return NSNull")
            } else {
                let pack = try XCTUnwrap(loaded as? Object, "\(lang) should parse into a JSON object")
                XCTAssertEqual(text(pack["lang"]), lang)
                XCTAssertFalse(dict(pack["entries"]).isEmpty, "\(lang) entries should not be empty")
                XCTAssertFalse(dict(pack["uiEntries"]).isEmpty, "\(lang) uiEntries should not be empty")
                XCTAssertNotNil(pack["patterns"] as? [Any], "\(lang) patterns should be an array")
            }
        }
        XCTAssertThrowsError(try NativeSource.locale("xx-INVALID"))
    }

    func testNormalizeJSObjectLiteralPreservesStrings() throws {
        let js = """
        {
          lang: "de",
          note: "keep: { unquoted: 1, }, intact",
          nested: { a: [1, 2,], b: true, },
        }
        """
        let normalized = NativeSource.normalizeJSObjectLiteral(js)
        let parsed = try object(Data(normalized.utf8))
        XCTAssertEqual(text(parsed["lang"]), "de")
        XCTAssertEqual(text(parsed["note"]), "keep: { unquoted: 1, }, intact")
        XCTAssertEqual(dict(parsed["nested"])["b"] as? Bool, true)
    }

    func testNativeSourceDeclarationsAndBuild() throws {
        let names = try NativeSource.declarations("var foo=1,bar=2;const baz=3;let qux=4;")
        XCTAssertEqual(names, ["bar", "baz", "foo", "qux"])
        XCTAssertThrowsError(try NativeSource.declarations("console.log(123)"))

        let paths = try makePaths()
        let settings = try Settings(paths: paths)
        let bundle = try NativeSource.build(origin: "https://localhost:1234", names: names, paths: paths, settings: settings, fxRate: 7.1)
        XCTAssertTrue(bundle.contains("globalThis.__agyHostCapabilities={host:'swift'"))
        XCTAssertTrue(bundle.contains("globalThis.__agyNativeReceive"))
    }

    func testNativeBundleExecutesSessionAndMarkdownPresentation() throws {
        let paths = try makePaths()
        let settings = try Settings(paths: paths)
        let source = try NativeSource.build(origin: "https://localhost:1234", names: [], paths: paths, settings: settings, fxRate: 7.1)
        let script = """
        const vm = require('node:vm');
        const assert = require('node:assert/strict');
        const replies = new Map();
        const window = {}; window.top = window;
        const context = vm.createContext({
          window, location: {origin: 'https://localhost:1234'}, document: {}, setTimeout() {},
          __agyPowertoolsNativeHost() {}, __agyPowertoolsReceive(id, reply) {replies.set(id, reply);}
        });
        vm.runInContext(\(try json(source)), context);
        const snapshot = {conversationId: 'fixture', steps: [
          {step_index: 0, type: 'USER_INPUT', content: 'Export example'},
          {step_index: 1, type: 'PLANNER_RESPONSE', content: 'Visible reply', thinking: 'Reasoning detail'}
        ]};
        context.__agyPowertoolsHost(JSON.stringify({id: 1, method: 'state'}));
        context.__agyNativeReceive(1, {snapshot, settings: {}, fxRate: 7.1, stateRev: 'rev'});
        assert.equal(replies.get(1).error, undefined);
        assert.equal(replies.get(1).turns[0].prompt, 'Export example');
        context.__agyPowertoolsHost(JSON.stringify({id: 2, method: 'session.exportMarkdown'}));
        context.__agyNativeReceive(2, {snapshot, title: 'Example', options: {includeThinking: true}});
        const exported = replies.get(2);
        assert.equal(exported.error, undefined);
        assert.equal(exported.ok, true);
        assert.match(exported.markdown, /Visible reply/);
        assert.match(exported.markdown, /Reasoning detail/);
        assert.match(exported.filename, /^Example-.*[.]md$/);
        """
        let url = tempRoot.appendingPathComponent("native-bundle-test.cjs")
        try script.write(to: url, atomically: true, encoding: .utf8)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", url.path]
        process.standardOutput = output; process.standardError = output
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: result, as: UTF8.self))
    }

    func testMarkdownSnapshotHydratesTruncatedContent() async throws {
        let paths = try makePaths()
        let logs = paths.appData.appendingPathComponent("brain/export-example/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let compact: [Object] = [["step_index": 0, "type": "USER_INPUT", "content": "Short", "truncated_fields": ["content"]],
                                 ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "Reply"]]
        let full: [Object] = [["step_index": 0, "type": "USER_INPUT", "content": "Complete prompt"]]
        for (name, steps) in [("transcript.jsonl", compact), ("transcript_full.jsonl", full)] {
            let data = try steps.map { try json($0) }.joined(separator: "\n") + "\n"
            try data.write(to: logs.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let telemetry = Telemetry(paths: paths)
        let exported = try await telemetry.exportSnapshot("export-example")
        XCTAssertEqual(text(objects(exported["steps"]).first?["content"]), "Complete prompt")
        let ordinary = try await telemetry.snapshot("export-example", includeSessions: false).0
        XCTAssertEqual(text(objects(ordinary["steps"]).first?["content"]), "Short")
    }

    // MARK: - 2. Settings Validation & Export/Import

    func testSettingsValidationAndPortableExportImport() throws {
        let paths = try makePaths()
        let settings = try Settings(paths: paths)

        // Disallowed native toggles
        XCTAssertThrowsError(try settings.set(["macAutoRelaunch": true]))
        XCTAssertThrowsError(try settings.set(["autoCheckUpdates": true]))
        XCTAssertThrowsError(try settings.set(["autoInstallUpdates": true]))
        // Invalid values
        XCTAssertThrowsError(try settings.set(["language": "klingon"]))
        XCTAssertThrowsError(try settings.set(["userBubbleColor": "red"]))
        XCTAssertThrowsError(try settings.set(["syncDir": "relative/path"]))
        XCTAssertThrowsError(try settings.set(["pasteCollapseThreshold": 50]))
        XCTAssertThrowsError(try settings.set(["proxyUrl": "ftp://127.0.0.1:21"]))

        // Valid updates persist & normalize SSH hosts
        let updated = try settings.set([
            "language": "ja",
            "currency": "CNY",
            "proxyUrl": "http://alice:secret@127.0.0.1:7890",
            "syncSshHosts": "box-a, box-b; box-a",
        ])
        XCTAssertEqual(text(updated["syncSshHosts"]), "box-a, box-b")

        // Export strips non-portable keys (including enabled & syncSshHosts) and proxy auth
        let exported = settings.export()
        XCTAssertEqual(exported["strippedProxyAuth"] as? Bool, true)
        let exportedSettings = dict(exported["settings"])
        XCTAssertNil(exportedSettings["enabled"])
        XCTAssertNil(exportedSettings["syncSshHosts"])
        XCTAssertNil(exportedSettings["syncDir"])
        XCTAssertNil(exportedSettings["syncEnabled"])
        XCTAssertNil(exportedSettings["multiAccount"])
        XCTAssertNil(exportedSettings["macAutoRelaunch"])
        XCTAssertEqual(text(exportedSettings["proxyUrl"]), "http://127.0.0.1:7890")

        // Import applies portable settings, strips proxy credentials, and skips non-portable keys
        let importResult = try settings.importPayload([
            "format": "agy-powertools-settings",
            "schemaVersion": 1,
            "settings": [
                "language": "fr",
                "enabled": false,
                "syncSshHosts": "evil-host",
                "proxyUrl": "socks5://bob:pw@127.0.0.1:1080",
            ],
        ])
        XCTAssertEqual(text(dict(importResult["settings"])["language"]), "fr")
        XCTAssertEqual(dict(importResult["settings"])["enabled"] as? Bool, true)
        XCTAssertEqual(text(dict(importResult["settings"])["syncSshHosts"]), "box-a, box-b")
        XCTAssertEqual(text(dict(importResult["settings"])["proxyUrl"]), "socks5://127.0.0.1:1080")
        let skipped = Set(importResult["skippedKeys"] as? [String] ?? [])
        XCTAssertTrue(skipped.contains("enabled"))
        XCTAssertTrue(skipped.contains("syncSshHosts"))

        // Invalid import format rejected
        XCTAssertThrowsError(try settings.importPayload(["format": "wrong", "schemaVersion": 1, "settings": [:]]))
    }

    // MARK: - 3. Protobuf, SQLite DatabaseReader, and Telemetry

    func testProtoDecodeAndErrors() throws {
        let nested = fieldString(1, "hello") + fieldVarint(2, 42)
        let data = fieldVarint(1, 123456) + fieldBytes(2, nested) + fieldBytes(3, encodeVarint(1) + encodeVarint(2) + encodeVarint(3))
        let proto = try Proto(data)
        XCTAssertEqual(proto.number(1), 123456)
        XCTAssertEqual(try proto.nested(2).string(1), "hello")
        XCTAssertEqual(try proto.nested(2).number(2), 42)
        XCTAssertEqual(try proto.packed(3), [1, 2, 3])

        // Truncated varint & truncated length-delimited field should throw
        XCTAssertThrowsError(try Proto(Data([0x08, 0x80])))
        XCTAssertThrowsError(try Proto(Data([0x12, 0x05, 0x01, 0x02])))
    }

    func testDatabaseReaderAndTelemetryEventsRoleBackfill() throws {
        let dbURL = tempRoot.appendingPathComponent("conv-1.db")
        try createSyntheticConversationDB(at: dbURL)

        let snap = try DatabaseReader.read(dbURL)
        XCTAssertEqual(snap.generations.count, 2)
        XCTAssertEqual(snap.checkpointSteps, [3])
        XCTAssertEqual(snap.checkpointRequests.count, 1)

        let events = Telemetry.events(snap, conversationID: "conv-1")
        XCTAssertEqual(events.count, 3)

        let execEvent = try XCTUnwrap(events.first { text($0["id"]) == "req-exec-0" })
        XCTAssertEqual(text(execEvent["role"]), "execution")
        XCTAssertEqual(number(execEvent["cacheHitPercent"]), 75.0)
        XCTAssertEqual(text(execEvent["tpsMode"]), "stream")

        let planEvent = try XCTUnwrap(events.first { text($0["id"]) == "req-plan-1" })
        XCTAssertEqual(text(planEvent["role"]), "planner")

        let cpEvent = try XCTUnwrap(events.first { text($0["id"]) == "req-cp-3" })
        XCTAssertEqual(text(cpEvent["kind"]), "compaction")
        XCTAssertEqual(text(cpEvent["model"]), "Gemini 4 Neon (High)")
    }

    func testTelemetrySnapshotSearchAndCorruptDBIsolation() async throws {
        let paths = try makePaths()
        let convDir = paths.appData.appendingPathComponent("conversations")
        let brainDir = paths.appData.appendingPathComponent("brain/conv-alpha")
        let logsDir = brainDir.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        try createSyntheticConversationDB(at: convDir.appendingPathComponent("conv-alpha.db"))
        // Write a corrupt DB alongside the valid DB to verify dashboard() isolates it
        try Data("not-a-sqlite-db".utf8).write(to: convDir.appendingPathComponent("conv-corrupt.db"))

        let transcript = """
        {"type":"USER_INPUT","step_index":0,"content":"<USER_REQUEST>Build native macOS client</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","step_index":1,"content":"Here is code:\\n```swift\\nlet magicNeedle = 42\\n```"}
        {"incomplete_trailing_append":
        """
        try Data(transcript.utf8).write(to: logsDir.appendingPathComponent("transcript.jsonl"))
        try Data("- [x] Compile Swift\n- [ ] Ship\n".utf8).write(to: brainDir.appendingPathComponent("task.md"))

        let telemetry = Telemetry(paths: paths)
        let (snap, rev) = try await telemetry.snapshot("conv-alpha")
        XCTAssertFalse(rev.isEmpty)
        XCTAssertEqual(objects(snap["steps"]).count, 2)
        XCTAssertEqual(text(dict(snap["task"])["markdown"]).contains("Compile Swift"), true)
        XCTAssertEqual(objects(dict(snap["database"])["generations"]).count, 2)

        // Search across transcript text and code block
        let searchResult = try await telemetry.search(["query": "magicNeedle", "scope": "code"])
        let hits = objects(searchResult["results"])
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(text(hits[0]["conversationId"]), "conv-alpha")
        XCTAssertEqual(text(hits[0]["kind"]), "code")

        // Dashboard should still succeed with conv-alpha even though conv-corrupt.db is unreadable
        let dash = try await telemetry.dashboard(force: true)
        let reqs = objects(dash["requests"])
        XCTAssertTrue(reqs.contains { text($0["conversationId"]) == "conv-alpha" })
    }

    // MARK: - 4. SSH, Proxy & Keychain Identity

    func testSSHConfigurationValidationAndTitleParsing() throws {
        XCTAssertEqual(try SSHConfiguration.destination(" dev-box.internal "), "dev-box.internal")
        XCTAssertThrowsError(try SSHConfiguration.destination("-oProxyCommand=evil"))
        XCTAssertThrowsError(try SSHConfiguration.destination("host;rm -rf /"))

        XCTAssertEqual(try SSHConfiguration.hosts("alpha, beta; alpha\ngamma"), ["alpha", "beta", "gamma"])
        let seventeen = (1...17).map { "h\($0)" }.joined(separator: ",")
        XCTAssertThrowsError(try SSHConfiguration.hosts(seventeen))

        XCTAssertEqual(SSHConfiguration.titleHost("Workspace (SSH: gpu-node-1)"), "gpu-node-1")
        XCTAssertEqual(SSHConfiguration.titleHost("Project [SSH: prod.example]"), "prod.example")
        XCTAssertNil(SSHConfiguration.titleHost("Local Workspace"))
        XCTAssertTrue(SSHConfiguration.remoteTitle("Foo (SSH: bar)"))
        XCTAssertEqual(SSHConfiguration.shellQuote("a'b"), "'a'\\''b'")
    }

    func testProxyConfigurationAndKeychainIdentity() throws {
        let socks = try ProxyConfiguration(url: "socks5h://user:pass@127.0.0.1:1080")
        XCTAssertEqual(socks.chromiumServer, "socks5://127.0.0.1:1080")
        XCTAssertEqual(socks.dictionary["SOCKSEnable"] as? Int, 1)
        XCTAssertEqual(socks.dictionary["SOCKSUser"] as? String, "user")

        XCTAssertThrowsError(try ProxyConfiguration(url: "http://127.0.0.1:7890/path?x=1"))

        let rawJSON = Data("{\"id_token_email\":\"Alice@Example.com\"}".utf8)
        XCTAssertEqual(try Keychain.identity(rawJSON), "alice@example.com")

        let goKeyring = Data(("go-keyring-base64:" + rawJSON.base64EncodedString()).utf8)
        XCTAssertEqual(try Keychain.identity(goKeyring), "alice@example.com")

        let nested = Data("{\"token\":\"\(rawJSON.base64EncodedString())\"}".utf8)
        XCTAssertEqual(try Keychain.identity(nested), "alice@example.com")

        XCTAssertThrowsError(try Keychain.identity(Data("{\"foo\":\"bar\"}".utf8)))
    }

    // MARK: - 5. UsageSync Merge & Privacy

    func testUsageSyncSharedDirMergeAndPrivacyMode() async throws {
        let paths = try makePaths()
        let syncDir = tempRoot.appendingPathComponent("shared-sync")
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)

        let now = nowMs()
        let peerSnapshot: Object = [
            "format": "agy-powertools-usage-sync",
            "schemaVersion": 1,
            "deviceId": "peer-mac-mini",
            "deviceName": "Mac Mini",
            "updatedAtMs": now,
            "requests": [[
                "id": "peer-req-1",
                "conversationId": "conv-secret-id",
                "timestampMs": now - 1000,
                "model": "Gemini 4 Neon (High)",
                "inputTokens": 100,
                "cacheReadTokens": 200,
                "outputTokens": 50,
                "error": "sensitive error",
                "retryErrors": ["retry 1"],
            ]],
        ]
        try writeObject(peerSnapshot, to: syncDir.appendingPathComponent("device-peer-mac-mini.json"))

        let sync = try UsageSync(paths: paths)
        let localDashboard: Object = [
            "requests": [[
                "id": "local-req-1",
                "conversationId": "conv-local-id",
                "timestampMs": now - 500,
                "model": "Gemini 4 Neon (High)",
                "inputTokens": 50,
                "cacheReadTokens": 0,
                "outputTokens": 25,
                "error": "local err",
                "retryErrors": ["r1"],
            ]]
        ]
        let merged = try await sync.merge(localDashboard, settings: [
            "syncEnabled": true,
            "syncDir": syncDir.path,
            "syncDeviceName": "MacBook",
            "syncSshHosts": "",
            "syncPrivacyMode": true,
        ], force: true)

        XCTAssertEqual(objects(merged["requests"]).count, 2)
        XCTAssertEqual(objects(merged["devices"]).count, 2)

        // Verify exported local snapshot applied privacy mode
        let status = dict(merged["syncStatus"])
        let localID = text(status["deviceId"])
        let exportedLocal = try readObject(syncDir.appendingPathComponent("device-\(localID).json"))
        let exportedReqs = objects(exportedLocal["requests"])
        XCTAssertEqual(exportedReqs.count, 1)
        XCTAssertTrue(text(exportedReqs[0]["conversationId"]).hasPrefix("anon-"))
        XCTAssertEqual(text(exportedReqs[0]["error"]), "")
    }

    // MARK: - 6. Swarm i18n, Account Ranking, Offline Quota Refresh, Proxy Parse

    func testSwarmI18nSourceBuilds() throws {
        let paths = try makePaths()
        let settings = try Settings(paths: paths)
        let src = try NativeSource.swarmI18n(paths: paths, settings: settings)
        XCTAssertTrue(src.contains("swarm--swarm_board-"))
        XCTAssertTrue(src.contains("__agyLocalization?.apply"))
    }

    @MainActor func testAccountAutoSwitchRankingAndOfflineQuotaRefresh() async throws {
        let paths = try makePaths()
        let settings = try Settings(paths: paths)
        try settings.set(["multiAccount": true])

        let now = nowMs()
        let freeAccount: Object = [
            "id": "acct-free",
            "email": "free@example.com",
            "tier": ["id": "g1-free-tier", "name": "Free"],
            "hasCredential": true,
            "disabled": false,
            "syncedAtMs": now - 60_000,
            "groups": [[
                "displayName": "Gemini",
                "buckets": [["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.9, "resetTimeMs": now + 3_600_000]]
            ]]
        ]
        let untouchedPro: Object = [
            "id": "acct-untouched",
            "email": "untouched@example.com",
            "tier": ["id": "g1-pro-tier", "name": "Pro"],
            "hasCredential": true,
            "disabled": false,
            "syncedAtMs": now - 60_000,
            "groups": [[
                "displayName": "Gemini",
                "buckets": [
                    ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 1.0, "resetTimeMs": now + 3_600_000],
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 1.0, "resetTimeMs": now + 86_400_000],
                ]
            ]]
        ]
        let activeWeeklyPro: Object = [
            "id": "acct-active-weekly",
            "email": "weekly@example.com",
            "tier": ["id": "g1-pro-tier", "name": "Pro"],
            "hasCredential": true,
            "disabled": false,
            "syncedAtMs": now - 7_200_000,
            "groups": [[
                "displayName": "Gemini",
                "buckets": [
                    ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.4, "resetTimeMs": now - 10_000],
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.6, "resetTimeMs": now + 86_400_000],
                ]
            ]]
        ]

        // Free account must not support Gemini 4 Neon or Claude Opus
        XCTAssertFalse(MacSystem.accountSupportsModel(freeAccount, activeModel: "Gemini 4 Neon (High)"))
        XCTAssertFalse(MacSystem.accountSupportsModel(freeAccount, activeModel: "Claude Opus 5.5 (High)"))
        XCTAssertTrue(MacSystem.accountSupportsModel(activeWeeklyPro, activeModel: "Gemini 4 Neon (High)"))

        // Ranking prefers active weekly timer account over untouched 100% account
        let ranked = MacSystem.rankAutoSwitchCandidates(
            accounts: [freeAccount, untouchedPro, activeWeeklyPro],
            activeId: "other-active",
            depletedGroupKey: "gemini",
            now: now,
            activeModel: "Gemini 4 Neon (High)"
        )
        XCTAssertEqual(ranked.map { text($0["id"]) }, ["acct-active-weekly", "acct-untouched"])

        // Persist account state and verify accounts.refreshLocalQuotas refreshes expired offline 5h bucket to 1.0
        try writeObject([
            "version": 1,
            "activeId": "acct-untouched",
            "accounts": [untouchedPro, activeWeeklyPro],
        ], to: paths.data.appendingPathComponent("accounts-macos.json"))

        let sys = try MacSystem(paths: paths, settings: settings)
        let refreshed = try await sys.accounts("accounts.refreshLocalQuotas", request: [:])
        XCTAssertEqual(integer(refreshed["updatedBuckets"]), 1)
        let updatedAcct = try XCTUnwrap(objects(refreshed["accounts"]).first { text($0["id"]) == "acct-active-weekly" })
        let updatedBucket = try XCTUnwrap(objects(objects(updatedAcct["groups"]).first?["buckets"]).first { text($0["bucketId"]) == "gemini-5h" })
        XCTAssertEqual(number(updatedBucket["remainingFraction"]), 1.0)
    }

    @MainActor func testKeychainCredentialHashesAndScutilParse() {
        let raw = Data("{\"id_token_email\":\"a@b.com\",\"refresh_token\":\"rt-12345\"}".utf8)
        let h1 = Keychain.credentialHashes(raw)
        XCTAssertEqual(h1.credHash.count, 16)
        XCTAssertEqual(h1.refreshHash.count, 16)
        let wrapped = Data(("go-keyring-base64:" + raw.base64EncodedString()).utf8)
        let h2 = Keychain.credentialHashes(wrapped)
        XCTAssertEqual(h1.refreshHash, h2.refreshHash)

        let scutil = """
        <dictionary> {
          HTTPEnable : 1
          HTTPPort : 7890
          HTTPProxy : 127.0.0.1
          SOCKSEnable : 1
          SOCKSPort : 1080
          SOCKSProxy : 127.0.0.1
        }
        """
        let proxies = MacSystem.parseScutilProxies(scutil)
        XCTAssertEqual(proxies, ["http://127.0.0.1:7890", "socks5://127.0.0.1:1080"])
    }

    // MARK: - 7. Native Quota Cost Estimation

    func testQuotaTrackerFullCycleAndPricingModes() throws {
        let paths = try makePaths()
        let tracker = QuotaTracker(paths: paths)
        let now = 1_795_000_000_000.0 // 2026-11-18 (before 2026-12-01 promo expiry)
        let reset = now + 3_600_000.0

        // Standard vs promo pricing on gemini-4-carbon
        let sampleReq: Object = [
            "model": "Gemini 4 Carbon (High)",
            "timestampMs": now - 60_000,
            "inputTokens": 1_000_000,
            "cacheReadTokens": 0,
            "outputTokens": 0,
        ]
        XCTAssertEqual(NativePricing.estimateCost(sampleReq, pricingMode: "promo"), 2.0)
        XCTAssertEqual(NativePricing.estimateCost(sampleReq, pricingMode: "standard"), 4.0)

        let requests: [Object] = (0..<4).map { i in
            [
                "model": "Gemini 4 Neon (High)",
                "timestampMs": now - Double((4 - i) * 60_000),
                "durationMs": 2000.0,
                "inputTokens": 100_000,
                "cacheReadTokens": 0,
                "outputTokens": 20_000,
            ]
        }
        let groups: [Object] = [[
            "displayName": "Gemini",
            "buckets": [[
                "bucketId": "gemini-5h",
                "window": "5h",
                "remainingFraction": 0.9,
                "resetTimeMs": reset,
            ]]
        ]]
        let res = try tracker.observe(groups: groups, requests: requests, now: now, accountKey: "alice@example.com", pricingMode: "standard")
        let estimates = objects(res["estimates"])
        XCTAssertEqual(estimates.count, 1)
        let est = estimates[0]
        // Each request: (100k*3 + 20k*15)/1e6 = 0.60 USD -> 4 requests = 2.40 USD for 0.10 delta -> 24.0 USD full cycle
        XCTAssertEqual(number(est["observedCostUsd"]), 2.4, accuracy: 0.001)
        XCTAssertEqual(number(est["estimateUsd"]), 24.0, accuracy: 0.01)
        XCTAssertEqual(number(est["remainingUsd"]), 21.6, accuracy: 0.01)
        XCTAssertEqual(text(est["confidence"]), "low")
        XCTAssertEqual(tracker.samples(accountKey: "alice@example.com", now: now).count, 1)
    }

    // MARK: - 8. Aux Pane Router, Onboarding Sync & Telemetry Hooks

    @MainActor func testAuxPaneRouterAuthAndRoutes() async throws {
        var relaunched = false
        let router = AuxPaneRouter(
            token: "secret-token-123",
            preloadJS: "window.__preload=true;",
            getStatus: { ["healthy": true, "language": "zh-CN"] },
            onRelaunch: { relaunched = true; return ["scheduled": true] }
        )

        // /preload.js works without token
        let preload = await router.handle(method: "GET", target: "/preload.js", headers: [:])
        XCTAssertEqual(preload.status, 200)
        XCTAssertEqual(String(decoding: preload.body, as: UTF8.self), "window.__preload=true;")

        // / serves HTML
        let home = await router.handle(method: "GET", target: "/", headers: [:])
        XCTAssertEqual(home.status, 200)
        XCTAssertTrue(String(decoding: home.body, as: UTF8.self).contains("Powertools"))

        // Missing or wrong token fails closed with 401
        let unauth = await router.handle(method: "GET", target: "/api/status", headers: [:])
        XCTAssertEqual(unauth.status, 401)
        let wrong = await router.handle(method: "POST", target: "/api/relaunch", headers: ["x-sidecar-token": "wrong"])
        XCTAssertEqual(wrong.status, 401)
        XCTAssertFalse(relaunched)

        // Valid token succeeds
        let okStatus = await router.handle(method: "GET", target: "/api/status", headers: ["x-sidecar-token": "secret-token-123"])
        XCTAssertEqual(okStatus.status, 200)
        let statusObj = try object(okStatus.body)
        XCTAssertEqual(statusObj["healthy"] as? Bool, true)

        let okRelaunch = await router.handle(method: "POST", target: "/api/relaunch?token=secret-token-123", headers: [:])
        XCTAssertEqual(okRelaunch.status, 200)
        XCTAssertTrue(relaunched)

        // Empty configured token always fails closed
        let emptyTokenRouter = AuxPaneRouter(token: "   ", preloadJS: "", getStatus: { [:] }, onRelaunch: { [:] })
        let blocked = await emptyTokenRouter.handle(method: "GET", target: "/api/status", headers: ["x-sidecar-token": ""])
        XCTAssertEqual(blocked.status, 401)
    }

    @MainActor func testOnboardingSyncAndTelemetryHook() async throws {
        let paths = try makePaths()
        let storageURL = paths.userData.appendingPathComponent("app_storage.json")
        try writeObject(["existingKey": "keep"], to: storageURL)

        Installation.applyOnboardingSync(["email": "bob@example.com", "isGcpTos": true], userData: paths.userData)
        let updated = try readObject(storageURL)
        XCTAssertEqual(text(updated["existingKey"]), "keep")
        XCTAssertEqual(text(updated["agy.onboarding.lastLoginUsername"]), "bob@example.com")
        XCTAssertEqual(text(updated["agy.onboarding.lastLoginIsGcpTos"]), "true")
        XCTAssertTrue(Installation.manualLaunchCommand(paths).contains("--remote-debugging-port=0"))

        // Native Swift telemetry hook writes powertools-telemetry.jsonl and Telemetry.snapshot loads it
        let convDir = paths.appData.appendingPathComponent("brain/conv-hook")
        let logsDir = convDir.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")
        try Data("{\"type\":\"USER_INPUT\",\"step_index\":0,\"content\":\"hi\"}\n".utf8).write(to: transcriptURL)
        let hookPayload = try JSONSerialization.data(withJSONObject: [
            "transcriptPath": transcriptURL.path,
            "conversationId": "conv-hook",
            "invocationNum": 1,
            "modelName": "Gemini 4 Neon (High)",
        ])
        Telemetry.handleHook(event: "PreInvocation", paths: paths, input: hookPayload)

        let telemetry = Telemetry(paths: paths)
        let (snap, _) = try await telemetry.snapshot("conv-hook")
        let hooks = objects(snap["hookEvents"])
        XCTAssertEqual(hooks.count, 1)
        XCTAssertEqual(text(hooks[0]["event"]), "PreInvocation")
        XCTAssertEqual(text(hooks[0]["modelName"]), "Gemini 4 Neon (High)")
    }

    // MARK: - 9. Process Table Identity, Detached Engine & Scope Rollback

    @MainActor func testProcessTableParsingAndDetachedEngineTracking() throws {
        let samplePS = """
          100     1 501 S    Sun Nov 29 22:00:00 2026 /Applications/Antigravity.app/Contents/MacOS/Antigravity
          101   100 501 S    Sun Nov 29 22:00:01 2026 /Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper
          102   101 501 S    Sun Nov 29 22:00:02 2026 /usr/local/bin/helper-child
          200     1 501 S    Sun Nov 29 22:00:03 2026 /Users/me/.gemini/antigravity/bin/language_server_macos_arm
          300     1 501 Z    Sun Nov 29 22:00:04 2026 /Applications/Antigravity.app/Contents/MacOS/Antigravity
          400     1 502 S    Sun Nov 29 22:00:05 2026 /Applications/Antigravity.app/Contents/MacOS/Antigravity
          500     1 501 S    Sun Nov 29 22:00:06 2026 /Users/me/.gemini/config/plugins/agy-powertools/bin/powertools-host
          501   500 501 S    Sun Nov 29 22:00:07 2026 /bin/ps
          600     1 501 S    Sun Nov 29 22:00:08 2026 /usr/bin/unrelated-daemon
        """
        let rows = try Installation.parseProcessTable(samplePS)
        XCTAssertEqual(rows.count, 9)
        XCTAssertTrue(rows.first(where: { $0.pid == 300 })?.isZombie == true)

        let matched = Installation.relatedAntigravityProcesses(
            in: rows,
            appPath: "/Applications/Antigravity.app",
            uid: 501,
            selfPID: 500
        )
        let pids = Set(matched.map(\.pid))
        // Includes main app (100), helper with spaces (101), grandchild (102), and detached language_server (200)
        // Excludes zombie (300), other uid (400), self (500), self child ps (501), and unrelated (600)
        XCTAssertEqual(pids, [100, 101, 102, 200])

        // Previously tracked child reparented to PID 1 stays tracked by (pid, lstart, executable),
        // while a reused PID with different start time / executable is NOT falsely matched.
        let childRecord = try XCTUnwrap(matched.first { $0.pid == 102 })
        let tracked = [childRecord.identity: childRecord]
        let afterReparentPS = """
          102     1 501 S    Sun Nov 29 22:00:02 2026 /usr/local/bin/helper-child
          101     1 501 S    Sun Nov 29 22:05:00 2026 /usr/bin/reused-pid-process
        """
        let second = Installation.relatedAntigravityProcesses(
            in: try Installation.parseProcessTable(afterReparentPS),
            appPath: "/Applications/Antigravity.app",
            uid: 501,
            selfPID: 500,
            tracked: tracked
        )
        XCTAssertEqual(second.map(\.pid), [102])
    }

    @MainActor func testCredentialUserScopeClearAndRollbackRestore() throws {
        let paths = try makePaths()
        let scopeURL = paths.userData.appendingPathComponent("credential-user-scope")

        // Absent file returns nil cleanly
        XCTAssertNil(try Installation.clearCredentialUserScope(userData: paths.userData))

        // Present file is cleared and can be restored byte-for-byte with 0o600 permissions
        let original = Data("scope-user-abc".utf8)
        try original.write(to: scopeURL)
        let backup = try Installation.clearCredentialUserScope(userData: paths.userData)
        XCTAssertEqual(backup, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scopeURL.path))

        try Installation.restoreCredentialUserScope(backup, userData: paths.userData)
        XCTAssertEqual(try Data(contentsOf: scopeURL), original)
        let perms = try FileManager.default.attributesOfItem(atPath: scopeURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        // Keychain.writeVerified rejects mismatched email before touching Keychain
        let cred = Data("{\"id_token_email\":\"alice@example.com\"}".utf8)
        XCTAssertThrowsError(try Keychain.writeVerified(cred, service: "agy-powertools-test-unused", account: "u1", expectedEmail: "bob@example.com"))
    }

    @MainActor func testExternalClientDetectionAndIsolation() throws {
        let samplePS = """
          100     1 501 S    Sun Nov 29 22:00:00 2026 /Applications/Antigravity.app/Contents/MacOS/Antigravity
          105   100 501 S    Sun Nov 29 22:00:01 2026 /usr/local/bin/agy
          200     1 501 S    Sun Nov 29 22:00:02 2026 /Applications/Antigravity IDE.app/Contents/MacOS/Antigravity IDE
          201   200 501 S    Sun Nov 29 22:00:03 2026 /Users/me/.gemini/antigravity/bin/language_server_macos_arm
          300     1 501 S    Sun Nov 29 22:00:04 2026 /opt/homebrew/bin/agy
          301   300 501 S    Sun Nov 29 22:00:05 2026 /Users/me/.gemini/antigravity/bin/language_server_macos_arm
          400     1 501 Z    Sun Nov 29 22:00:06 2026 /opt/homebrew/bin/agy
          500     1 502 S    Sun Nov 29 22:00:07 2026 /opt/homebrew/bin/agy
        """
        let rows = try Installation.parseProcessTable(samplePS)

        // External clients detect standalone IDE (200) and standalone CLI (300),
        // but NOT Antigravity.app (100), its child agy (105), zombie (400), or other uid (500).
        let external = Installation.externalClientProcesses(in: rows, appPath: "/Applications/Antigravity.app", uid: 501, selfPID: 999)
        XCTAssertEqual(Set(external.map(\.pid)), [200, 300])

        // relatedAntigravityProcesses must NOT touch language_server children owned by external IDE (201) or CLI (301)
        let related = Installation.relatedAntigravityProcesses(in: rows, appPath: "/Applications/Antigravity.app", uid: 501, selfPID: 999)
        XCTAssertEqual(Set(related.map(\.pid)), [100, 105])
    }
}
