import AppKit
import Darwin

/// Only one installation or preview may own the status item, hotkeys and data directory.
/// Keep the descriptor open for the life of the main process. The kernel releases
/// the lock even on SIGKILL; deleting the file would let two launches lock different inodes.
final class AppInstanceLock: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    static func acquire() throws -> AppInstanceLock? {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        guard let lock = try acquire(in: support.appendingPathComponent("Zap", isDirectory: true)) else {
            return nil
        }

        // Builds predating the lock may already be running from another path.
        // A background Spotlight recovery helper never finishes an AppKit launch.
        if let identifier = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
               $0.processIdentifier != getpid() && $0.isFinishedLaunching &&
                   !$0.isTerminated && $0.activationPolicy != .prohibited
           }) {
            return nil
        }
        return lock
    }

    static func acquire(in directory: URL) throws -> AppInstanceLock? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("Main.lock").path
        // The recovery helper must never inherit the main process's lock.
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(fd)
            if error == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        return AppInstanceLock(descriptor: fd)
    }
}
