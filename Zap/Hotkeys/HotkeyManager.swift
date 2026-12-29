import Carbon
import Foundation

/// A held capture chord must not toggle the session off through key repeat.
struct CaptureHotkeyPressState {
    private(set) var isPressed = false

    mutating func press() -> Bool {
        guard !isPressed else { return false }
        isPressed = true
        return true
    }

    mutating func release() { isPressed = false }
}

/// Carbon hot keys swallow the chord, so Option-Space does not also type into the front app.
final class HotkeyManager {
    static let shared = HotkeyManager()

    static let launcherID: UInt32 = 1
    static let clipboardID: UInt32 = 2

    private static let translationID: UInt32 = 4
    private static let overflowID: UInt32 = 5

    private enum Registration: Equatable {
        case global(EventHotKeyRef)
        case local(keyCode: UInt16, modifiers: UInt32)

        func cancel() {
            if case let .global(ref) = self { UnregisterEventHotKey(ref) }
        }
    }

    private let signature: OSType = 0x5A617031 // 'Zap1'
    private var handler: EventHandlerRef?
    private var hotKeys: [UInt32: Registration] = [:]
    private var applications: [UInt32: LaunchableApp] = [:]
    private var nextApplicationID: UInt32 = 6
    private var started = false
    private var capturePress = CaptureHotkeyPressState()

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        installHandler()
        // Window interaction tests send Carbon events directly to this target.
        guard !ZapMain.isTestHost else { return }
        registerAll()
        MainActor.assumeIsolated {
            SettingsStore.shared.resumeSpotlightTransfer()
        }
    }

    func stop() {
        unregisterAll()
        guard !ZapMain.isTestHost else { return }
        MainActor.assumeIsolated {
            SettingsStore.shared.returnSpotlightOnQuit()
        }
    }

    /// Drops the current chords while the settings recorder is listening, then puts them back.
    func setSuspended(_ suspended: Bool) {
        if suspended {
            unregisterAll()
        } else {
            registerAll()
        }
    }

    func registerAll() {
        guard !ZapMain.isTestHost else { return }
        let chords = currentChords()
        let result = install(launcher: chords.launcher, clipboard: chords.clipboard, capture: chords.capture)
        MainActor.assumeIsolated {
            for shortcut in SettingsStore.shared.appShortcuts {
                guard let chord = shortcut.chord else { continue }
                let ok = replaceApplicationHotkey(chord, for: shortcut)
                SettingsStore.shared.noteApplicationRegistration(shortcut.id, ok: ok)
            }
            if let chord = SettingsStore.shared.translationHotkey {
                SettingsStore.shared.noteTranslationRegistration(ok: replaceTranslation(chord, previous: nil))
            }
            if SettingsStore.shared.overflowEnabled {
                SettingsStore.shared.registerOverflowHotkey()
            }
            SettingsStore.shared.noteRegistration(
                launcherOK: result.launcher,
                clipboardOK: result.clipboard,
                captureOK: result.capture
            )
        }
    }

    func replaceLauncher(_ chord: HotkeyChord, previous: HotkeyChord) -> Bool {
        replace(chord, previous: previous, id: Self.launcherID)
    }

    @discardableResult
    func replaceTranslation(_ chord: HotkeyChord?, previous: HotkeyChord?) -> Bool {
        replace(chord, previous: previous, id: Self.translationID)
    }

    func replaceOverflow(_ chord: HotkeyChord?, previous: HotkeyChord?) -> Bool {
        replace(chord, previous: previous, id: Self.overflowID)
    }

    private func replace(_ chord: HotkeyChord?, previous: HotkeyChord?, id: UInt32) -> Bool {
        unregister(id)
        guard let chord else { return true }
        if register(chord, id: id) { return true }
        if let previous { register(previous, id: id) }
        return false
    }

    /// Registers all three chords. On failure the previously saved chords are put back
    /// and this returns false, so a rejected shortcut cannot replace a working one.
    func commit(launcher: HotkeyChord, clipboard: HotkeyChord, capture: HotkeyChord) -> Bool {
        let fallback = currentChords()
        let result = install(launcher: launcher, clipboard: clipboard, capture: capture)
        guard result.launcher, result.clipboard, result.capture else {
            _ = install(launcher: fallback.launcher, clipboard: fallback.clipboard, capture: fallback.capture)
            return false
        }
        return true
    }

    /// Copies the saved chords out of the main actor before Carbon registration.
    private func currentChords() -> (launcher: HotkeyChord, clipboard: HotkeyChord, capture: HotkeyChord) {
        MainActor.assumeIsolated {
            let settings = SettingsStore.shared
            return (settings.launcherHotkey, settings.clipboardHotkey, settings.captureHotkey)
        }
    }

    private func install(
        launcher: HotkeyChord,
        clipboard: HotkeyChord,
        capture: HotkeyChord
    ) -> (launcher: Bool, clipboard: Bool, capture: Bool) {
        for id in [Self.launcherID, Self.clipboardID, CaptureFeature.hotkeyID] {
            unregister(id)
        }
        let launcherOK = register(launcher, id: Self.launcherID)
        let clipboardOK = register(clipboard, id: Self.clipboardID)
        let captureOK = register(capture, id: CaptureFeature.hotkeyID)
        return (launcherOK, clipboardOK, captureOK)
    }

    private func installHandler() {
        var specs = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                if status != noErr { return status }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                guard hotKeyID.signature == manager.signature else { return OSStatus(eventNotHandledErr) }
                if hotKeyID.id == CaptureFeature.hotkeyID {
                    if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                        manager.capturePress.release()
                        return noErr
                    }
                    guard manager.capturePress.press() else { return noErr }
                } else if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                    return noErr
                }
                manager.handle(id: hotKeyID.id)
                return noErr
            },
            specs.count,
            &specs,
            Unmanaged.passUnretained(self).toOpaque(),
            &handler
        )
    }

    private func handle(id: UInt32) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                HotkeyManager.perform(id)
            }
        } else {
            Task { @MainActor in
                HotkeyManager.perform(id)
            }
        }
    }

    @MainActor
    private static func perform(_ id: UInt32) {
        if id != overflowID { MenuBarOverflowController.shared.dismiss() }
        switch id {
        case overflowID:
            MenuBarOverflowController.shared.toggle()
        case launcherID, clipboardID:
            guard !CaptureController.shared.reservesToolShortcuts else { return }
            if id == launcherID {
                PaletteController.shared.toggle(.launcher)
            } else {
                PaletteController.shared.toggle(.clipboard)
            }
        case translationID:
            if #available(macOS 14.4, *), !CaptureController.shared.reservesToolShortcuts {
                TranslationWindowController.shared.translateSelection()
            }
        case CaptureFeature.hotkeyID:
            CaptureController.shared.toggle()
        default:
            if let app = shared.applications[id], !CaptureController.shared.reservesToolShortcuts {
                AppIndex.shared.launch(app)
            }
        }
    }

    @discardableResult
    private func register(_ chord: HotkeyChord, id: UInt32) -> Bool {
        guard chord.carbonModifiers != 0 else { return false }
        // Settings can replace a shortcut without going through registerAll().
        // Keep conflict detection local to the test host, including rollback.
        if ZapMain.isTestHost {
            let key = Registration.local(keyCode: chord.keyCode, modifiers: chord.carbonModifiers)
            guard !hotKeys.values.contains(key) else { return false }
            hotKeys[id] = key
            return true
        }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(
            UInt32(chord.keyCode),
            chord.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else { return false }
        hotKeys[id] = .global(ref)
        return true
    }

    func replaceApplicationHotkey(_ chord: HotkeyChord, for shortcut: AppShortcut) -> Bool {
        let previous = applications.first { $0.value.id == shortcut.id }?.key
        if let previous, shortcut.chord == chord, hotKeys[previous] != nil { return true }
        let id = nextApplicationID
        nextApplicationID += 1
        guard register(chord, id: id) else { return false }
        if let previous { unregister(previous) }
        applications[id] = shortcut.app
        return true
    }

    func unregisterApplication(_ appID: String) {
        if let id = applications.first(where: { $0.value.id == appID })?.key {
            unregister(id)
        }
    }

    private func unregister(_ id: UInt32) {
        if id == CaptureFeature.hotkeyID { capturePress.release() }
        hotKeys.removeValue(forKey: id)?.cancel()
        applications[id] = nil
    }

    private func unregisterAll() {
        capturePress.release()
        for registration in hotKeys.values { registration.cancel() }
        hotKeys.removeAll()
        applications.removeAll()
    }
}
