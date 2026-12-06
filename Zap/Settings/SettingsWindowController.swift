import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private var permissionTimer: Timer?

    func show() {
        PaletteController.shared.hide()
        if #available(macOS 14.4, *) {
            TranslationWindowController.shared.dismiss()
        }
        NSApp.activate()
        let window = ensureWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        Task {
            await InteractionActivity.waitForQuiet()
            guard window.isVisible else { return }
            AccessibilityPermission.shared.refresh()
            ScreenRecordingPermission.shared.refresh()
        }
        if permissionTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    AccessibilityPermission.shared.refresh()
                    ScreenRecordingPermission.shared.refresh()
                }
            }
            timer.tolerance = 0.25
            RunLoop.main.add(timer, forMode: .default)
            permissionTimer = timer
        }
    }

    func windowWillClose(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let host = NSHostingController(
            rootView: SettingsView()
                .environment(\.locale, Locale(identifier: "zh-Hans-SG"))
        )
        let window = NSWindow(contentViewController: host)
        window.title = L10n.settings.replacingOccurrences(of: "…", with: "")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 580, height: 760))
        window.minSize = NSSize(width: 520, height: 560)
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        return window
    }
}
