// Run from the repository root on macOS:
// out=$(mktemp -d)
// xcrun swiftc Zap/App/AppInstanceLock.swift Zap/Hotkeys/Spotlight{Shortcut,Recovery}.swift scripts/test_spotlight_recovery.swift -o "$out/trial"
// "$out/trial"
import Foundation

/// Exercise real process death without launching the user's app or touching system shortcuts.
@main
enum RecoveryTrial {
    static func main() throws {
        let args = CommandLine.arguments
        let key = "ZAP_RECOVERY_TRIAL"
        let fixture = ProcessInfo.processInfo.environment[key].flatMap(UUID.init(uuidString:))
        let id = fixture ?? UUID()
        let domain = "ZapTests.Spotlight." + id.uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(domain, isDirectory: true)
        let defaults = UserDefaults(suiteName: domain)!
        let spotlight = SpotlightShortcut(domain: domain) {}

        if fixture != nil {
            if args.count == 3, args[1] == SpotlightRecovery.argument, let owner = UUID(uuidString: args[2]) {
                SpotlightRecovery.waitForExit(id: owner, defaults: defaults, spotlight: spotlight)
                return
            }
            guard args.count == 2, ["immediate", "running", "custom"].contains(args[1]) else { exit(1) }
            // Match Zap's entry point: only the ordinary app claims Main.lock.
            guard let instance = try AppInstanceLock.acquire(in: directory) else { exit(5) }
            let session = SpotlightRecovery()
            try session.takeOver(defaults: defaults, spotlight: spotlight, launch: SpotlightRecovery.startHelper)
            if args[1] == "running" {
                FileHandle.standardOutput.write(Data([1]))
                _ = FileHandle.standardInput.readDataToEndOfFile()
            }
            guard try spotlight.commandSpaceEntry() == nil else { exit(2) }
            if args[1] == "custom" {
                let entry: [String: Any] = ["enabled": true, "value": ["parameters": [32, 49, 524288]]]
                defaults.set(["64": entry, "65": ["enabled": false]], forKey: "AppleSymbolicHotKeys")
                guard defaults.synchronize() else { exit(3) }
            }
            withExtendedLifetime((instance, session)) { _ = kill(getpid(), SIGKILL) }
            exit(4)
        }

        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        for mode in ["running", "custom", "immediate"] {
            defaults.set(["65": ["enabled": false]], forKey: "AppleSymbolicHotKeys")
            guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
            let app = Process()
            app.executableURL = Bundle.main.executableURL
            app.arguments = [mode]
            var environment = ProcessInfo.processInfo.environment
            environment[key] = id.uuidString
            app.environment = environment
            let ready = Pipe(), release = Pipe()
            if mode == "running" {
                app.standardOutput = ready
                app.standardInput = release
            }
            try app.run()
            if mode == "running" {
                defer { try? release.fileHandleForWriting.close() }
                guard try ready.fileHandleForReading.read(upToCount: 1) == Data([1]),
                      try AppInstanceLock.acquire(in: directory) == nil else { throw TrialError.duplicate }
            }
            app.waitUntilExit()
            guard app.terminationReason == .uncaughtSignal, app.terminationStatus == SIGKILL else {
                throw TrialError.fixture(mode, app.terminationStatus)
            }
            // Relaunch immediately. The old helper must neither hold nor need Main.lock.
            guard let replacement = try AppInstanceLock.acquire(in: directory) else { throw TrialError.relaunch }
            defer { withExtendedLifetime(replacement) {} }
            let deadline = Date().addingTimeInterval(3)
            repeat {
                defaults.synchronize()
                if defaults.dictionary(forKey: SpotlightRecovery.originalKey) == nil { break }
                Thread.sleep(forTimeInterval: 0.01)
            } while Date() < deadline
            let keys = defaults.dictionary(forKey: "AppleSymbolicHotKeys")
            let entry = keys?["64"] as? [String: Any]
            let value = entry?["value"] as? [String: Any]
            guard defaults.dictionary(forKey: SpotlightRecovery.originalKey) == nil,
                  entry?["enabled"] as? Bool == true, keys?["65"] != nil,
                  value?["parameters"] as? [Int] == [32, 49, mode == "custom" ? 524288 : 1048576]
            else { throw TrialError.recovery(mode) }
            print("PASS", mode)
        }
    }

    enum TrialError: Error {
        case duplicate
        case relaunch
        case fixture(String, Int32)
        case recovery(String)
    }
}
