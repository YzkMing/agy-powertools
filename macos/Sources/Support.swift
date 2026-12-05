import Foundation
import Darwin

typealias Object = [String: Any]
let fileManager = FileManager.default
let null = NSNull()
let version = "2.19.16-macos.1"

struct HostError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[powertools] \(message)\n".utf8))
}

func json(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]), as: UTF8.self)
}

func object(_ data: Data) throws -> Object {
    guard let value = try JSONSerialization.jsonObject(with: data) as? Object else { throw HostError("Expected a JSON object") }
    return value
}

func readObject(_ url: URL) throws -> Object { try object(Data(contentsOf: url)) }

func writeObject(_ value: Object, to url: URL) throws {
    try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
    let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
    // Data.write atomically replaces the file; credentials never use a world-readable temporary file.
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
    guard fileManager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        throw HostError("Cannot write \(url.lastPathComponent)")
    }
    defer { try? fileManager.removeItem(at: temporary) }
    if rename(temporary.path, url.path) != 0 { throw HostError("Cannot replace \(url.path): \(String(cString: strerror(errno)))") }
}

func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
func integer(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }
func text(_ value: Any?) -> String { value as? String ?? "" }
func dict(_ value: Any?) -> Object { value as? Object ?? [:] }
func objects(_ value: Any?) -> [Object] { value as? [Object] ?? [] }
func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }
func validID(_ value: String) -> Bool { value.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$", options: .regularExpression) != nil }
func iso(_ ms: Double) -> Any { ms > 0 ? ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: ms / 1000)) as Any : null }

struct Paths {
    let home: URL
    let installed: URL
    let data: URL
    let appData: URL
    let userData: URL
    let portFile: URL
    let config: URL

    init(env: [String: String] = ProcessInfo.processInfo.environment, home: URL? = nil) {
        self.home = home ?? fileManager.homeDirectoryForCurrentUser
        let gemini = self.home.appendingPathComponent(".gemini")
        installed = gemini.appendingPathComponent("config/plugins/agy-powertools")
        data = gemini.appendingPathComponent("antigravity/plugin_data/agy-powertools")
        appData = URL(fileURLWithPath: env["ANTIGRAVITY_APP_DATA_DIR"] ?? gemini.appendingPathComponent("antigravity").path)
        userData = URL(fileURLWithPath: env["ANTIGRAVITY_USER_DATA_DIR"] ?? self.home.appendingPathComponent("Library/Application Support/Antigravity").path)
        portFile = URL(fileURLWithPath: env["ANTIGRAVITY_CDP_PORT_FILE"] ?? env["AGY_BROWSER_ACTIVE_PORT_FILE"] ?? userData.appendingPathComponent("DevToolsActivePort").path)
        config = gemini.appendingPathComponent("config/config.json")
    }
}

enum Resources {
    static func url(_ name: String) throws -> URL {
        // SwiftPM copies scripts to the bundle root; Xcode uses Contents/Resources.
        // A copied Resources directory can make Foundation resolve resourceURL inside it.
        let roots = [Bundle.module.resourceURL, Bundle.module.bundleURL].compactMap { $0 }
        for root in roots {
            for candidate in [root.appendingPathComponent(name), root.appendingPathComponent("Resources/\(name)")] {
                if fileManager.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        throw HostError("Missing bundled resource: \(name)")
    }
    static func string(_ name: String) throws -> String { try String(contentsOf: url(name), encoding: .utf8) }
    static func script(_ name: String) throws -> String {
        try string(name).replacingOccurrences(of: "export function", with: "function")
            .replacingOccurrences(of: "export const", with: "const")
            .replacingOccurrences(of: "(?m)^import [^\\n]+\\n", with: "", options: .regularExpression)
    }
}

func stamp(_ url: URL) -> String {
    guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return "missing" }
    return "\(info.contentModificationDate?.timeIntervalSince1970 ?? 0):\(info.fileSize ?? 0)"
}

func run(_ executable: String, _ args: [String], environment: [String: String]? = nil) throws -> String {
    let process = Process(), output = Pipe(), errors = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.environment = environment
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    // Commands invoked here are bounded system utilities, not arbitrary user commands.
    let data = output.fileHandleForReading.readDataToEndOfFile()
    let errorData = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw HostError(String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return String(decoding: data, as: UTF8.self)
}
