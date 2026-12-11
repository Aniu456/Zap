import AppKit
import CoreGraphics

@MainActor
final class ScreenRecordingPermission: ObservableObject {
    static let shared = ScreenRecordingPermission()

    @Published private(set) var isTrusted: Bool

    private let backgroundCheck = BackgroundPermissionCheck()
    private var observers: [NSObjectProtocol] = []

    private init() {
        isTrusted = CGPreflightScreenCaptureAccess()
    }

    func start() {
        refresh()
        if observers.isEmpty { observeExternalChanges() }
    }

    func refresh() {
        backgroundCheck.cancel()
        update(CGPreflightScreenCaptureAccess())
    }

    func refreshInBackground() {
        backgroundCheck.schedule(read: { CGPreflightScreenCaptureAccess() }, publish: update)
    }

    private func update(_ trusted: Bool) {
        if trusted != isTrusted {
            isTrusted = trusted
        }
    }

    /// Shows the system prompt. The switch often stays off until the user turns it on.
    func prompt() {
        backgroundCheck.cancel()
        let granted = CGRequestScreenCaptureAccess()
        isTrusted = granted || CGPreflightScreenCaptureAccess()
    }

    func openSystemSettings() {
        let raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        guard let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    private func observeExternalChanges() {
        let refreshNow: @Sendable (Notification) -> Void = { _ in
            Task { @MainActor in
                ScreenRecordingPermission.shared.refreshInBackground()
            }
        }
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main,
                using: refreshNow
            )
        )
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main,
                using: refreshNow
            )
        )
        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main,
                using: refreshNow
            )
        )
    }
}
