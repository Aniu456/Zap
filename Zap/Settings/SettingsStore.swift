import Foundation

struct AppShortcut: Codable, Identifiable {
    var id: String { app.id }
    let app: LaunchableApp
    var chord: HotkeyChord?
}

@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    @Published private(set) var launcherHotkey: HotkeyChord
    @Published private(set) var clipboardHotkey: HotkeyChord
    @Published private(set) var captureHotkey: HotkeyChord
    @Published private(set) var translationHotkey: HotkeyChord?
    @Published private(set) var translationWarning: String?
    @Published private(set) var translationPair = TranslationPair.default
    private let translationKey = "zap.hotkey.translationBeta"
    private let translationPairKey = "zap.translation.pair"

    @Published private(set) var overflowEnabled: Bool
    @Published private(set) var overflowHotkey: HotkeyChord?
    @Published private(set) var overflowWarning: String?
    private let overflowKey = "zap.menuBar.overflow"
    private let overflowHotkeyKey = "zap.hotkey.overflow"
    private let replaceOverflow: (HotkeyChord?, HotkeyChord?) -> Bool
    private var activeOverflowChord: HotkeyChord? { overflowEnabled ? overflowHotkey : nil }

    @Published private(set) var launcherWarning: String?
    @Published private(set) var clipboardWarning: String?
    @Published private(set) var captureWarning: String?

    @Published private(set) var appShortcuts: [AppShortcut]
    @Published private(set) var appWarnings: [String: String] = [:]
    private let appShortcutsKey = "zap.hotkey.applications"

    @Published private(set) var previousLauncher: HotkeyChord?
    private let previousKey = "zap.spotlight.previousLauncher"
    private var recovery: SpotlightRecovery?
    private let replaceLauncher: (HotkeyChord, HotkeyChord) -> Bool
    private let spotlight: SpotlightShortcut
    private let defaults: UserDefaults
    private let launcherKey = "zap.hotkey.launcher"
    private let clipboardKey = "zap.hotkey.clipboard"
    private let captureKey = "zap.hotkey.capture"

    convenience init(defaults: UserDefaults = .standard, spotlight: SpotlightShortcut = .system,
                     replaceLauncher: @escaping (HotkeyChord, HotkeyChord) -> Bool = HotkeyManager.shared.replaceLauncher) {
        self.init(defaults: defaults, spotlight: spotlight, replaceOverflow: HotkeyManager.shared.replaceOverflow,
                  replaceLauncher: replaceLauncher)
    }

    init(defaults: UserDefaults, spotlight: SpotlightShortcut,
         replaceOverflow: @escaping (HotkeyChord?, HotkeyChord?) -> Bool,
         replaceLauncher: @escaping (HotkeyChord, HotkeyChord) -> Bool) {
        self.replaceLauncher = replaceLauncher
        self.replaceOverflow = replaceOverflow
        self.defaults = defaults
        self.spotlight = spotlight
        overflowEnabled = MenuBarOverflowController.isSupported && defaults.bool(forKey: overflowKey)
        overflowHotkey = defaults.object(forKey: overflowHotkeyKey) == nil
            ? .overflowDefault : Self.load(defaults, key: overflowHotkeyKey)
        previousLauncher = Self.load(defaults, key: previousKey)
        let launcher = Self.load(defaults, key: launcherKey) ?? .launcherDefault
        var clipboard = Self.load(defaults, key: clipboardKey) ?? .clipboardDefault
        var capture = Self.load(defaults, key: captureKey) ?? .captureDefault
        if launcher == clipboard {
            clipboard = .clipboardDefault
        }
        if capture == launcher || capture == clipboard {
            capture = .captureDefault
        }
        if capture == launcher || capture == clipboard {
            capture = .captureFallback
        }
        appShortcuts = defaults.data(forKey: appShortcutsKey).flatMap {
            try? JSONDecoder().decode([AppShortcut].self, from: $0)
        } ?? []
        launcherHotkey = launcher
        clipboardHotkey = clipboard
        captureHotkey = capture
        if #available(macOS 14.4, *) {
            translationHotkey = Self.load(defaults, key: translationKey)
        }
        translationPair = Self.loadPair(defaults)
    }

    func setOverflowEnabled(_ enabled: Bool) {
        guard MenuBarOverflowController.isSupported, enabled != overflowEnabled else { return }
        if !enabled { _ = replaceOverflow(nil, activeOverflowChord) }
        overflowEnabled = enabled
        defaults.set(enabled, forKey: overflowKey)
        overflowWarning = nil
        if enabled { registerOverflowHotkey() }
    }

    func registerOverflowHotkey() {
        guard let chord = activeOverflowChord else { return }
        if overflowConflicts(chord) {
            overflowWarning = L10n.hotkeyConflict
        } else {
            overflowWarning = replaceOverflow(chord, nil) ? nil : L10n.hotkeyRejected
        }
    }

    private func overflowConflicts(_ chord: HotkeyChord) -> Bool {
        [launcherHotkey, clipboardHotkey, captureHotkey].contains(chord) ||
            translationHotkey == chord || appShortcuts.contains { $0.chord == chord }
    }

    func setOverflowHotkey(_ chord: HotkeyChord?) {
        if let chord, overflowConflicts(chord) {
            overflowWarning = L10n.hotkeyConflict
            return
        }
        guard !overflowEnabled || replaceOverflow(chord, overflowHotkey) else {
            overflowWarning = L10n.hotkeyRejected
            return
        }
        overflowHotkey = chord
        overflowWarning = nil
        // An absent preference uses the default. A cleared shortcut stays unbound.
        if let chord { save(chord, key: overflowHotkeyKey) }
        else { defaults.set(false, forKey: overflowHotkeyKey) }
    }

    func setTranslationPair(first: String? = nil, second: String? = nil) {
        var pair = translationPair
        if let first, !first.isEmpty { pair.first = first }
        if let second, !second.isEmpty { pair.second = second }
        guard TranslationLanguages.languageCode(of: pair.first) != TranslationLanguages.languageCode(of: pair.second) else { return }
        guard pair != translationPair else { return }
        translationPair = pair
        saveTranslationPair()
    }

    func restoreDefaultTranslationPair() {
        guard translationPair != .default else { return }
        translationPair = .default
        saveTranslationPair()
    }

    private func saveTranslationPair() {
        if let data = try? JSONEncoder().encode(translationPair) {
            defaults.set(data, forKey: translationPairKey)
        }
    }

    private static func loadPair(_ defaults: UserDefaults) -> TranslationPair {
        guard let data = defaults.data(forKey: "zap.translation.pair"),
              let pair = try? JSONDecoder().decode(TranslationPair.self, from: data),
              !pair.first.isEmpty, !pair.second.isEmpty,
              TranslationLanguages.languageCode(of: pair.first) != TranslationLanguages.languageCode(of: pair.second)
        else { return .default }
        return pair
    }

    func addApplication(_ app: LaunchableApp) {
        guard !appShortcuts.contains(where: { $0.id == app.id }) else { return }
        appShortcuts.append(AppShortcut(app: app))
        saveApplications()
    }

    func removeApplication(_ id: String) {
        HotkeyManager.shared.unregisterApplication(id)
        appShortcuts.removeAll { $0.id == id }
        appWarnings[id] = nil
        saveApplications()
    }

    func setApplicationHotkey(_ chord: HotkeyChord, for id: String) {
        guard let index = appShortcuts.firstIndex(where: { $0.id == id }) else { return }
        if translationHotkey == chord || activeOverflowChord == chord ||
            [launcherHotkey, clipboardHotkey, captureHotkey].contains(chord) ||
            appShortcuts.contains(where: { $0.id != id && $0.chord == chord }) {
            appWarnings[id] = L10n.hotkeyConflict
            return
        }
        let shortcut = appShortcuts[index]
        guard HotkeyManager.shared.replaceApplicationHotkey(chord, for: shortcut) else {
            appWarnings[id] = L10n.hotkeyRejected
            return
        }
        appShortcuts[index].chord = chord
        appWarnings[id] = nil
        saveApplications()
    }

    func noteApplicationRegistration(_ id: String, ok: Bool) {
        appWarnings[id] = registrationWarning(ok: ok, current: appWarnings[id])
    }

    private func saveApplications() {
        if let data = try? JSONEncoder().encode(appShortcuts) {
            defaults.set(data, forKey: appShortcutsKey)
        }
    }

    func useCommandSpace() {
        guard !conflicts(.commandSpace, with: clipboardHotkey, captureHotkey) else {
            launcherWarning = L10n.hotkeyConflict
            return
        }
        do {
            if previousLauncher == nil {
                previousLauncher = launcherHotkey == .commandSpace ? .launcherDefault : launcherHotkey
                if let previousLauncher { save(previousLauncher, key: previousKey) }
            }
            try takeOverSpotlight()
            setLauncherHotkey(.commandSpace)
            if launcherWarning != nil {
                launcherWarning = "未能注册 ⌘ 空格，请检查其他应用的全局快捷键。"
                finishSpotlightRestore()
            }
        } catch {
            launcherWarning = Self.spotlightError
            finishSpotlightRestore()
        }
    }

    private func takeOverSpotlight() throws {
        guard recovery == nil else { return }
        let session = SpotlightRecovery()
        recovery = session
        try session.takeOver(defaults: defaults, spotlight: spotlight)
    }

    private func restoreSpotlight() throws {
        try recovery?.finish(defaults: defaults, spotlight: spotlight)
        recovery = nil
    }

    func returnSpotlightOnQuit() {
        do {
            try restoreSpotlight()
        } catch {
            launcherWarning = Self.spotlightError
        }
    }

    func resumeSpotlightTransfer() {
        guard previousLauncher != nil, launcherHotkey == .commandSpace else { return }
        do {
            try takeOverSpotlight()
            setLauncherHotkey(.commandSpace)
            if launcherWarning != nil { returnSpotlightOnQuit() }
        } catch {
            returnSpotlightOnQuit()
            launcherWarning = Self.spotlightError
        }
    }

    private static let spotlightError = "无法应用聚焦快捷键设置。请在「系统设置 → 键盘 → 键盘快捷键 → 聚焦」中检查。"

    private func finishSpotlightRestore() {
        guard previousLauncher != nil else { return }
        do {
            try restoreSpotlight()
            defaults.removeObject(forKey: previousKey)
            previousLauncher = nil
        } catch {
            launcherWarning = Self.spotlightError
        }
    }

    func setLauncherHotkey(_ chord: HotkeyChord) {
        guard !conflicts(chord, with: clipboardHotkey, captureHotkey) else {
            launcherWarning = L10n.hotkeyConflict
            return
        }
        guard replaceLauncher(chord, launcherHotkey) else {
            launcherWarning = L10n.hotkeyRejected
            return
        }
        launcherHotkey = chord
        launcherWarning = nil
        save()
        if chord != .commandSpace { finishSpotlightRestore() }
    }

    func setClipboardHotkey(_ chord: HotkeyChord) {
        guard !conflicts(chord, with: launcherHotkey, captureHotkey) else {
            clipboardWarning = L10n.hotkeyConflict
            return
        }
        guard HotkeyManager.shared.commit(launcher: launcherHotkey, clipboard: chord, capture: captureHotkey) else {
            clipboardWarning = L10n.hotkeyRejected
            return
        }
        clipboardHotkey = chord
        clipboardWarning = nil
        save()
    }

    func setCaptureHotkey(_ chord: HotkeyChord) {
        guard !conflicts(chord, with: launcherHotkey, clipboardHotkey) else {
            captureWarning = L10n.hotkeyConflict
            return
        }
        guard HotkeyManager.shared.commit(launcher: launcherHotkey, clipboard: clipboardHotkey, capture: chord) else {
            captureWarning = L10n.hotkeyRejected
            return
        }
        captureHotkey = chord
        captureWarning = nil
        save()
    }

    func setTranslationHotkey(_ chord: HotkeyChord?) {
        if let chord, activeOverflowChord == chord || [launcherHotkey, clipboardHotkey, captureHotkey].contains(chord) ||
            appShortcuts.contains(where: { $0.chord == chord }) {
            translationWarning = L10n.hotkeyConflict
            return
        }
        guard HotkeyManager.shared.replaceTranslation(chord, previous: translationHotkey) else {
            translationWarning = L10n.hotkeyRejected
            return
        }
        translationHotkey = chord
        translationWarning = nil
        if let chord { save(chord, key: translationKey) }
        else { defaults.removeObject(forKey: translationKey) }
    }

    func noteTranslationRegistration(ok: Bool) {
        translationWarning = registrationWarning(ok: ok, current: translationWarning)
    }

    func restoreDefaultHotkeys() {
        let assignedChords = Set(appShortcuts.compactMap(\.chord))
        if overflowEnabled, assignedChords.contains(.overflowDefault) {
            overflowWarning = L10n.hotkeyConflict
            return
        }
        if !assignedChords.isDisjoint(with: [.launcherDefault, .clipboardDefault, .captureDefault]) {
            if assignedChords.contains(.launcherDefault) { launcherWarning = L10n.hotkeyConflict }
            if assignedChords.contains(.clipboardDefault) { clipboardWarning = L10n.hotkeyConflict }
            if assignedChords.contains(.captureDefault) { captureWarning = L10n.hotkeyConflict }
            return
        }
        HotkeyManager.shared.replaceTranslation(nil, previous: translationHotkey)
        if overflowEnabled { _ = replaceOverflow(nil, overflowHotkey) }
        guard HotkeyManager.shared.commit(
            launcher: .launcherDefault,
            clipboard: .clipboardDefault,
            capture: .captureDefault
        ) else {
            noteTranslationRegistration(ok: HotkeyManager.shared.replaceTranslation(translationHotkey, previous: nil))
            registerOverflowHotkey()
            launcherWarning = L10n.hotkeyRejected
            clipboardWarning = L10n.hotkeyRejected
            captureWarning = L10n.hotkeyRejected
            return
        }
        setTranslationHotkey(nil)
        launcherHotkey = .launcherDefault
        clipboardHotkey = .clipboardDefault
        captureHotkey = .captureDefault
        overflowHotkey = .overflowDefault
        overflowWarning = nil
        defaults.removeObject(forKey: overflowHotkeyKey)
        registerOverflowHotkey()
        launcherWarning = nil
        clipboardWarning = nil
        captureWarning = nil
        save()
        finishSpotlightRestore()
    }

    func noteRegistration(launcherOK: Bool, clipboardOK: Bool, captureOK: Bool) {
        launcherWarning = registrationWarning(ok: launcherOK, current: launcherWarning)
        clipboardWarning = registrationWarning(ok: clipboardOK, current: clipboardWarning)
        captureWarning = registrationWarning(ok: captureOK, current: captureWarning)
    }

    private func conflicts(_ chord: HotkeyChord, with others: HotkeyChord...) -> Bool {
        translationHotkey == chord || activeOverflowChord == chord ||
            others.contains(chord) || appShortcuts.contains { $0.chord == chord }
    }

    private func registrationWarning(ok: Bool, current: String?) -> String? {
        if !ok { return L10n.hotkeyRejected }
        if current == L10n.hotkeyRejected { return nil }
        return current
    }

    private func save() {
        save(launcherHotkey, key: launcherKey)
        save(clipboardHotkey, key: clipboardKey)
        save(captureHotkey, key: captureKey)
    }

    private func save(_ chord: HotkeyChord, key: String) {
        guard let data = try? JSONEncoder().encode(chord) else { return }
        defaults.set(data, forKey: key)
    }

    private static func load(_ defaults: UserDefaults, key: String) -> HotkeyChord? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(HotkeyChord.self, from: data)
    }
}
