import AppKit

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private let updater: UpdateController
    private var placementPrepared = false
    private static let inlineName = "ZapInlineStatus"
    private static let positionKey = "NSStatusItem Preferred Position "

    var statusButton: NSStatusBarButton? { item.button }
    var statusFrame: NSRect? { item.button?.window?.frame }

    /// Only used when the original Zap item itself overflows.
    func showMenu(at point: NSPoint) {
        item.menu?.popUp(positioning: nil, at: point, in: nil)
    }

    init(updater: UpdateController) {
        self.updater = updater
        // Only a default. A position saved by a user's Command-drag wins.
        let defaults = UserDefaults.standard
        let originalKey = Self.positionKey + "Item-0"
        let savedInlinePosition = defaults.object(forKey: Self.positionKey + Self.inlineName)
        let useInlineName = savedInlinePosition != nil && defaults.object(forKey: originalKey) == nil
        if #unavailable(macOS 27), SettingsStore.shared.inlineOverflowEnabled {
            defaults.register(defaults: [originalKey: savedInlinePosition ?? 360])
            placementPrepared = true
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if useInlineName {
            item.autosaveName = NSStatusItem.AutosaveName(Self.inlineName)
            placementPrepared = true
        }
        if let button = item.button {
            let image = NSImage(named: "MenuBarIcon")
            image?.isTemplate = true
            image?.size = NSSize(width: 18, height: 18)
            button.image = image
            button.imagePosition = .imageOnly
            button.toolTip = L10n.appName
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }

    /// Handle the first opt-in without re-creating the app's normal menu.
    func prepareInlinePosition() {
        guard !placementPrepared else { return }
        placementPrepared = true
        let defaults = UserDefaults.standard
        guard let name = item.autosaveName,
              defaults.object(forKey: Self.positionKey + name) == nil else { return }
        defaults.register(defaults: [Self.positionKey + Self.inlineName: 360])
        item.autosaveName = NSStatusItem.AutosaveName(Self.inlineName)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(shortcutItem(L10n.openLauncher, action: #selector(openLauncher), chord: SettingsStore.shared.launcherHotkey))
        menu.addItem(shortcutItem(L10n.openClipboard, action: #selector(openClipboard), chord: SettingsStore.shared.clipboardHotkey))
        menu.addItem(shortcutItem(L10n.openCapture, action: #selector(openCapture), chord: SettingsStore.shared.captureHotkey))
        if #available(macOS 14.4, *) {
            let translation = shortcutItem(L10n.appleTranslate, action: #selector(TranslationWindowController.show),
                                           chord: SettingsStore.shared.translationHotkey)
            translation.target = TranslationWindowController.shared
            menu.addItem(translation)
        }
        menu.addItem(.separator())

        ScreenRecordingPermission.shared.refresh()
        AccessibilityPermission.shared.refresh()
        let recording = ScreenRecordingPermission.shared.isTrusted
        let recordingItem = NSMenuItem(
            title: recording ? L10n.screenRecordingGranted : L10n.screenRecordingMissing,
            action: recording ? nil : #selector(openSettings),
            keyEquivalent: ""
        )
        recordingItem.target = self
        menu.addItem(recordingItem)

        let trusted = AccessibilityPermission.shared.isTrusted
        let permission = NSMenuItem(
            title: trusted ? L10n.accessibilityGranted : L10n.accessibilityMissing,
            action: trusted ? nil : #selector(openSettings),
            keyEquivalent: ""
        )
        permission.target = self
        menu.addItem(permission)

        let settings = NSMenuItem(title: L10n.settings, action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)

        let updates = NSMenuItem(
            title: L10n.checkForUpdates,
            action: #selector(UpdateController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updates.target = updater
        menu.addItem(updates)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: L10n.quit, action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func shortcutItem(_ title: String, action: Selector, chord: HotkeyChord?) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        guard let chord else { return menuItem }
        let equivalent = chord.keyEquivalent
        if equivalent.isEmpty {
            menuItem.title = "\(title)    \(chord.displayString)"
        } else {
            menuItem.keyEquivalent = equivalent
            menuItem.keyEquivalentModifierMask = chord.modifierFlags
        }
        return menuItem
    }

    @objc private func openLauncher() {
        PaletteController.shared.show(.launcher)
    }

    @objc private func openClipboard() {
        PaletteController.shared.show(.clipboard)
    }

    @objc private func openCapture() {
        CaptureController.shared.begin()
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
