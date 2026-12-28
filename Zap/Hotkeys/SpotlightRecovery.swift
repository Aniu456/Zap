import Foundation

/// Only the process that owns the current transfer may put Command-Space back.
/// A pipe closes on exit even when SIGKILL prevents AppKit's termination callback.
final class SpotlightRecovery {
    static let argument = "--zap-spotlight-recovery"
    static let originalKey = "zap.spotlight.originalEntry"
    private static let ownerKey = "zap.spotlight.owner"
    let id = UUID()
    private var writer: FileHandle?

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.dropFirst().first == argument else { return false }
        guard args.count == 3, let id = UUID(uuidString: args[2]) else { return true }
        ProcessInfo.processInfo.processName = "Zap Spotlight Recovery"
        waitForExit(id: id, defaults: .standard, spotlight: .system)
        return true
    }

    static func waitForExit(id: UUID, defaults: UserDefaults, spotlight: SpotlightShortcut) {
        do {
            // No timer, event tap, or keyboard input. The parent never writes to this pipe.
            while let chunk = try FileHandle.standardInput.read(upToCount: 1), !chunk.isEmpty {}
            try restore(id: id, defaults: defaults, spotlight: spotlight)
        } catch {
            NSLog("Zap could not restore Spotlight: %@", error.localizedDescription)
        }
    }

    static func startHelper(id: UUID) throws -> FileHandle {
        let pipe = Pipe()
        let helper = Process()
        helper.executableURL = Bundle.main.executableURL
        helper.arguments = [argument, id.uuidString]
        helper.standardInput = pipe
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        return pipe.fileHandleForWriting
    }

    func takeOver(defaults: UserDefaults, spotlight: SpotlightShortcut,
                  launch: ((UUID) throws -> FileHandle)? = nil) throws {
        try Self.serialized(spotlight) {
            guard var entry = try spotlight.commandSpaceEntry(includingDisabled: true) else { return }
            let enabled = entry["enabled"] as? Bool == true
            // Accept the disabled state left by an older build after a crash.
            entry["enabled"] = true
            if let launch {
                writer = try launch(id)
            } else if spotlight.domain == SpotlightShortcut.system.domain {
                writer = try Self.startHelper(id: id)
            }
            defaults.set(entry, forKey: Self.originalKey)
            defaults.set(id.uuidString, forKey: Self.ownerKey)
            guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
            if enabled { try spotlight.setEnabled(false, original: entry) }
        }
    }

    func finish(defaults: UserDefaults, spotlight: SpotlightShortcut) throws {
        // Close even on failure so the helper gets one more chance to apply the setting.
        defer {
            try? writer?.close()
            writer = nil
        }
        try Self.restore(id: id, defaults: defaults, spotlight: spotlight)
    }

    static func restore(id: UUID, defaults: UserDefaults, spotlight: SpotlightShortcut) throws {
        try serialized(spotlight) {
            guard defaults.synchronize() else { throw CocoaError(.fileReadUnknown) }
            guard defaults.string(forKey: ownerKey) == id.uuidString,
                  let original = defaults.dictionary(forKey: originalKey) else { return }
            try spotlight.setEnabled(true, original: original)
            defaults.removeObject(forKey: ownerKey)
            defaults.removeObject(forKey: originalKey)
            guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// Serialize the short read/modify/write transactions with a fast relaunch.
    /// Never keep a lock while waiting for the parent process to exit.
    private static func serialized(_ spotlight: SpotlightShortcut, _ body: () throws -> Void) throws {
        guard spotlight.domain == SpotlightShortcut.system.domain else { return try body() }
        let manager = FileManager.default
        let directory = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true).appendingPathComponent("Zap")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent("Spotlight.lock").path,
                      O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try body()
    }
}
