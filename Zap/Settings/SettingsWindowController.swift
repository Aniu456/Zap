import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
            AccessibilityPermission.shared.refreshInBackground()
            ScreenRecordingPermission.shared.refreshInBackground()
        }
        if permissionTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    AccessibilityPermission.shared.refreshInBackground()
                    ScreenRecordingPermission.shared.refreshInBackground()
                }
            }
            timer.tolerance = 0.25
            RunLoop.main.add(timer, forMode: .default)
            permissionTimer = timer
        }
    }

    func chooseApplications() {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            for url in panel.urls {
                if let app = AppScanner.makeApp(url: url.resolvingSymlinksInPath().standardizedFileURL) {
                    SettingsStore.shared.addApplication(app)
                }
            }
        }
    }

    func confirmClearHistory() {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L10n.clearTitle
        alert.informativeText = L10n.clearMessage
        alert.addButton(withTitle: L10n.cancel)
        alert.addButton(withTitle: L10n.clearConfirm).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { ClipboardStore.shared.removeAll() }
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
