import AppKit

/// A nib-less AppKit app does not install an `@main` delegate on its own.
/// `NSApplication.delegate` is weak, so this entry point retains the delegate.
@main
enum ZapMain {
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
        NSClassFromString("XCTestCase") != nil

    static func main() {
        if SpotlightRecovery.runIfRequested() { return }
        let instance: AppInstanceLock?
        do {
            instance = isTestHost ? nil : try AppInstanceLock.acquire()
            guard isTestHost || instance != nil else { return }
        } catch {
            NSLog("Zap could not acquire the application lock: %@", error.localizedDescription)
            return
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AppDelegate()
            app.delegate = delegate
            withExtendedLifetime((instance, delegate)) { app.run() }
        }
    }
}

/// User-initiated exports and edits finish before macOS terminates the app.
@MainActor
final class PendingFileOperations {
    static let shared = PendingFileOperations()
    private var tasks: [UUID: Task<Void, Never>] = [:]

    var isEmpty: Bool { tasks.isEmpty }

    @discardableResult
    func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            defer { tasks[id] = nil }
            await operation()
        }
        tasks[id] = task
        return task
    }

    func drain() async {
        while let task = tasks.values.first { await task.value }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let updaterController = UpdateController()
    private var statusItem: StatusItemController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hosted tests may run alongside a real installation. They must not
        // register global shortcuts, add a status item or write clipboard history.
        if ZapMain.isTestHost {
            HotkeyManager.shared.start()
            return
        }
        updaterController.start()
        statusItem = StatusItemController(updater: updaterController)
        FrontmostTracker.shared.start()
        AccessibilityPermission.shared.start()
        if let statusItem { MenuBarOverflowController.shared.start(statusItem: statusItem) }
        ScreenRecordingPermission.shared.start()
        HotkeyManager.shared.start()
        AppIndex.shared.start()
        ClipboardStore.shared.startLoading()
        ClipboardMonitor.shared.start()
        DispatchQueue.main.async {
            PaletteController.shared.prepareForFirstOpen()
        }
        Task {
            await InteractionActivity.waitForQuiet()
            AppIconArtwork.install()
        }
    }

    func checkForUpdates(_ sender: Any?) {
        updaterController.checkForUpdates(sender)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The panel can become key before app activation finishes.
        (NSApp.keyWindow as? PalettePanel)?.focusSearch()
    }

    func applicationDidResignActive(_ notification: Notification) {
        PaletteController.shared.handleResign()
        if #available(macOS 14.4, *) {
            TranslationWindowController.shared.dismiss()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !ZapMain.isTestHost else { return .terminateNow }
        ClipboardMonitor.shared.stop()
        let store = ClipboardStore.shared
        let files = PendingFileOperations.shared
        if files.isEmpty && store.pendingWork == nil { return .terminateNow }
        Task {
            await files.drain()
            while let pending = store.pendingWork { await pending.value }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !ZapMain.isTestHost else { return }
        MenuBarOverflowController.shared.stop()
        HotkeyManager.shared.stop()
        ClipboardStore.shared.flush()
        ClipboardStore.shared.discardPasteFiles()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // Also reachable from Finder when the status item itself is behind the camera.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !CaptureController.shared.reservesToolShortcuts else { return false }
        SettingsWindowController.shared.show()
        return false
    }

    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu(title: L10n.appName)
        appItem.submenu = appMenu

        let about = NSMenuItem(title: L10n.aboutMenu, action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)

        let settings = NSMenuItem(title: L10n.settings, action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
//        appMenu.addItem(settings)
        appMenu.addItem(settings)

        appMenu.addItem(.separator())

        let quit = NSMenuItem(title: L10n.quit, action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)

        let editItem = main.addItem(withTitle: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        for (title, action, key) in [
            ("剪切", #selector(NSText.cut(_:)), "x"),
            ("复制", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"),
            ("全选", #selector(NSText.selectAll(_:)), "a")
        ] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        NSApp.mainMenu = main
    }

    @objc private func showAbout() {
        SettingsWindowController.shared.show()
    }

    @objc private func showSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
