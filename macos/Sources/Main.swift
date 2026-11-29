import Foundation
import AppKit

@main @MainActor struct PowertoolsMain {
    static func main() async {
        do {
            let paths = Paths(), args = Array(CommandLine.arguments.dropFirst())
            switch args.first ?? "--help" {
            case "--install": try await Installation.install(paths: paths)
            case "--uninstall": try Installation.uninstall(paths: paths, keepSettings: args.contains("--keep-settings"))
            case "--launch": try await Installation.launch(paths: paths, settings: Settings(paths: paths))
            case "--relaunch-worker":
                guard args.count == 2 else { throw HostError("Expected relaunch job path") }
                try await Installation.relaunchWorker(paths: paths, jobURL: URL(fileURLWithPath: args[1]))
            case "--hook":
                Telemetry.handleHook(event: args.count > 1 ? args[1] : "Unknown", paths: paths)
            case "--version": print(version)
            case "--serve":
                let settings = try Settings(paths: paths), host = try NativeHost(paths: paths, settings: settings)
                signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGPIPE, SIG_IGN)
                let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
                let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
                for source in [term, interrupt] {
                    source.setEventHandler { Task { @MainActor in await host.stop() } }
                    source.resume()
                }
                try await host.run()
                term.cancel(); interrupt.cancel()
            default:
                print("Agy Powertools macOS \(version)\nUsage: powertools-host --install | --launch | --serve | --uninstall [--keep-settings] | --version")
            }
        } catch {
            log(error.localizedDescription)
            if CommandLine.arguments.dropFirst().first == "--launch" {
                let alert = NSAlert()
                alert.messageText = "Antigravity Powertools"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
            exit(1)
        }
    }
}
